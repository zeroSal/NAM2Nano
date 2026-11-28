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
        static let master = "listen.masterDB", nanoGain = "listen.nanoGainDB"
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

    /// 1-based, as in Audio MIDI Setup.
    var dryChannel: Int { didSet { monitor.dryChannel = dryChannel - 1; defaults.set(dryChannel, forKey: Key.dry) } }
    var nanoLeftChannel: Int { didSet { monitor.nanoLeftChannel = nanoLeftChannel - 1; defaults.set(nanoLeftChannel, forKey: Key.nanoL) } }
    var nanoRightChannel: Int { didSet { monitor.nanoRightChannel = nanoRightChannel - 1; defaults.set(nanoRightChannel, forKey: Key.nanoR) } }
    /// "" = first non-Nano output (the system default if it is not the Nano).
    var outputUID: String { didSet { defaults.set(outputUID, forKey: Key.output) } }
    var bufferFrames: Int { didSet { defaults.set(bufferFrames, forKey: Key.buffer) } }
    var processor: Processor {
        didSet {
            monitor.processor = processor == .plugin ? .plugin : .internal
            defaults.set(processor.rawValue, forKey: Key.processor)
        }
    }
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
        monitor.processor = processor == .plugin ? .plugin : .internal
        monitor.source = .NAM
        monitor.masterGainDB = Float(masterDB)
        monitor.nanoGainDB = Float(nanoGainDB)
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
        pluginModelLoaded = host.loadModel(path: readable.path)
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
    /// Models are therefore copied to ~/Library/Application Support/NAM2Nano/models (same file name).
    static func pluginReadableCopy(of url: URL) -> URL? {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("NAM2Nano/models", isDirectory: true)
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
    func loadModel(url: URL, inputTrimDB trim: Double) {
        if modelURL == url, engine != nil { return }
        modelURL = url
        inputTrimDB = trim
        namGainDB = 0
        monitor.readMeters(resettingPeaks: false, resetEnergy: true)
        pluginWarning = nil
        Task { await injectModel(url) }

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
            case .failure(let error):
                engineStatus = error.localizedDescription
            }
        }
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
