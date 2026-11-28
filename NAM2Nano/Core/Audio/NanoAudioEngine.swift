import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Observation

/// Level/health snapshot published to the UI (~30 Hz).
struct AudioMeters: Equatable {
    /// CAPTURE IN as streamed by the Nano on USB In 2 (pre CAPTURE IN gain).
    var captureInDB: Float = -120
    /// What the Mac sends to CAPTURE IN (player output, post gain).
    var playerDB: Float = -120
    var deviceOverloads: UInt32 = 0
    var playerOverloads: UInt32 = 0

    var totalDropouts: UInt32 { deviceOverloads + playerOverloads }

    static func db(_ linear: Float) -> Float { linear > 1e-6 ? 20 * log10(linear) : -120 }
}

enum NanoAudioEngineError: LocalizedError {
    case microphoneDenied
    case coreAudio(String, OSStatus)
    case noNanoDevice
    case noOutputDevice

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Audio input access denied. Enable NAM2Nano in System Settings → Privacy & Security → Microphone."
        case .coreAudio(let what, let status): return "CoreAudio: \(what) failed (\(status))."
        case .noNanoDevice: return "Nano Cortex USB device not found."
        case .noOutputDevice: return "Output device for CAPTURE IN not found."
        }
    }
}

/// Shared real-time link (C++), created once for the lifetime of the app.
final class CaptureLinkBox: @unchecked Sendable {
    static let maxRecordFrames = 48_000 * 80
    static let maxPlaybackFrames = 48_000 * 70
    let handle: CLHandle

    init() { handle = CLCreate(Int32(Self.maxRecordFrames), Int32(Self.maxPlaybackFrames)) }
    deinit { CLDestroy(handle) }
}

// MARK: - Real-time render contexts (plain memory, no ARC on the audio threads)

struct NanoRenderContext {
    var unit: AudioUnit?
    var link: CLHandle?
    var inputList: UnsafeMutablePointer<AudioBufferList>?
    var inputStorage: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>?
    var inputPointers: UnsafeMutablePointer<UnsafePointer<Float>?>?
    var inputChannels: Int32 = 0
    var maxFrames: UInt32 = 0
}

/// Nano AUHAL output-bus callback: pulls the USB inputs, hands them to the capture link and
/// sends silence to the Nano (USB playback is muted by the firmware in capture mode anyway).
private let nanoRenderCallback: AURenderCallback = { inRefCon, ioActionFlags, inTimeStamp, _, inNumberFrames, ioData in
    let ctx = inRefCon.assumingMemoryBound(to: NanoRenderContext.self)
    if let ioData {
        for buffer in UnsafeMutableAudioBufferListPointer(ioData) {
            if let d = buffer.mData { memset(d, 0, Int(buffer.mDataByteSize)) }
        }
    }
    guard let link = ctx.pointee.link, let unit = ctx.pointee.unit, inNumberFrames <= ctx.pointee.maxFrames,
          let inList = ctx.pointee.inputList, let storage = ctx.pointee.inputStorage,
          let inPtrs = ctx.pointee.inputPointers, ctx.pointee.inputChannels > 0 else { return noErr }

    let abl = UnsafeMutableAudioBufferListPointer(inList)
    for i in 0..<abl.count {
        abl[i].mData = UnsafeMutableRawPointer(storage[i])
        abl[i].mDataByteSize = inNumberFrames * UInt32(MemoryLayout<Float>.size)
    }
    let status = AudioUnitRender(unit, ioActionFlags, inTimeStamp, 1, inNumberFrames, inList)
    let count = ctx.pointee.inputChannels
    if status == noErr {
        for i in 0..<Int(count) { inPtrs[i] = UnsafePointer(abl[i].mData?.assumingMemoryBound(to: Float.self)) }
    } else {
        for i in 0..<Int(count) { memset(storage[i], 0, Int(inNumberFrames) * 4); inPtrs[i] = UnsafePointer(storage[i]) }
    }
    CLProcessNanoInput(link, UnsafePointer(inPtrs), count, Int32(inNumberFrames))
    return noErr
}

/// CoreAudio input engine bound to the Nano Cortex USB device (fixed 48 kHz, Float32).
///
/// The Nano streams CAPTURE IN on USB In 2 and the sync marker (In 3 → digital zero when the
/// capture stimulus starts) even in capture mode; both feed the shared `CaptureLink`.
@MainActor
@Observable
final class NanoAudioEngine {

    enum RunState: Equatable {
        case stopped
        case running(device: String, bufferFrames: UInt32)
        case failed(String)

        var isRunning: Bool { if case .running = self { return true } else { return false } }
    }

    static let sampleRate: Double = 48_000
    static let maxBlock = 4096

    private(set) var runState: RunState = .stopped
    private(set) var meters = AudioMeters()
    /// Peak (dBFS) of every USB input channel since the last poll.
    private(set) var inputChannelDB: [Float] = []
    private(set) var device: AudioDeviceInfo?

    let link = CaptureLinkBox()
    /// Player on the Mac output wired to CAPTURE IN (owned here so meters/overloads are centralised).
    let player: OutputPlayer

    @ObservationIgnored private var unit: AudioUnit?
    @ObservationIgnored private let context: UnsafeMutablePointer<NanoRenderContext>
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var deviceOverloads: UInt32 = 0
    @ObservationIgnored private var overloadListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var overloadDevice: AudioDeviceID?
    @ObservationIgnored private var inputABL: UnsafeMutableAudioBufferListPointer?

    init() {
        context = UnsafeMutablePointer<NanoRenderContext>.allocate(capacity: 1)
        context.initialize(to: NanoRenderContext())
        context.pointee.link = link.handle
        player = OutputPlayer(link: link)
        CLSetChannels(link.handle, 1, 2)
        CLSetAuxChannel(link.handle, 0) // USB In 1 (INPUT: the capture signal via OUT 2R → INPUT), recorded alongside CAPTURE IN
    }

    /// 0-based channels of CAPTURE IN and of the sync marker.
    func setChannels(captureIn: Int, marker: Int) {
        CLSetChannels(link.handle, Int32(captureIn), Int32(marker))
    }

    // MARK: Lifecycle

    func start(device: AudioDeviceInfo, bufferFrames: UInt32) async throws {
        if case .running = runState, self.device?.id == device.id { return }
        stop()

        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            runState = .failed(NanoAudioEngineError.microphoneDenied.localizedDescription)
            throw NanoAudioEngineError.microphoneDenied
        }

        do {
            try configureAndStart(device: device, bufferFrames: bufferFrames)
            self.device = device
            runState = .running(device: device.name, bufferFrames: bufferFrames)
            startMetering()
            watchOverloads(device.id)
        } catch {
            teardownUnit()
            runState = .failed(error.localizedDescription)
            throw error
        }
    }

    func stop() {
        meterTimer?.invalidate()
        meterTimer = nil
        unwatchOverloads()
        teardownUnit()
        device = nil
        if case .running = runState { runState = .stopped }
    }

    // MARK: - AUHAL

    private func check(_ status: OSStatus, _ what: String) throws {
        if status != noErr { throw NanoAudioEngineError.coreAudio(what, status) }
    }

    static func floatFormat(channels: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    }

    private func configureAndStart(device: AudioDeviceInfo, bufferFrames: UInt32) throws {
        if !device.isAt48k { AudioDeviceMonitor.setNominalSampleRate(device.id, Self.sampleRate) }
        AudioDeviceMonitor.setBufferFrameSize(device.id, bufferFrames)

        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw NanoAudioEngineError.coreAudio("AudioComponentFindNext(HALOutput)", -1)
        }
        var newUnit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &newUnit), "AudioComponentInstanceNew")
        guard let unit = newUnit else { throw NanoAudioEngineError.coreAudio("AudioComponentInstanceNew", -1) }
        self.unit = unit

        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var one: UInt32 = 1
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, u32),
                  "EnableIO input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, u32),
                  "EnableIO output")

        var deviceID = device.id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)), "CurrentDevice")

        let inChannels = max(0, device.inputChannels)
        let outChannels = max(1, device.outputChannels)
        guard inChannels >= 3 else {
            throw NanoAudioEngineError.coreAudio("the Nano exposes only \(inChannels) USB inputs (need ≥ 3)", -1)
        }
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var inFormat = Self.floatFormat(channels: inChannels)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &inFormat, asbdSize), "StreamFormat input bus")
        var outFormat = Self.floatFormat(channels: outChannels)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                       &outFormat, asbdSize), "StreamFormat output bus")

        var maxFrames = UInt32(Self.maxBlock)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                       &maxFrames, u32), "MaximumFramesPerSlice")

        allocateBuffers(inputChannels: inChannels, maxFrames: maxFrames)
        context.pointee.unit = unit

        var callback = AURenderCallbackStruct(inputProc: nanoRenderCallback,
                                              inputProcRefCon: UnsafeMutableRawPointer(context))
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "SetRenderCallback")

        try check(AudioUnitInitialize(unit), "AudioUnitInitialize")
        try check(AudioOutputUnitStart(unit), "AudioOutputUnitStart")
    }

    private func allocateBuffers(inputChannels: Int, maxFrames: UInt32) {
        freeBuffers()
        let frames = Int(maxFrames)
        let abl = AudioBufferList.allocate(maximumBuffers: inputChannels)
        let storage = UnsafeMutablePointer<UnsafeMutablePointer<Float>?>.allocate(capacity: inputChannels)
        for i in 0..<inputChannels {
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            buf.initialize(repeating: 0, count: frames)
            storage[i] = buf
            abl[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: UnsafeMutableRawPointer(buf))
        }
        let ptrs = UnsafeMutablePointer<UnsafePointer<Float>?>.allocate(capacity: inputChannels)
        ptrs.initialize(repeating: nil, count: inputChannels)
        inputABL = abl
        context.pointee.inputList = abl.unsafeMutablePointer
        context.pointee.inputStorage = storage
        context.pointee.inputPointers = ptrs
        context.pointee.inputChannels = Int32(inputChannels)
        context.pointee.maxFrames = maxFrames
        inputChannelDB = Array(repeating: -120, count: inputChannels)
    }

    private func freeBuffers() {
        let n = Int(context.pointee.inputChannels)
        if let storage = context.pointee.inputStorage {
            for i in 0..<n { storage[i]?.deallocate() }
            storage.deallocate()
        }
        context.pointee.inputPointers?.deallocate()
        if let abl = inputABL { free(abl.unsafeMutablePointer) } // allocated with malloc by AudioBufferList.allocate
        inputABL = nil
        context.pointee = NanoRenderContext()
        context.pointee.link = link.handle
    }

    private func teardownUnit() {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
        freeBuffers()
    }

    // MARK: Metering

    private func startMetering() {
        meterTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollMeters() }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func pollMeters() {
        let h = link.handle
        inputChannelDB = (0..<inputChannelDB.count).map { AudioMeters.db(CLChannelPeak(h, Int32($0), true)) }
        var m = AudioMeters()
        m.captureInDB = inputChannelDB.count > 1 ? inputChannelDB[1] : -120
        m.playerDB = AudioMeters.db(CLPlayerPeak(h, true))
        m.deviceOverloads = deviceOverloads
        m.playerOverloads = player.overloads
        meters = m
    }

    /// CoreAudio reports HAL-level overloads (missed IO cycles) on the device.
    private func watchOverloads(_ id: AudioDeviceID) {
        var address = AudioDeviceMonitor.address(kAudioDeviceProcessorOverload)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.deviceOverloads &+= 1 }
        }
        overloadListener = block
        overloadDevice = id
        AudioObjectAddPropertyListenerBlock(id, &address, DispatchQueue.main, block)
    }

    private func unwatchOverloads() {
        guard let id = overloadDevice, let block = overloadListener else { return }
        var address = AudioDeviceMonitor.address(kAudioDeviceProcessorOverload)
        AudioObjectRemovePropertyListenerBlock(id, &address, DispatchQueue.main, block)
        overloadDevice = nil
        overloadListener = nil
    }
}

// MARK: - Output player (Mac output → CAPTURE IN)

struct PlayerRenderContext {
    var link: CLHandle?
    var pointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>?
    var maxChannels: Int32 = 0
    // diagnostics (written by the render thread)
    var lastBufferCount: Int32 = 0
    var lastChannelsPerBuffer: UInt32 = 0
    var callbacks: UInt64 = 0
}

private let playerRenderCallback: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
    let ctx = inRefCon.assumingMemoryBound(to: PlayerRenderContext.self)
    guard let ioData else { return noErr }
    let list = UnsafeMutableAudioBufferListPointer(ioData)
    ctx.pointee.lastBufferCount = Int32(list.count)
    ctx.pointee.lastChannelsPerBuffer = list.count > 0 ? list[0].mNumberChannels : 0
    ctx.pointee.callbacks &+= 1
    guard let link = ctx.pointee.link, let ptrs = ctx.pointee.pointers else {
        for b in list { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        return noErr
    }
    let n = min(Int32(list.count), ctx.pointee.maxChannels)
    for i in 0..<Int(n) { ptrs[i] = list[i].mData?.assumingMemoryBound(to: Float.self) }
    CLRenderPlayer(link, UnsafePointer(ptrs), n, Int32(inNumberFrames))
    return noErr
}

/// Output-only AUHAL on the Mac device wired to CAPTURE IN (usually the headphone jack).
@MainActor
final class OutputPlayer {
    private(set) var device: AudioDeviceInfo?
    private(set) var overloads: UInt32 = 0
    var isRunning: Bool { unit != nil }

    private let link: CaptureLinkBox
    private var unit: AudioUnit?
    private let context: UnsafeMutablePointer<PlayerRenderContext>
    private var savedVolume: [UInt32: Float] = [:]

    init(link: CaptureLinkBox) {
        self.link = link
        context = UnsafeMutablePointer<PlayerRenderContext>.allocate(capacity: 1)
        context.initialize(to: PlayerRenderContext())
    }

    /// Starts (or keeps) the player on `device`, optionally forcing the device volume.
    func start(device: AudioDeviceInfo, volume: Float?) throws {
        if unit != nil, self.device?.id == device.id {
            if let volume { setVolume(volume) }
            return
        }
        stop()
        if !device.isAt48k { AudioDeviceMonitor.setNominalSampleRate(device.id, NanoAudioEngine.sampleRate) }

        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw NanoAudioEngineError.coreAudio("HALOutput", -1) }
        var newUnit: AudioUnit?
        guard AudioComponentInstanceNew(component, &newUnit) == noErr, let u = newUnit else {
            throw NanoAudioEngineError.coreAudio("AudioComponentInstanceNew (player)", -1)
        }
        func check(_ s: OSStatus, _ what: String) throws {
            if s != noErr {
                AudioComponentInstanceDispose(u)
                throw NanoAudioEngineError.coreAudio(what, s)
            }
        }
        var zero: UInt32 = 0, one: UInt32 = 1
        try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &zero, 4), "player EnableIO in")
        try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, 4), "player EnableIO out")
        var id = device.id
        try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                                       UInt32(MemoryLayout<AudioDeviceID>.size)), "player CurrentDevice")
        let channels = max(1, device.outputChannels)
        var fmt = NanoAudioEngine.floatFormat(channels: channels)
        try check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt,
                                       UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "player StreamFormat")
        var maxFrames = UInt32(NanoAudioEngine.maxBlock)
        try check(AudioUnitSetProperty(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4),
                  "player MaximumFramesPerSlice")

        context.pointee.pointers?.deallocate()
        let ptrs = UnsafeMutablePointer<UnsafeMutablePointer<Float>?>.allocate(capacity: channels)
        ptrs.initialize(repeating: nil, count: channels)
        context.pointee = PlayerRenderContext(link: link.handle, pointers: ptrs, maxChannels: Int32(channels))

        var cb = AURenderCallbackStruct(inputProc: playerRenderCallback, inputProcRefCon: UnsafeMutableRawPointer(context))
        try check(AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb,
                                       UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "player SetRenderCallback")
        try check(AudioUnitInitialize(u), "player AudioUnitInitialize")
        try check(AudioOutputUnitStart(u), "player AudioOutputUnitStart")
        unit = u
        self.device = device
        savedVolume = Self.readVolumes(device.id)
        if let volume { setVolume(volume) }
    }

    func stop() {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
        if let device, !savedVolume.isEmpty { Self.writeVolumes(device.id, savedVolume) }
        savedVolume = [:]
        device = nil
    }

    func setVolume(_ v: Float) {
        guard let device else { return }
        var values: [UInt32: Float] = [:]
        for el in Self.volumeElements(device.id) { values[el] = v }
        Self.writeVolumes(device.id, values)
    }

    /// (buffers, channels in buffer 0, render callbacks so far) as seen by the render thread.
    var diagnostics: (Int32, UInt32, UInt64) {
        (context.pointee.lastBufferCount, context.pointee.lastChannelsPerBuffer, context.pointee.callbacks)
    }

    var currentVolume: Float? {
        guard let device else { return nil }
        return Self.readVolumes(device.id).values.max()
    }

    // MARK: Volume helpers

    static func volumeElements(_ id: AudioDeviceID) -> [UInt32] {
        [0, 1, 2].filter { el in
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: el)
            var settable: DarwinBoolean = false
            return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &settable) == noErr && settable.boolValue
        }
    }

    static func readVolumes(_ id: AudioDeviceID) -> [UInt32: Float] {
        var out: [UInt32: Float] = [:]
        for el in volumeElements(id) {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: el)
            var v: Float32 = 0
            var size = UInt32(4)
            if AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr { out[el] = v }
        }
        return out
    }

    static func writeVolumes(_ id: AudioDeviceID, _ values: [UInt32: Float]) {
        for (el, v) in values {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: el)
            var x: Float32 = v
            AudioObjectSetPropertyData(id, &a, 0, nil, 4, &x)
        }
    }
}
