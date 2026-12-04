import AVFoundation
import CoreAudio
import Foundation
import Observation

/// Live listening and A/B: guitar → Nano INPUT → USB (dry DI) → NAM (official plugin or built-in engine)
/// → Mac output, switchable against the Nano's own output (the capture loaded on the pedal).
@MainActor
@Observable
final class ListenController {

    enum Processor: Int, CaseIterable, Identifiable {
        case plugin, internalEngine
        var id: Int { rawValue }
        var label: String { self == .plugin ? "NAM plugin (AU)" : "Built-in engine" }
    }

    enum Source: Int, CaseIterable, Identifiable {
        case nam, nano, dry
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .nam: return "A · NAM"
            case .nano: return "B · Nano Cortex capture"
            case .dry: return "Dry DI"
            }
        }
    }

    enum PluginStatus: Equatable {
        case unknown, loading, missing
        case ready(String)
        case failed(String)
    }

    struct Meters {
        var inputs = [Float](repeating: -120, count: 8)
        var nam: Float = -120
        var nano: Float = -120
        var output: Float = -120
        var cpu: Float = 0
        var xruns: UInt32 = 0
        /// dB the Nano path is louder than the NAM path (nil until enough playing was measured).
        var loudnessDiffDB: Double?
        var playingSeconds: Double = 0
    }

    private enum Key {
        static let dry = "listen.dryChannel", nanoL = "listen.nanoLeft", nanoR = "listen.nanoRight"
        static let output = "listen.outputUID", buffer = "listen.bufferFrames", processor = "listen.processor"
        static let master = "listen.masterDB", nanoGain = "listen.nanoGainDB", ir = "listen.irPath"
    }

    // MARK: State

    private(set) var running = false
    private(set) var error: String?
    private(set) var pluginStatus: PluginStatus = .unknown
    private(set) var modelURL: URL?
    private(set) var engineStatus: String?
    private(set) var pluginModelLoaded = false
    /// Set when the plugin crashed loading the current model (it was restarted without it).
    private(set) var pluginWarning: String?
    private(set) var meters = Meters()
    private(set) var grantedBufferFrames: Int = 0

    /// Comparison setup: the Nano's preset (capture + IR, nothing else) and the plugin (model + same IR).
    enum Preparation: Equatable {
        case idle
        case working(String)
        case ready
        case failed(String)
    }
    private(set) var preparation: Preparation = .idle
    private(set) var preparationNotes: [String] = []
    /// The IR file: loaded into the plugin, and applied by the Mac to the Nano path (the Nano's cab is off).
    private(set) var irURL: URL?

    /// 1-based, as in Audio MIDI Setup.
    var dryChannel: Int { didSet { monitor.dryChannel = dryChannel - 1; defaults.set(dryChannel, forKey: Key.dry) } }
    var nanoLeftChannel: Int { didSet { monitor.nanoLeftChannel = nanoLeftChannel - 1; defaults.set(nanoLeftChannel, forKey: Key.nanoL) } }
    var nanoRightChannel: Int { didSet { monitor.nanoRightChannel = nanoRightChannel - 1; defaults.set(nanoRightChannel, forKey: Key.nanoR) } }
    /// "" = first non-Nano output (the system default if it is not the Nano).
    var outputUID: String { didSet { defaults.set(outputUID, forKey: Key.output) } }
    var bufferFrames: Int { didSet { defaults.set(bufferFrames, forKey: Key.buffer) } }
    var processor: Processor {
        didSet {
            applyProcessor()
            defaults.set(processor.rawValue, forKey: Key.processor)
        }
    }
    /// Tone browser mode: built-in engine only (models swap instantly), NAM source, cab IR applied by the Mac.
    private(set) var browsing = false
    var source: Source = .nam { didSet { monitor.source = LiveMonitorSource(rawValue: source.rawValue) ?? .NAM } }
    var inputTrimDB: Double = 0 { didSet { monitor.inputTrimDB = Float(inputTrimDB) } }
    var namGainDB: Double = 0 { didSet { monitor.namGainDB = Float(namGainDB) } }
    var nanoGainDB: Double { didSet { monitor.nanoGainDB = Float(nanoGainDB); defaults.set(nanoGainDB, forKey: Key.nanoGain) } }
    var diGainDB: Double = 0 { didSet { monitor.diGainDB = Float(diGainDB) } }
    var masterDB: Double { didSet { monitor.masterGainDB = Float(masterDB); defaults.set(masterDB, forKey: Key.master) } }

    static let bufferChoices = [64, 128, 256, 512]

    @ObservationIgnored private let monitor = LiveMonitor()
    @ObservationIgnored private let defaults = UserDefaults.standard
    private var plugin: NAMPluginHost?
    @ObservationIgnored private var engine: NAMProcessorBridge?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init() {
        defaults.register(defaults: [Key.dry: 1, Key.nanoL: 3, Key.nanoR: 4, Key.output: "", Key.buffer: 128,
                                     Key.processor: Processor.plugin.rawValue, Key.master: -6.0, Key.nanoGain: 0.0])
        dryChannel = defaults.integer(forKey: Key.dry)
        nanoLeftChannel = defaults.integer(forKey: Key.nanoL)
        nanoRightChannel = defaults.integer(forKey: Key.nanoR)
        let savedOutput = defaults.string(forKey: Key.output) ?? ""
        // A stale pick of the app's own aggregate device is never valid.
        outputUID = savedOutput.hasPrefix(AudioDeviceMonitor.ownDevicePrefix) ? "" : savedOutput
        bufferFrames = defaults.integer(forKey: Key.buffer)
        processor = Processor(rawValue: defaults.integer(forKey: Key.processor)) ?? .plugin
        masterDB = defaults.double(forKey: Key.master)
        nanoGainDB = defaults.double(forKey: Key.nanoGain)
        monitor.dryChannel = dryChannel - 1
        monitor.nanoLeftChannel = nanoLeftChannel - 1
        monitor.nanoRightChannel = nanoRightChannel - 1
        applyProcessor()
        monitor.source = .NAM
        monitor.masterGainDB = Float(masterDB)
        monitor.nanoGainDB = Float(nanoGainDB)
        if let path = defaults.string(forKey: Key.ir), FileManager.default.fileExists(atPath: path) {
            irURL = URL(fileURLWithPath: path)
        }
    }

    /// "Gateway (AU)" / "NeuralAmpModeler (AU)" once loaded.
    var pluginName: String? { plugin.map { "\($0.component.name) (AU)" } }

    var pluginAvailable: Bool { if case .ready = pluginStatus { return true } else { return false } }

    // MARK: Devices

    func outputCandidates(_ devices: AudioDeviceMonitor) -> [AudioDeviceInfo] { devices.outputCandidates }

    func resolvedOutput(_ devices: AudioDeviceMonitor) -> AudioDeviceInfo? {
        let candidates = devices.outputCandidates
        if !outputUID.isEmpty, let d = candidates.first(where: { $0.uid == outputUID }) { return d }
        if let def = Self.defaultOutputUID(), let d = candidates.first(where: { $0.uid == def }) { return d }
        return candidates.first { $0.uid == AudioDeviceMonitor.builtInHeadphonesUID } ?? candidates.first
    }

    private static func defaultOutputUID() -> String? {
        var address = AudioDeviceMonitor.address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr
        else { return nil }
        return AudioDeviceMonitor.string(id, kAudioDevicePropertyDeviceUID)
    }

    // MARK: Lifecycle

    func start(devices: AudioDeviceMonitor) {
        error = nil
        guard let nano = devices.nano else { error = "Nano Cortex not connected over USB."; return }
        guard let out = resolvedOutput(devices) else { error = "No Mac output device available."; return }
        do {
            try monitor.start(withNanoUID: nano.uid, outputUID: out.uid, bufferFrames: UInt32(bufferFrames))
            grantedBufferFrames = Int(monitor.bufferFrames)
            running = true
            monitor.readMeters(resettingPeaks: true, resetEnergy: true)
            startMeters()
        } catch {
            self.error = error.localizedDescription
            running = false
        }
    }

    func stop() {
        monitor.stop()
        running = false
        meterTimer?.invalidate()
        meterTimer = nil
        meters = Meters()
    }

    func restart(devices: AudioDeviceMonitor) {
        guard running else { return }
        stop()
        start(devices: devices)
    }

    /// Called when the window closes: stops audio and closes the plugin window (the plugin stays loaded).
    func close() {
        stop()
        plugin?.closeWindow()
    }

    private func applyProcessor() {
        monitor.processor = processor == .plugin && !browsing ? .plugin : .internal
    }

    // MARK: Tone browser

    /// Takes the live monitor for the tone browser (also from an open Listen & A/B window).
    func beginBrowsing(devices: AudioDeviceMonitor) {
        browsing = true
        applyProcessor()
        source = .nam
        monitor.setNanoIR(nil)
        if !running { start(devices: devices) }
    }

    /// Gives the monitor back to Listen & A/B. `stopAudio`: the browser window closed.
    func endBrowsing(stopAudio: Bool) {
        guard browsing else { return }
        browsing = false
        applyProcessor()
        monitor.setNAMIR(nil)
        if stopAudio { stop() }
    }

    /// Cab IR after the model in browser mode; nil = none. Returns false if the file can't be read.
    @discardableResult
    func setBrowserIR(_ url: URL?) -> Bool {
        guard let url else { monitor.setNAMIR(nil); return true }
        guard let taps = Self.loadImpulse(url) else { monitor.setNAMIR(nil); return false }
        monitor.setNAMIR(taps.withUnsafeBufferPointer { Data(buffer: $0) })
        return true
    }

    // MARK: Plugin

    func loadPluginIfNeeded(inject: Bool = true) async {
        switch pluginStatus {
        case .ready, .loading: return
        default: break
        }
        guard NAMPluginHost.findComponent() != nil else {
            pluginStatus = .missing
            if processor == .plugin { processor = .internalEngine }
            return
        }
        pluginStatus = .loading
        do {
            let host = try await NAMPluginHost.load()
            plugin = host
            monitor.setPluginRenderBlock(host.renderBlock, outputChannels: host.outputChannels)
            pluginStatus = .ready(host.displayName)
            if inject, let url = modelURL { await injectModel(url) }
        } catch {
            pluginStatus = .failed(error.localizedDescription)
            if processor == .plugin { processor = .internalEngine }
        }
    }

    func rescanPlugin() async {
        if case .ready = pluginStatus { return }
        pluginStatus = .unknown
        await loadPluginIfNeeded()
    }

    /// Hands the model to the plugin. If the plugin dies doing so (model format newer than the plugin),
    /// a clean instance is started without the model and the built-in engine takes over.
    private func injectModel(_ url: URL) async {
        guard let host = plugin else { return }
        guard let readable = Self.pluginReadableCopy(of: url) else {
            pluginModelLoaded = false
            pluginWarning = "Could not copy the model to a folder the plugin can read: load it with the plugin's model browser."
            return
        }
        var irPath = ""
        if let irURL {
            if let copy = Self.pluginReadableCopy(of: irURL, folder: "irs") {
                irPath = copy.path
            } else {
                pluginWarning = "Could not copy the IR to a folder the plugin can read: load it from the plugin window."
            }
        }
        pluginModelLoaded = host.loadModel(path: readable.path, irPath: irPath)
        if host.isAlive { host.configureForComparison(irOn: !irPath.isEmpty) }
        if pluginModelLoaded || host.isAlive { return }
        monitor.setPluginRenderBlock(nil, outputChannels: 2)
        host.shutdown()
        plugin = nil
        pluginStatus = .unknown
        let version = host.component.versionString
        await loadPluginIfNeeded(inject: false)
        pluginWarning = "\(host.component.name) \(version) crashed loading this model: it was restarted without it. "
            + "Using the built-in engine; try loading the model from the plugin window."
        if processor == .plugin { processor = .internalEngine }
    }

    /// The plugin runs inside macOS's sandboxed AU hosting service, which cannot read every folder
    /// (~/Downloads is refused: the plugin then silently keeps passing the dry signal, or older builds abort).
    /// Models are therefore copied to ~/Library/Application Support/BringToNano/models (same file name).
    static func pluginReadableCopy(of url: URL, folder: String = "models") -> URL? {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("BringToNano/\(folder)", isDirectory: true)
        if url.standardizedFileURL.deletingLastPathComponent().path == dir.standardizedFileURL.path { return url }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dst = dir.appendingPathComponent(url.lastPathComponent)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: url, to: dst)
            return dst
        } catch {
            return nil
        }
    }

    func showPluginWindow() async {
        await plugin?.showWindow()
    }

    // MARK: Model

    /// Loads `url` into the plugin (via its state) and into the built-in engine.
    /// `namGainDB`: output gain for the model (the tone browser's loudness normalisation).
    /// `onLoaded`: nil on success, else the error.
    func loadModel(url: URL, inputTrimDB trim: Double, namGainDB gain: Double = 0, onLoaded: ((String?) -> Void)? = nil) {
        if modelURL == url, engine != nil { onLoaded?(nil); return }
        modelURL = url
        inputTrimDB = trim
        namGainDB = gain
        monitor.readMeters(resettingPeaks: false, resetEnergy: true)
        pluginWarning = nil
        if !browsing { Task { await injectModel(url) } }

        engineStatus = "Loading…"
        loadTask?.cancel()
        let path = url.path
        loadTask = Task {
            let result: Result<NAMProcessorBridge, Error> = await Task.detached(priority: .userInitiated) {
                let bridge = NAMProcessorBridge(hostSampleRate: 48_000, maxBlockSize: 4096)
                do {
                    _ = try bridge.loadModel(atPath: path)
                    bridge.inputGainDB = 0
                    bridge.outputGainDB = 0
                    bridge.processThroughModel = true
                    bridge.outputMuted = false
                    return .success(bridge)
                } catch {
                    return .failure(error)
                }
            }.value
            if Task.isCancelled { return }
            switch result {
            case .success(let bridge):
                let old = engine
                monitor.setInternalEngine(bridge.engineHandle)   // waits until the RT thread let go of `old`
                engine = bridge
                _ = old
                engineStatus = nil
                onLoaded?(nil)
            case .failure(let error):
                engineStatus = error.localizedDescription
                onLoaded?(error.localizedDescription)
            }
        }
    }

    // MARK: Comparison setup

    /// Uses `url` (a .wav IR) on both sides from now on; nil = no IR.
    func setIR(_ url: URL?) {
        irURL = url
        defaults.set(url?.path, forKey: Key.ir)
    }

    /// Loads the model and the IR into the plugin, makes the Nano's loaded preset an empty one with the new
    /// capture (cab off) and applies the same IR on the Mac to the Nano path.
    func prepareComparison(app: AppState) async {
        if case .working = preparation { return }
        preparationNotes = []
        applyIROnMac()

        // NAM side
        if let model = app.namInfo?.fileURL ?? modelURL {
            preparation = .working("Loading the model…")
            if modelURL == model, engine != nil {
                await injectModel(model)
            } else {
                loadModel(url: model, inputTrimDB: app.gainStaging?.inputTrimDB ?? 0)
            }
        }

        // Nano side
        guard app.ble.isReady else {
            preparationNotes.append("The Nano Cortex isn't connected over Bluetooth: set up its preset by hand (capture, no effects, no cab).")
            preparation = .ready
            return
        }
        let result = await NanoComparePreset.prepare(
            ble: app.ble,
            captureSlot: app.capture.lastCaptureSlot,
            captureID: app.capture.lastCaptureID) { [weak self] msg in self?.preparation = .working(msg) }
        preparationNotes += result.notes
        monitor.readMeters(resettingPeaks: false, resetEnergy: true)
        preparation = .ready
    }

    private func applyIROnMac() {
        guard let irURL else { monitor.setNanoIR(nil); return }
        guard let taps = Self.loadImpulse(irURL) else {
            monitor.setNanoIR(nil)
            preparationNotes.append("Could not read the IR file.")
            return
        }
        monitor.setNanoIR(taps.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    /// Mono float32 at 48 kHz, at most `maxTaps` samples.
    static func loadImpulse(_ url: URL, maxTaps: Int = 8192) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil else { return nil }
        var source = buffer
        if file.processingFormat.sampleRate != 48_000 {
            guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                          channels: file.processingFormat.channelCount, interleaved: false),
                  let converter = AVAudioConverter(from: file.processingFormat, to: fmt),
                  let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(
                      Double(buffer.frameLength) * 48_000 / file.processingFormat.sampleRate) + 1024) else { return nil }
            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed { status.pointee = .endOfStream; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if error != nil { return nil }
            source = out
        }
        guard let ch = source.floatChannelData, source.frameLength > 0 else { return nil }
        let n = min(Int(source.frameLength), maxTaps)
        let channels = Int(source.format.channelCount)
        var taps = [Float](repeating: 0, count: n)
        for c in 0..<channels {
            for i in 0..<n { taps[i] += ch[c][i] / Float(channels) }
        }
        // Fade the last 5 % so a truncated tail does not click.
        let fade = max(1, n / 20)
        for i in 0..<fade { taps[n - 1 - i] *= Float(i) / Float(fade) }
        return taps
    }

    // MARK: Levels

    /// Sets the NAM gain so that both paths have the same loudness (RMS over the measured playing).
    func matchLoudness() {
        guard let diff = meters.loudnessDiffDB else { return }
        namGainDB = max(-40, min(40, namGainDB + diff))
        monitor.readMeters(resettingPeaks: false, resetEnergy: true)
    }

    func resetLoudnessMeasurement() {
        monitor.readMeters(resettingPeaks: false, resetEnergy: true)
    }

    /// Developer test (automation `reamp`): plays `samples` into the Nano via USB Out 3 (→ INPUT in play mode)
    /// and returns USB In 1…4 recorded over the same frames (+ 1 s tail).
    func reamp(_ samples: [Float]) async -> [[Float]]? {
        guard running else { return nil }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        guard monitor.startReamp(data, nanoOutChannel: 2, tailFrames: 48_000) else { return nil }
        while !monitor.reampFinished { try? await Task.sleep(for: .milliseconds(100)) }
        return (0..<4).map { ch in
            let d = monitor.reampRecording(forChannel: ch)
            return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
    }

    func toggleAB() {
        source = source == .nam ? .nano : .nam
    }

    private func startMeters() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollMeters() }
        }
    }

    private func pollMeters() {
        let m = monitor.readMeters(resettingPeaks: true, resetEnergy: false)
        var out = Meters()
        withUnsafeBytes(of: m.inputPeak) { raw in
            let peaks = raw.bindMemory(to: Float.self)
            out.inputs = (0..<8).map { AudioMeters.db(peaks[$0]) }
        }
        out.nam = AudioMeters.db(m.namPeak)
        out.nano = AudioMeters.db(m.nanoPeak)
        out.output = AudioMeters.db(m.outputPeak)
        out.cpu = m.cpuLoad
        out.xruns = m.xruns
        out.playingSeconds = m.playingSeconds
        if m.playingSeconds >= 1.5, m.namEnergy > 1e-9, m.nanoEnergy > 1e-9 {
            out.loudnessDiffDB = 10 * log10(m.nanoEnergy / m.namEnergy)
        }
        // Engine garbage (models replaced on the RT thread).
        engine?.collectGarbage()
        meters = out
    }
}
