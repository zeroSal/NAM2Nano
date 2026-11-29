// BringToNano hardware probe: maps Nano Cortex USB routing in play mode vs capture mode.
// Compiled together with NanoBLEProtocol.swift. Launched via `open` so TCC prompts reach the GUI.
import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio
import CoreBluetooth
import Foundation

let t0 = Date()
let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("n2n_probe.log")
try? "".write(to: logURL, atomically: true, encoding: .utf8)
func log(_ s: String) {
    let line = String(format: "[%6.2f] ", Date().timeIntervalSince(t0)) + s + "\n"
    print(line, terminator: "")
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
}
let env = ProcessInfo.processInfo.environment
let cfgURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("n2n_probe.cfg")
let cfg = (try? String(contentsOf: cfgURL, encoding: .utf8)) ?? ""
func flag(_ k: String) -> Bool { cfg.contains(k) }
func cfgVal(_ k: String, _ d: String) -> String {
    for line in cfg.split(separator: "\n") { let kv = line.split(separator: "=", maxSplits: 1); if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces) == k { return kv[1].trimmingCharacters(in: .whitespaces) } }
    return d
}

// MARK: - CoreAudio

func allDevices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}
func deviceName(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var name: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name)
    return (name?.takeRetainedValue() as String?) ?? "?"
}

final class Duplex {
    let unit: AudioUnit
    let inCh: Int, outCh: Int
    let inBufs: [UnsafeMutablePointer<Float>]
    let abl: UnsafeMutableAudioBufferListPointer
    let sumsq = UnsafeMutablePointer<Double>.allocate(capacity: 32)
    let peak = UnsafeMutablePointer<Float>.allocate(capacity: 32)
    var frames = 0
    var toneCh = -1           // output channel index carrying the tone, -1 = silence
    var toneAmp: Float = 0.1  // -20 dBFS
    var phase: Double = 0
    var freq: Double = 997
    let recCap = 48000 * 400
    var rec: [UnsafeMutablePointer<Float>] = []
    var recN = 0
    var recording = false
    // Sync marker: In3 goes to exact digital zero when the Nano starts the capture stimulus.
    var armEdge = false
    var zrun = 0
    var edgeRecFrame = -1
    var edgeHost: UInt64 = 0
    var onEdge: ((UInt64) -> Void)?
    var watchOnset = false
    var onsetThresh: Float = 2.6e-4
    var onsetRecFrame = -1
    var onOnset: ((Int) -> Void)?

    init?(device: AudioDeviceID) {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var au: AudioUnit?
        AudioComponentInstanceNew(AudioComponentFindNext(nil, &desc)!, &au)
        guard let u = au else { return nil }
        unit = u
        var one: UInt32 = 1
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, 4)
        var d = device
        let st = AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &d, 4)
        if st != noErr { log("set device err \(st)"); return nil }
        var hwIn = AudioStreamBasicDescription(), hwOut = AudioStreamBasicDescription()
        var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwIn, &sz)
        AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hwOut, &sz)
        inCh = Int(hwIn.mChannelsPerFrame); outCh = Int(hwOut.mChannelsPerFrame)
        log("Nano HW: \(inCh) in / \(outCh) out @ \(hwIn.mSampleRate) Hz")
        func fmt(_ ch: Int) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(ch), mBitsPerChannel: 32, mReserved: 0)
        }
        var fi = fmt(inCh), fo = fmt(outCh)
        AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fi, sz)
        AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fo, sz)
        inBufs = (0..<inCh).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 8192) }
        rec = (0..<min(inCh, 4)).map { _ in let p = UnsafeMutablePointer<Float>.allocate(capacity: 48000 * 400); p.initialize(repeating: 0, count: 48000 * 400); return p }
        abl = AudioBufferList.allocate(maximumBuffers: inCh)
        let ref = Unmanaged.passUnretained(self).toOpaque()
        var inCB = AURenderCallbackStruct(inputProc: { ref, flags, ts, _, n, _ in
            let s = Unmanaged<Duplex>.fromOpaque(ref).takeUnretainedValue()
            for i in 0..<s.inCh { s.abl[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: n * 4, mData: s.inBufs[i]) }
            let r = AudioUnitRender(s.unit, flags, ts, 1, n, s.abl.unsafeMutablePointer)
            if r != noErr { return r }
            for i in 0..<s.inCh {
                let p = s.inBufs[i]
                for k in 0..<Int(n) { let v = abs(p[k]); if v > s.peak[i] { s.peak[i] = v }; s.sumsq[i] += Double(v * v) }
            }
            if s.armEdge, s.inCh > 2 {
                let p = s.inBufs[2]
                for k in 0..<Int(n) {
                    if p[k] == 0 {
                        s.zrun += 1
                        if s.zrun == 256 {
                            let first = k - 255
                            s.edgeRecFrame = s.recN + first
                            s.edgeHost = UInt64(Int64(ts.pointee.mHostTime) + Int64(Double(first) / 48000 * hostTicksPerSec))
                            s.armEdge = false
                            s.watchOnset = true
                            s.onEdge?(s.edgeHost)
                            break
                        }
                    } else { s.zrun = 0 }
                }
            }
            if s.watchOnset, s.inCh > 1 {
                let p = s.inBufs[1]
                for k in 0..<Int(n) where abs(p[k]) > s.onsetThresh {
                    s.onsetRecFrame = s.recN + k
                    s.watchOnset = false
                    s.onOnset?(s.onsetRecFrame - s.edgeRecFrame)
                    break
                }
            }
            s.frames += Int(n)
            if s.recording, s.recN + Int(n) <= s.recCap {
                for i in 0..<min(s.inCh, s.rec.count) { (s.rec[i] + s.recN).update(from: s.inBufs[i], count: Int(n)) }
                s.recN += Int(n)
            }
            return noErr
        }, inputProcRefCon: ref)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &inCB, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        var outCB = AURenderCallbackStruct(inputProc: { ref, _, _, _, n, io in
            let s = Unmanaged<Duplex>.fromOpaque(ref).takeUnretainedValue()
            let list = UnsafeMutableAudioBufferListPointer(io!)
            let tc = s.toneCh
            let inc = 2 * Double.pi * s.freq / 48000
            for (i, b) in list.enumerated() {
                let p = b.mData!.assumingMemoryBound(to: Float.self)
                if i == tc {
                    var ph = s.phase
                    for k in 0..<Int(n) { p[k] = s.toneAmp * Float(sin(ph)); ph += inc }
                } else {
                    for k in 0..<Int(n) { p[k] = 0 }
                }
            }
            s.phase = fmod(s.phase + inc * Double(n), 2 * Double.pi)
            return noErr
        }, inputProcRefCon: ref)
        AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outCB, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        var e = AudioUnitInitialize(u); if e != noErr { log("AU init err \(e)"); return nil }
        e = AudioOutputUnitStart(u); if e != noErr { log("AU start err \(e)"); return nil }
    }

    /// Per-input RMS dBFS over `seconds`.
    func measure(_ seconds: Double) async -> [Double] {
        for i in 0..<inCh { sumsq[i] = 0; peak[i] = 0 }
        frames = 0
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        let n = Double(max(frames, 1))
        return (0..<inCh).map { 20 * log10(max(sqrt(sumsq[$0] / n), 1e-9)) }
    }
}

func writeWav(_ url: URL, _ samples: UnsafePointer<Float>, _ n: Int) {
    var d = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n * 4)); d.append("WAVEfmt ".data(using: .ascii)!)
    u32(16); u16(3); u16(1); u32(48000); u32(48000 * 4); u16(4); u16(32)
    d.append("data".data(using: .ascii)!); u32(UInt32(n * 4))
    d.append(Data(bytes: samples, count: n * 4))
    try? d.write(to: url)
}

let hostTicksPerSec: Double = { var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return 1e9 * Double(tb.denom) / Double(tb.numer) }()

func fmtLevels(_ l: [Double]) -> String {
    l.enumerated().map { String(format: "In%d %6.1f", $0.offset + 1, $0.element) }.joined(separator: " | ")
}
func lit(_ l: [Double], base: [Double]) -> String {
    let hits = l.enumerated().filter { $0.element > -70 && $0.element > base[$0.offset] + 15 }.map { String(format: "In%d(%.0f dB)", $0.offset + 1, $0.element) }
    return hits.isEmpty ? "none" : hits.joined(separator: ", ")
}

// MARK: - BLE

@MainActor final class BLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var central: CBCentralManager!
    var peripheral: CBPeripheral?
    var writeCh: CBCharacteristic?
    var ready = false
    var reasm = NanoReassembler()
    var meterMax: [Int: Int] = [:]
    var meterCount = 0
    var lastState: NanoEvent?
    var events: [String] = []
    var writeCont: CheckedContinuation<Void, Never>?
    var seen = Set<String>()
    var ack73 = false
    var lastProgress = -1

    func start() { central = CBCentralManager(delegate: self, queue: .main) }

    nonisolated func centralManagerDidUpdateState(_ c: CBCentralManager) {
        MainActor.assumeIsolated {
            log("BT state \(c.state.rawValue) auth \(CBManager.authorization.rawValue)")
            guard c.state == .poweredOn else { return }
            if let p = c.retrieveConnectedPeripherals(withServices: NanoBLEUUID.services).first {
                log("Already-connected peripheral: \(p.name ?? "?")"); connect(p); return
            }
            log("Scanning… (if nothing found: hold EXIT + CAPTURE on the Nano for 1 s)")
            c.scanForPeripherals(withServices: nil)
        }
    }
    func connect(_ p: CBPeripheral) { central.stopScan(); peripheral = p; p.delegate = self; central.connect(p) }
    nonisolated func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        MainActor.assumeIsolated {
            let name = p.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            if let name, !seen.contains(name) { seen.insert(name); log("seen BLE: \(name) \(rssi)") }
            guard peripheral == nil, NanoBLEUUID.nameMatches(name) else { return }
            log("Found \(name ?? "?") RSSI \(rssi)"); connect(p)
        }
    }
    nonisolated func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated { log("BLE connected"); p.discoverServices(NanoBLEUUID.services) }
    }
    nonisolated func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { log("BLE connect failed \(String(describing: error))") }
    }
    nonisolated func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { log("BLE disconnected \(String(describing: error))"); ready = false }
    }
    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated { for s in p.services ?? [] { p.discoverCharacteristics([NanoBLEUUID.write, NanoBLEUUID.notify], for: s) } }
    }
    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        MainActor.assumeIsolated {
            for ch in s.characteristics ?? [] {
                if ch.uuid == NanoBLEUUID.write, writeCh == nil { writeCh = ch }
                if ch.uuid == NanoBLEUUID.notify { p.setNotifyValue(true, for: ch) }
            }
        }
    }
    nonisolated func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { if ch.isNotifying { log("Notifications on (\(ch.service?.uuid.uuidString ?? "?"))"); ready = true } }
    }
    nonisolated func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            if let error { log("write error \(error)") }
            writeCont?.resume(); writeCont = nil
        }
    }
    nonisolated func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let data = ch.value else { return }
        MainActor.assumeIsolated { handle(data) }
    }
    func handle(_ data: Data) {
        guard let msg = reasm.feed(data) else { return }
        let ev = NanoEvent.decode(msg)
        switch ev {
        case .meter(let c, let raw):
            meterMax[c] = max(meterMax[c] ?? 0, raw); meterCount += 1
        case .presetChanged:
            Task { await self.send(NanoCommand.presetChangeAck, "preset ack") }
            fallthrough
        default:
            if msg.type == 73 { ack73 = true }
            if case .trainingProgress(let r) = ev { lastProgress = r }
            if case .state = ev { lastState = ev }
            let s = "RX type \(msg.type) \(ev) payload \(NanoFrame.hex(msg.payload, limit: 48))"
            events.append(s); log(s)
        }
    }
    func send(_ d: Data, _ label: String) async {
        guard let p = peripheral, let ch = writeCh else { log("send \(label): not ready"); return }
        log("TX \(label): \(NanoFrame.hex(d))")
        if ch.properties.contains(.write) {
            await withCheckedContinuation { c in writeCont = c; p.writeValue(d, for: ch, type: .withResponse) }
        } else { p.writeValue(d, for: ch, type: .withoutResponse) }
    }
    func state() async -> NanoEvent? {
        lastState = nil
        await send(NanoCommand.stateRequest, "state request")
        for _ in 0..<30 { if lastState != nil { break }; try? await Task.sleep(for: .milliseconds(100)) }
        return lastState
    }
    func resetMeters() { meterMax = [:]; meterCount = 0 }
}

// MARK: - Daemon: stays connected over BLE, executes commands written to ~/n2n_cmd

let home = FileManager.default.homeDirectoryForCurrentUser
let cmdURL = home.appendingPathComponent("n2n_cmd")
let recDir = home.appendingPathComponent("bringtonano-probe/rec")

@MainActor func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }

func parseArgs(_ parts: [Substring]) -> [String: String] {
    var d: [String: String] = [:]
    for p in parts { let kv = p.split(separator: "=", maxSplits: 1); if kv.count == 2 { d[String(kv[0])] = String(kv[1]) } }
    return d
}

func devChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16); defer { raw.deallocate() }
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw)
    let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
}
func devFloat(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ el: UInt32 = 0) -> Float? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
    guard AudioObjectHasProperty(id, &addr) else { return nil }
    var v: Float32 = 0; var sz = UInt32(4)
    return AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &v) == noErr ? v : nil
}
func setDevFloat(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ el: UInt32, _ v: Float) -> OSStatus {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
    var x: Float32 = v
    return AudioObjectSetPropertyData(id, &addr, 0, nil, 4, &x)
}
func sampleRate(_ id: AudioDeviceID) -> Double {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v: Float64 = 0; var sz = UInt32(8)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &v); return v
}
func setSampleRate(_ id: AudioDeviceID, _ sr: Double) {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v: Float64 = sr
    AudioObjectSetPropertyData(id, &addr, 0, nil, 8, &v)
}

/// Output-only AUHAL on another device (e.g. the Mac's headphone jack), playing a mono buffer on all channels.
final class Player {
    let unit: AudioUnit
    let ch: Int
    var buf: UnsafeMutablePointer<Float>
    var len = 0
    var pos = 0
    var playing = false
    var diff = true          // L = x, R = -x (balanced TRS→XLR cable)
    var targetHost: UInt64 = 0
    var lateFrames = Int.min
    var gapPos = 60000        // file position (inside the stimulus' silent gap) where the correction is applied
    var adjust = 0            // >0 skip samples (we are late), <0 insert silence (we are early)
    var adjustPending = false
    var hold = 0
    var startFrame = -1

    init?(device: AudioDeviceID, capacity: Int) {
        buf = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var au: AudioUnit?
        AudioComponentInstanceNew(AudioComponentFindNext(nil, &desc)!, &au)
        guard let u = au else { return nil }
        unit = u
        var zero: UInt32 = 0, one: UInt32 = 1
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &zero, 4)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, 4)
        var d = device
        guard AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &d, 4) == noErr else { return nil }
        var hw = AudioStreamBasicDescription(); var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hw, &sz)
        ch = Int(hw.mChannelsPerFrame)
        var f = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(ch), mBitsPerChannel: 32, mReserved: 0)
        AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sz)
        var cb = AURenderCallbackStruct(inputProc: { ref, _, ts, _, n, io in
            let s = Unmanaged<Player>.fromOpaque(ref).takeUnretainedValue()
            let list = UnsafeMutableAudioBufferListPointer(io!)
            let p0 = list[0].mData!.assumingMemoryBound(to: Float.self)
            var startK = 0
            if s.targetHost != 0, !s.playing {
                // frames from this buffer's start until the scheduled start
                let dt = (Double(s.targetHost) - Double(ts.pointee.mHostTime)) / hostTicksPerSec
                let d = Int((dt * 48000).rounded())
                if d < Int(n) {
                    s.playing = true; s.targetHost = 0
                    if d >= 0 { startK = d; s.pos = 0 } else { s.pos = -d }
                    s.lateFrames = d
                }
            }
            for k in 0..<Int(n) {
                if s.adjustPending, s.playing, s.pos >= s.gapPos {
                    if s.adjust > 0 { s.pos += s.adjust } else { s.hold = -s.adjust }
                    s.adjustPending = false
                }
                if k >= startK, s.playing, s.hold > 0 { p0[k] = 0; s.hold -= 1; continue }
                if k >= startK, s.playing, s.pos < s.len { p0[k] = s.buf[s.pos]; s.pos += 1 } else { p0[k] = 0 }
            }
            if s.pos >= s.len { s.playing = false }
            for i in 1..<list.count {
                let q = list[i].mData!.assumingMemoryBound(to: Float.self)
                if s.diff { for k in 0..<Int(n) { q[k] = -p0[k] } } else { q.update(from: p0, count: Int(n)) }
            }
            if s.startFrame < 0, s.pos > 0 { s.startFrame = -2 }
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard AudioUnitInitialize(u) == noErr, AudioOutputUnitStart(u) == noErr else { return nil }
        log("Player on \(deviceName(device)): \(ch) ch @ \(hw.mSampleRate) Hz")
    }
    func stop() { AudioOutputUnitStop(unit); AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) }
}

/// Test signal for the headphone-jack characterisation. Returns samples and named markers (sample offsets).
func hpTestSignal() -> ([Float], [(String, Int)]) {
    var s: [Float] = []; var marks: [(String, Int)] = []
    let sr = 48000.0
    func mark(_ n: String) { marks.append((n, s.count)) }
    func silence(_ sec: Double) { s += [Float](repeating: 0, count: Int(sec * sr)) }
    func sine(_ f: Double, _ db: Double, _ sec: Double) {
        let a = pow(10, db / 20); let n = Int(sec * sr)
        for k in 0..<n {
            let fade = min(1.0, Double(k) / 480, Double(n - k) / 480)
            s.append(Float(a * fade * sin(2 * .pi * f * Double(k) / sr)))
        }
    }
    func ess(_ f1: Double, _ f2: Double, _ db: Double, _ sec: Double) {
        let a = pow(10, db / 20); let n = Int(sec * sr); let tau = sec / log(f2 / f1)
        for k in 0..<n {
            let t = Double(k) / sr
            let fade = min(1.0, Double(k) / 2400, Double(n - k) / 2400)
            s.append(Float(a * fade * sin(2 * .pi * f1 * tau * (exp(t / tau) - 1))))
        }
    }
    silence(2); mark("sine1k_-20"); sine(1000, -20, 3)
    silence(0.5); mark("sine1k_-6"); sine(1000, -6, 3)
    silence(0.5); mark("sine1k_0"); sine(1000, -0.5, 2)
    silence(1); mark("ess_-12"); ess(20, 20000, -12, 6)
    silence(1); mark("sine1k_-12_long"); sine(1000, -12, 60)
    silence(1); mark("end")
    return (s, marks)
}

/// Reads a mono float32 or int16/int24 PCM WAV (first channel).
func readWav(_ path: String) -> [Float]? {
    guard let d = FileManager.default.contents(atPath: path), d.count > 44 else { return nil }
    let b = [UInt8](d)
    func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
    func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
    var i = 12; var fmt = 0, ch = 1, bits = 32
    while i + 8 <= b.count {
        let id = String(bytes: b[i..<i + 4], encoding: .ascii) ?? ""; let sz = u32(i + 4)
        if id == "fmt " { fmt = u16(i + 8); ch = u16(i + 10); bits = u16(i + 22); if fmt == 0xFFFE { fmt = u16(i + 32) } }
        if id == "data" {
            let start = i + 8, n = min(sz, b.count - start) / (bits / 8) / ch
            var out = [Float](repeating: 0, count: n)
            d.withUnsafeBytes { raw in
                for k in 0..<n {
                    let o = start + k * ch * bits / 8
                    switch (fmt, bits) {
                    case (3, 32): out[k] = raw.loadUnaligned(fromByteOffset: o, as: Float.self)
                    case (1, 16): out[k] = Float(raw.loadUnaligned(fromByteOffset: o, as: Int16.self)) / 32768
                    case (1, 24): out[k] = Float(Int32(bitPattern: UInt32(b[o]) << 8 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 24) >> 8) / 8_388_608
                    case (1, 32): out[k] = Float(raw.loadUnaligned(fromByteOffset: o, as: Int32.self)) / 2_147_483_648
                    default: break
                    }
                }
            }
            return out
        }
        i += 8 + sz + (sz & 1)
    }
    return nil
}

@MainActor final class Daemon {
    let audio: Duplex
    let ble: BLE
    init(audio: Duplex, ble: BLE) { self.audio = audio; self.ble = ble }

    func inCapture() async -> Bool { if case .state(true, _, _, _)? = await ble.state() { return true }; return false }

    func ensureCapture() async -> Bool {
        if await inCapture() { return true }
        return await enterCapture(ble)
    }

    func setLevels(_ a: [String: String]) async {
        if let o = a["outlvl"].flatMap(Int.init) {
            await ble.send(NanoCommand.setCaptureValue(.outputLevel, raw: o), "OUTPUT LEVEL \(o) (\(String(format: "%.1f", NanoCommand.outputLevelDB(raw: o))) dB)")
        }
        if let g = a["gain"].flatMap(Int.init) {
            await ble.send(NanoCommand.setCaptureValue(.captureInGain, raw: g), "CAPTURE IN \(g) (\(String(format: "%.1f", NanoCommand.captureInDB(raw: g))) dB)")
        }
    }

    func saveRec(_ tag: String) {
        try? FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        for i in 0..<audio.rec.count { writeWav(recDir.appendingPathComponent("\(tag)_in\(i + 1).wav"), audio.rec[i], audio.recN) }
        log("wrote \(audio.recN) frames (\(String(format: "%.1f", Double(audio.recN) / 48000)) s) → \(recDir.path)/\(tag)_inN.wav")
    }

    func run(_ line: String) async {
        let parts = line.split(separator: " ")
        guard let cmd = parts.first else { return }
        let a = parseArgs(Array(parts.dropFirst()))
        switch cmd {
        case "devices":
            for d in allDevices() {
                log("dev \(d) '\(deviceName(d))' in \(devChannels(d, kAudioObjectPropertyScopeInput)) out \(devChannels(d, kAudioObjectPropertyScopeOutput)) sr \(sampleRate(d)) vol \(String(describing: devFloat(d, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)))/\(String(describing: devFloat(d, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, 1)))")
            }
        case "lat":
            for d0 in allDevices() {
                func u(_ sel: AudioObjectPropertySelector, _ sc: AudioObjectPropertyScope) -> UInt32 {
                    var ad = AudioObjectPropertyAddress(mSelector: sel, mScope: sc, mElement: kAudioObjectPropertyElementMain); var v: UInt32 = 0; var sz = UInt32(4)
                    AudioObjectGetPropertyData(d0, &ad, 0, nil, &sz, &v); return v
                }
                log("lat '\(deviceName(d0))' out: dev \(u(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput)) safety \(u(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput)) buf \(u(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal)) | in: dev \(u(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput)) safety \(u(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput))")
            }
        case "state":
            log("state: \(String(describing: await ble.state()))")
        case "enter":
            log("enter: \(await ensureCapture())")
            await setLevels(a)
        case "exit":
            await exitCapture(ble)
        case "levels":
            let secs = Double(a["secs"] ?? "2")!
            ble.resetMeters()
            log("[LEVELS] \(fmtLevels(await audio.measure(secs))) meters \(ble.meterMax)")
        case "train":
            // Records USB In1-4 from 1 s before StartTraining for `secs`.
            let secs = Double(a["secs"] ?? "60")!, tag = a["tag"] ?? "train"
            guard await ensureCapture() else { return }
            await setLevels(a)
            await sleep(1.0)
            audio.recN = 0; audio.recording = true
            await sleep(1.0)
            let f0 = audio.recN
            await ble.send(NanoCommand.startTraining, "start training")
            let f1 = audio.recN
            log("TRAIN \(tag): TX start frame \(f0), write-ack frame \(f1)")
            var el = 0.0
            while el < secs, audio.recN < audio.recCap - 48000 * 3 {
                ble.resetMeters()
                let l = await audio.measure(5); el += 5
                log(String(format: "[TRAIN %@ %4.0fs] prog %d | In2 %6.1f", tag, el, ble.lastProgress, l[1]))
            }
            audio.recording = false
            saveRec(tag)
            if a["keep"] == nil { await exitCapture(ble) }
        case "hp":
            // Plays the characterisation signal on device `dev` (name substring) and records USB In1-4.
            let tag = a["tag"] ?? "hp"
            let devName = a["dev"] ?? "Cuffie"
            guard let dev = allDevices().first(where: { deviceName($0).localizedCaseInsensitiveContains(devName) && devChannels($0, kAudioObjectPropertyScopeOutput) > 0 }) else { log("no output device matching \(devName)"); return }
            if sampleRate(dev) != 48000 { setSampleRate(dev, 48000); await sleep(0.5) }
            if let v = a["vol"].flatMap(Float.init) {
                for el: UInt32 in [0, 1, 2] { _ = setDevFloat(dev, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el, v) }
            }
            log("hp dev '\(deviceName(dev))' sr \(sampleRate(dev)) vol \(String(describing: devFloat(dev, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)))/\(String(describing: devFloat(dev, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, 1)))")
            guard await ensureCapture() else { return }
            await setLevels(a)
            await sleep(1.0)
            let (sig, marks) = hpTestSignal()
            guard let pl = Player(device: dev, capacity: sig.count) else { log("player failed"); return }
            sig.withUnsafeBufferPointer { pl.buf.update(from: $0.baseAddress!, count: sig.count) }
            pl.len = sig.count
            writeWav(recDir.appendingPathComponent("\(tag)_played.wav"), pl.buf, sig.count)
            log("marks: \(marks.map { "\($0.0)@\($0.1)" }.joined(separator: " "))")
            audio.recN = 0; audio.recording = true
            await sleep(0.5)
            let f0 = audio.recN
            pl.pos = 0; pl.playing = true
            log("HP play started at rec frame \(f0)")
            var el = 0.0
            while pl.playing {
                ble.resetMeters()
                let l = await audio.measure(2); el += 2
                log(String(format: "[HP %4.0fs] In2 %6.1f dBFS | CAPTURE IN meter %d", el, l[1], ble.meterMax[0] ?? -1))
            }
            await sleep(0.5)
            audio.recording = false
            pl.stop()
            saveRec(tag)
        case "rec":
            let secs = Double(a["secs"] ?? "10")!, tag = a["tag"] ?? "rec"
            audio.recN = 0; audio.recording = true
            await sleep(secs)
            audio.recording = false
            saveRec(tag)
        case "playcap":
            // Enter capture mode, record USB In, send StartTraining, then play `file` on `dev`
            // (differential) `delay_ms` after the write ack. train=0 plays without training.
            let tag = a["tag"] ?? "playcap"
            let secs = Double(a["secs"] ?? "70")!
            let delay = Double(a["delay_ms"] ?? "0")! / 1000
            let doTrain = (a["train"] ?? "1") != "0"
            let gainLin = Float(pow(10, Double(a["db"] ?? "0")! / 20))
            guard let file = a["file"], var sig = readWav(file) else { log("cannot read file"); return }
            if gainLin != 1 { for k in sig.indices { sig[k] *= gainLin } }
            let devName = a["dev"] ?? "Cuffie"
            guard let dev = allDevices().first(where: { deviceName($0).localizedCaseInsensitiveContains(devName) && devChannels($0, kAudioObjectPropertyScopeOutput) > 0 }) else { log("no output device matching \(devName)"); return }
            if sampleRate(dev) != 48000 { setSampleRate(dev, 48000); await sleep(0.5) }
            if let v = a["vol"].flatMap(Float.init) { for el: UInt32 in [0, 1, 2] { _ = setDevFloat(dev, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el, v) } }
            guard await ensureCapture() else { return }
            await setLevels(a)
            guard let pl = Player(device: dev, capacity: sig.count) else { log("player failed"); return }
            pl.diff = (a["diff"] ?? "1") != "0"
            sig.withUnsafeBufferPointer { pl.buf.update(from: $0.baseAddress!, count: sig.count) }
            pl.len = sig.count
            log("playcap \(tag): \(sig.count) samples (\(String(format: "%.1f", Double(sig.count) / 48000)) s), peak \(String(format: "%.1f", 20 * log10(Double(sig.map { abs($0) }.max() ?? 1e-9)))) dBFS, delay \(delay * 1000) ms, train \(doTrain)")
            await sleep(1.0)
            audio.recN = 0; audio.recording = true
            await sleep(1.0)
            let f0 = audio.recN
            let sync = a["sync"] ?? "edge"
            if sync == "edge" {
                // Schedule playback `delay` after the In3 mute edge, compensated by the output device latency.
                let latFrames = Double(a["latfr"] ?? "0")!
                audio.zrun = 0; audio.edgeRecFrame = -1; audio.onsetRecFrame = -1; audio.watchOnset = false
                audio.onEdge = { [unowned pl] host in
                    pl.targetHost = host &+ UInt64((delay - latFrames / 48000) * hostTicksPerSec)
                }
                let target = Int(a["target"] ?? "3414")!   // reference edge→onset 3390 + 24 samples margin
                audio.onsetThresh = Float(pow(10, Double(a["othr"] ?? "-72")! / 20))
                pl.gapPos = Int(a["gap"] ?? "60000")!
                audio.onOnset = { [unowned pl] delta in
                    let err = delta - target
                    if abs(err) < 30000 { pl.adjust = err; pl.adjustPending = (a["closed"] ?? "1") != "0" && err != 0 }
                }
                audio.armEdge = true
            }
            if doTrain { await ble.send(NanoCommand.startTraining, "start training") }
            let f1 = audio.recN
            if sync != "edge" {
                if delay > 0 { try? await Task.sleep(for: .microseconds(Int(delay * 1e6))) }
                pl.pos = 0; pl.playing = true
            } else {
                for _ in 0..<100 { if audio.edgeRecFrame >= 0 && pl.playing { break }; await sleep(0.02) }
                log("edge at rec frame \(audio.edgeRecFrame), player late by \(pl.lateFrames) frames (negative = skipped)")
                for _ in 0..<100 { if audio.onsetRecFrame >= 0 { break }; await sleep(0.02) }
                log("onset at rec frame \(audio.onsetRecFrame): edge→onset \(audio.onsetRecFrame - audio.edgeRecFrame) frames, correction \(pl.adjust) (pending \(pl.adjustPending))")
            }
            let f2 = audio.recN
            log("PLAYCAP \(tag): TX frame \(f0), ack frame \(f1), play frame \(f2)")
            var el = 0.0
            while el < secs, audio.recN < audio.recCap - 48000 * 6 {
                ble.resetMeters()
                let l = await audio.measure(5); el += 5
                log(String(format: "[PLAYCAP %@ %4.0fs] prog %d | In2 %6.1f dBFS | playing %d", tag, el, ble.lastProgress, l[1], pl.playing ? 1 : 0))
            }
            audio.recording = false
            pl.playing = false
            pl.stop()
            saveRec(tag)
            if a["keep"] == nil { await exitCapture(ble) }
        case "wait":
            // Wait until training finishes (msg 41) or timeout, logging progress.
            let secs = Double(a["secs"] ?? "400")!
            var el = 0.0
            while el < secs {
                await sleep(5); el += 5
                log("[WAIT \(Int(el))s] prog \(ble.lastProgress)")
                if ble.events.last?.contains("trainingDone") == true { log("training done"); break }
            }
        case "quit":
            log("bye"); exit(0)
        default:
            log("unknown command \(cmd)")
        }
    }

    func loop() async {
        log("READY — write commands to \(cmdURL.path)")
        var idle = 0.0
        while true {
            if let line = try? String(contentsOf: cmdURL, encoding: .utf8) {
                try? FileManager.default.removeItem(at: cmdURL)
                for l in line.split(separator: "\n") where !l.trimmingCharacters(in: .whitespaces).isEmpty {
                    log("CMD> \(l)")
                    await run(String(l).trimmingCharacters(in: .whitespaces))
                    log("CMD_DONE \(l)")
                }
                idle = 0
            }
            await sleep(0.3); idle += 0.3
            if !ble.ready { log("BLE lost"); }
            if idle > 3600 { log("idle timeout"); exit(0) }
        }
    }
}

@MainActor func enterCapture(_ ble: BLE) async -> Bool {
    ble.ack73 = false
    await ble.send(NanoCommand.enterCaptureMode, "enter capture mode")
    for _ in 0..<40 { if ble.ack73 { break }; await sleep(0.1) }
    await sleep(0.4)
    if case .state(true, _, _, _)? = await ble.state() {
        // Mute OUT 1L monitor right away (after the ack, otherwise the Nano ignores it).
        await ble.send(NanoCommand.setCaptureValue(.outputLevel, raw: 0), "OUTPUT LEVEL 0")
        return true
    }
    log("enter capture mode not confirmed"); return false
}

@MainActor func exitCapture(_ ble: BLE) async {
    for _ in 0..<5 {
        await ble.send(NanoCommand.exitStep, "EXIT")
        await sleep(1.0)
        if case .state(false, _, _, _)? = await ble.state() { log("Back in play mode"); return }
    }
    log("WARNING: could not confirm exit from capture mode")
}

@MainActor func main() async {
    log("BringToNano probe daemon")
    let ok = await AVCaptureDevice.requestAccess(for: .audio)
    log("Mic permission: \(ok)")
    guard let dev = allDevices().first(where: { deviceName($0).localizedCaseInsensitiveContains("nano") }) else { log("Nano not found on USB"); exit(1) }
    guard let audio = Duplex(device: dev) else { log("audio start failed"); exit(1) }
    let ble = BLE(); ble.start()
    for _ in 0..<1800 { if ble.ready { break }; await sleep(0.1) }
    guard ble.ready else { log("BLE not ready after 180 s; aborting"); exit(1) }
    log("state: \(String(describing: await ble.state()))")
    await Daemon(audio: audio, ble: ble).loop()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in await main() }
app.run()
