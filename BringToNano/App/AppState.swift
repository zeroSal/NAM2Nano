import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// Centralised wizard state machine.
@MainActor
@Observable
final class AppState {

    enum Step: Int, CaseIterable, Identifiable, Comparable {
        case usb, bluetooth, calibration, nam, metadata, capture

        var id: Int { rawValue }
        static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }

        var title: String {
            switch self {
            case .usb: return "Connect"
            case .bluetooth: return "Bluetooth"
            case .calibration: return "Setup"
            case .nam: return "Model"
            case .metadata: return "Name"
            case .capture: return "Capture"
            }
        }

        var symbol: String {
            switch self {
            case .usb: return "cable.connector"
            case .bluetooth: return "dot.radiowaves.left.and.right"
            case .calibration: return "point.3.connected.trianglepath.dotted"
            case .nam: return "waveform.path.ecg"
            case .metadata: return "tag"
            case .capture: return "record.circle"
            }
        }
    }

    /// Progress of a long-running calibration task.
    enum TaskState: Equatable {
        case idle
        case running(String, Double?)
        case failed(String)

        var isRunning: Bool { if case .running = self { return true } else { return false } }
    }

    struct LoadedStimulus {
        var ref: StimulusReference
        var samples: [Float]
    }

    enum ModelLoad: Equatable {
        case none
        case parsing
        case rendering
        case ready
        case failed(String)
    }

    // MARK: State

    var step: Step = .usb
    let settings: AppSettings
    let deviceMonitor = AudioDeviceMonitor()
    let audio: NanoAudioEngine
    let ble: NanoBLEManager
    let capture = CaptureSession()
    let calibrator: CaptureCalibrator
    let listen = ListenController()

    private(set) var audioError: String?

    private(set) var stimulus: LoadedStimulus?
    private(set) var outputCalibration: OutputPathCalibration?
    private(set) var stimulusTask: TaskState = .idle
    private(set) var outputTask: TaskState = .idle

    private(set) var namInfo: NAMModelInfo?
    private(set) var modelLoad: ModelLoad = .none
    private(set) var gainStaging: GainStaging?
    private(set) var playback: PreparedPlayback?
    var metadata = NanoCaptureMetadata()
    /// Where the model came from (e.g. "TONE3000: <tone> by <creator>"), added to the capture notes.
    private(set) var namSource: String?
    let toneBrowser = ToneBrowserController()

    @ObservationIgnored private var started = false
    @ObservationIgnored private var audioStartTask: Task<Bool, Never>?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var automation: Automation?

    init() {
        let settings = AppSettings()
        let audio = NanoAudioEngine()
        let ble = NanoBLEManager()
        self.settings = settings
        self.audio = audio
        self.ble = ble
        self.calibrator = CaptureCalibrator(audio: audio, ble: ble, settings: settings)
        if let (ref, samples) = CalibrationStore.loadStimulus() { stimulus = LoadedStimulus(ref: ref, samples: samples) }
        outputCalibration = CalibrationStore.loadOutputPath()
    }

    // MARK: Derived

    var usbReady: Bool { (deviceMonitor.nano?.isAt48k ?? false) && audio.runState.isRunning }
    var bleReady: Bool { ble.isReady }

    var outputCalibrationValid: Bool {
        guard let c = outputCalibration, let d = deviceMonitor.captureOutput else { return false }
        return c.deviceUID == d.uid
    }

    var calibrationReady: Bool { stimulus != nil && outputCalibrationValid }
    var hardwareReady: Bool { usbReady && bleReady && calibrationReady }
    var calibrationBusy: Bool { stimulusTask.isRunning || outputTask.isRunning }

    var playbackReady: Bool {
        guard let p = playback else { return false }
        return p.isValid(stimulus: stimulus?.ref, calibration: outputCalibration)
    }

    func isSatisfied(_ s: Step) -> Bool {
        switch s {
        case .usb: return usbReady
        case .bluetooth: return bleReady
        case .calibration: return calibrationReady
        case .nam: return namInfo != nil && playbackReady
        case .metadata: return metadata.isNameValid
        case .capture: if case .done = capture.phase { return true } else { return false }
        }
    }

    var canContinue: Bool { isSatisfied(step) && step != .capture && !calibrationBusy }

    /// A step is reachable when every previous step is satisfied.
    func isReachable(_ s: Step) -> Bool {
        Step.allCases.filter { $0 < s }.allSatisfy(isSatisfied)
    }

    // MARK: Lifecycle

    func onLaunch() {
        guard !started else { return }
        started = true
        deviceMonitor.preferredOutputUID = settings.outputDeviceUID
        deviceMonitor.start()
        applyChannels()
        observeDevice()
        Task { await deviceChanged() }
        if Automation.isEnabled {
            automation = Automation(app: self)
            automation?.start()
        }
    }

    /// Reacts to the Nano appearing / disappearing on USB.
    private func observeDevice() {
        withObservationTracking {
            _ = deviceMonitor.nano
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeDevice()
                await self.deviceChanged()
            }
        }
    }

    private func deviceChanged() async {
        guard let nano = deviceMonitor.nano else {
            listen.stop()
            if audio.runState.isRunning {
                if capture.canCancel { capture.cancel(app: self) }
                audio.stop()
            }
            return
        }
        if audio.device?.id != nano.id || !audio.runState.isRunning {
            _ = await ensureAudioRunning()
        }
    }

    /// Starts the AUHAL on the Nano if needed. Concurrent callers share one start attempt.
    @discardableResult
    func ensureAudioRunning() async -> Bool {
        if audio.runState.isRunning { return true }
        if let pending = audioStartTask { return await pending.value }
        guard let nano = deviceMonitor.nano else { audioError = "Nano Cortex not connected."; return false }
        let task = Task { @MainActor () -> Bool in
            do {
                self.applyChannels()
                try await self.audio.start(device: nano, bufferFrames: UInt32(self.settings.bufferFrames))
                self.audioError = nil
                return true
            } catch {
                self.audioError = error.localizedDescription
                return false
            }
        }
        audioStartTask = task
        let ok = await task.value
        audioStartTask = nil
        return ok
    }

    func restartAudio() async {
        audio.stop()
        _ = await ensureAudioRunning()
    }

    func applyChannels() {
        audio.setCaptureInChannel(max(0, settings.captureInChannel - 1))
    }

    func applyOutputDevice() {
        deviceMonitor.preferredOutputUID = settings.outputDeviceUID
    }

    // MARK: Navigation

    func goNext() {
        guard canContinue, let next = Step(rawValue: step.rawValue + 1) else { return }
        go(to: next)
    }

    func goBack() {
        guard !capture.phase.isActive, !calibrationBusy, let prev = Step(rawValue: step.rawValue - 1) else { return }
        go(to: prev)
    }

    func go(to target: Step) {
        guard isReachable(target), !capture.phase.isActive, !calibrationBusy else { return }
        step = target
        switch target {
        case .bluetooth:
            if !ble.isReady { ble.start() }
        case .calibration:
            Task { await ensureAudioRunning() }
        case .nam:
            if namInfo != nil, !playbackReady { preparePlayback() }
        case .metadata:
            if metadata.name.isEmpty, let info = namInfo {
                metadata = .prefilled(from: info)
                if let src = namSource { metadata.notes = "\(src) · \(metadata.notes)" }
            }
        case .capture:
            listen.stop()   // the Mac output and the Nano must be free for the capture
            switch capture.phase {
            case .failed, .cancelled: capture.reset()
            default: break
            }
        default:
            break
        }
    }

    /// "Capture another .nam file": keep USB, BLE and calibration, restart from step 4.
    func captureAnother() {
        capture.reset()
        namInfo = nil
        namSource = nil
        modelLoad = .none
        gainStaging = nil
        playback = nil
        metadata = NanoCaptureMetadata()
        step = .nam
    }

    // MARK: Step 3 — calibration

    func recordStimulus() {
        guard !calibrationBusy else { return }
        stimulusTask = .running("Preparing…", nil)
        Task {
            guard await ensureAudioRunning() else {
                stimulusTask = .failed(audioError ?? "Audio unavailable")
                return
            }
            do {
                let (ref, samples) = try await calibrator.recordStimulus(previous: stimulus.map { ($0.ref, $0.samples) }) { [weak self] msg, p in
                    self?.stimulusTask = .running(msg, p)
                }
                stimulus = LoadedStimulus(ref: ref, samples: samples)
                stimulusTask = .idle
                playback = nil
            } catch {
                stimulusTask = .failed(error.localizedDescription)
            }
        }
    }

    func calibrateOutput() {
        guard !calibrationBusy else { return }
        guard let device = deviceMonitor.captureOutput else {
            outputTask = .failed("Plug the cable into your Mac's headphone output.")
            return
        }
        outputTask = .running("Preparing…", nil)
        Task {
            guard await ensureAudioRunning() else {
                outputTask = .failed(audioError ?? "Audio unavailable")
                return
            }
            do {
                outputCalibration = try await calibrator.calibrateOutput(device: device) { [weak self] msg, p in
                    self?.outputTask = .running(msg, p)
                }
                outputTask = .idle
                playback = nil
            } catch {
                outputTask = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Step 4 — model

    func selectNAM(url: URL, source: String? = nil) {
        guard !capture.phase.isActive else { return }
        namSource = source
        modelLoad = .parsing
        namInfo = nil
        gainStaging = nil
        playback = nil
        metadata = NanoCaptureMetadata()
        Task {
            do {
                let info = try await Task.detached(priority: .userInitiated) { try NAMParser.parse(url: url) }.value
                namInfo = info
                gainStaging = GainStaging.compute(for: info, settings: settings)
                preparePlayback()
            } catch {
                modelLoad = .failed(error.localizedDescription)
            }
        }
    }

    /// Renders the stored capture signal through the model and compensates it for the output path.
    func preparePlayback() {
        guard let info = namInfo, let stim = stimulus, let cal = outputCalibration else { return }
        let staging = GainStaging.compute(for: info, settings: settings)
        gainStaging = staging
        modelLoad = .rendering
        playback = nil
        prepareTask?.cancel()
        let url = info.fileURL
        let target = settings.captureInTargetPeakDB
        prepareTask = Task {
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try PlaybackPreparer.prepare(modelURL: url, stimulus: stim.samples, stimulusRef: stim.ref,
                                                 calibration: cal, inputTrimDB: staging.inputTrimDB, targetPeakDB: target)
                }.value
                if Task.isCancelled { return }
                playback = prepared
                modelLoad = .ready
            } catch {
                if Task.isCancelled { return }
                modelLoad = .failed(error.localizedDescription)
            }
        }
    }

    func recomputeGainStaging() {
        if namInfo != nil { preparePlayback() }
    }

    func chooseNAMWithPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "nam") ?? .namModel]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Choose a Neural Amp Modeler model"
        if panel.runModal() == .OK, let url = panel.url { selectNAM(url: url) }
    }
}
