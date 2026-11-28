import Foundation

enum CalibrationError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// Capture-mode control over BLE plus the two one-off calibrations of step 3:
///  1. recording the Nano's own capture stimulus (cable OUT 2R → CAPTURE IN);
///  2. measuring the Mac output → CAPTURE IN path (cable type, level, response, clock drift).
@MainActor
final class CaptureCalibrator {

    private let audio: NanoAudioEngine
    private let ble: NanoBLEManager
    private let settings: AppSettings

    init(audio: NanoAudioEngine, ble: NanoBLEManager, settings: AppSettings) {
        self.audio = audio
        self.ble = ble
        self.settings = settings
    }

    private var link: CLHandle { audio.link.handle }

    private func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }

    // MARK: Capture mode

    /// Asks the Nano for its state; nil if no reply.
    func queryCaptureMode() async -> Bool? {
        ble.requestState()
        let reply = await ble.waitFor(timeout: 2) { if case .state = $0 { return true } else { return false } }
        if case .state(let capture, _, _, _)? = reply { return capture }
        return nil
    }

    /// Enters a *fresh* capture mode (leaving any previous one first), then sets the levels.
    /// The levels are sent only after the Nano acknowledged message 73: values sent earlier are ignored.
    func enterFreshCaptureMode(outputLevelRaw: Int?, captureInRaw: Int?) async -> Bool {
        if await queryCaptureMode() == true {
            await exitCaptureMode()
        }
        ble.send(NanoCommand.enterCaptureMode, label: "Enter capture mode")
        _ = await ble.waitFor(timeout: 3) { if case .other(let t) = $0, t == 73 { return true } else { return false } }
        await sleep(0.3)
        guard await queryCaptureMode() == true else { return false }
        if let o = outputLevelRaw {
            ble.send(NanoCommand.setCaptureValue(.outputLevel, raw: o), label: "OUTPUT LEVEL = \(o)")
        }
        if let g = captureInRaw {
            ble.send(NanoCommand.setCaptureValue(.captureInGain, raw: g), label: "CAPTURE IN = \(g)")
        }
        await sleep(0.3)
        return true
    }

    /// Sends EXIT until the Nano reports play mode. EXIT is ignored while the Nano trains.
    @discardableResult
    func exitCaptureMode(maxExits: Int = 6) async -> Bool {
        for _ in 0..<maxExits {
            guard ble.isReady else { return false }
            if await queryCaptureMode() == false { return true }
            ble.send(NanoCommand.exitStep, label: "Exit")
            await sleep(0.9)
        }
        return await queryCaptureMode() == false
    }

    /// Waits for the end of the Nano's training (message 41), reporting progress 0...1.
    func waitForTrainingDone(timeout: TimeInterval, progress: @escaping (Double) -> Void) async -> Bool {
        let flag = DoneFlag()
        let events = ble.events()
        let watcher = Task { @MainActor in
            for await e in events {
                switch e {
                case .trainingProgress(let raw): progress(min(1, Double(raw) / 255))
                case .trainingDone: flag.done = true; return
                default: break
                }
            }
        }
        defer { watcher.cancel() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !flag.done, ble.isReady, !Task.isCancelled {
            await sleep(0.5)
        }
        return flag.done
    }

    // MARK: 1. Stimulus

    /// Records the Nano's capture stimulus. Requires the patch cable OUT 2R (CAPTURE OUT) → CAPTURE IN.
    /// Takes about 3½ minutes: the Nano insists on finishing its (useless) training before it can be left.
    /// After CLArmEdge: waits up to 0.5 s for the marker channel to carry any signal. A channel that is already
    /// digital zero (noise gate) would make the edge undetectable.
    func markerIsLive() async -> Bool {
        for _ in 0..<25 {
            if CLMarkerSawSignal(link) { return true }
            await sleep(0.02)
        }
        return CLMarkerSawSignal(link)
    }

    func recordStimulus(status: @escaping (String, Double?) -> Void) async throws -> (StimulusReference, [Float]) {
        guard ble.isReady else { throw CalibrationError.message("Bluetooth not connected.") }
        guard audio.runState.isRunning else { throw CalibrationError.message("Nano USB audio not running.") }

        status("Putting the Nano into capture mode…", nil)
        guard await enterFreshCaptureMode(outputLevelRaw: nil, captureInRaw: 0) else {
            throw CalibrationError.message("The Nano did not enter capture mode.")
        }
        let outputLevel = ble.outputLevelRaw ?? 172

        CLStartRecording(link)
        await sleep(0.4)
        CLArmEdge(link)
        guard await markerIsLive() else {
            CLDisarmEdge(link)
            CLStopRecording(link)
            await exitCaptureMode()
            throw CalibrationError.message("USB In \(settings.markerChannel) is completely silent before the start, so the Nano's start marker cannot be detected. "
                + "The current preset probably has a noise gate (or a muted output): select a preset without noise gate and retry.")
        }
        let sanityWatch = SanityWatch(ble: ble)
        defer { sanityWatch.stop() }
        status("Starting the Nano's capture signal…", 0)
        ble.send(NanoCommand.startTraining, label: "Start training (stimulus recording)")

        var waited = 0.0
        while CLEdgeFrame(link) < 0 {
            await sleep(0.05); waited += 0.05
            if waited > 4 {
                CLDisarmEdge(link)
                CLStopRecording(link)
                await exitCaptureMode()
                throw CalibrationError.message("No sync marker from the Nano (USB In \(settings.markerChannel) never went silent). Check the channel settings.")
            }
        }
        let edge = CLEdgeFrame(link)
        let recStart = CLRecordStartFrame(link)
        let total = 53.0
        while true {
            let n = Int(CLRecordedFrames(link))
            let afterEdge = Double(Int64(n) + recStart - edge) / SignalMath.sampleRate
            status("Recording the capture signal… \(Int(afterEdge)) / \(Int(total)) s", min(1, afterEdge / total))
            if afterEdge >= total || n >= CaptureLinkBox.maxRecordFrames - 48_000 { break }
            if let s = sanityWatch.status, s != 2 { break }
            await sleep(0.25)
        }
        CLStopRecording(link)
        let n = Int(CLRecordedFrames(link))
        let rec = Array(UnsafeBufferPointer(start: CLRecordData(link), count: n))
        CalibrationStore.saveDiagnostic(rec, name: "stimulus-recording")

        // Locate the onset (first sample above −60 dBFS after the edge).
        let edgeIdx = Int(edge - recStart)
        let onset = rec.withUnsafeBufferPointer { SignalMath.firstCrossing($0, threshold: 1e-3, from: max(0, edgeIdx)) }
        guard let onset, onset - edgeIdx < 48_000 else {
            await finishAfterTraining(status: status)
            throw CalibrationError.message("No signal on CAPTURE IN. Connect a cable from OUT 2R (CAPTURE OUT) to CAPTURE IN and retry.")
        }
        // Stimulus end: the Nano mutes CAPTURE IN (exact zeros) right after it.
        var end = min(rec.count, onset + Int(51 * SignalMath.sampleRate))
        var muted = false
        var zeros = 0
        for i in onset..<end {
            if rec[i] == 0 { zeros += 1; if zeros == 2400 { end = i - 2399; muted = true; break } } else { zeros = 0 }
        }
        let pre = 200
        var stim = Array(rec[(onset - pre)..<end])
        for i in 0..<(pre - 50) { stim[i] = 0 }
        let peakDB = SignalMath.db(SignalMath.peak(stim))
        let seconds = Double(stim.count) / SignalMath.sampleRate

        status("Waiting for the Nano to finish its training (cannot be skipped)…", 0)
        let sanity = sanityWatch.status
        await finishAfterTraining(status: status)

        if sanity == 0 { throw CalibrationError.message("The Nano reported no/low signal: check the OUT 2R → CAPTURE IN cable.") }
        guard seconds > 40 else {
            throw CalibrationError.message(String(format: "The recorded signal is too short (%.1f s): retry.", seconds))
        }
        guard peakDB < -0.2 else {
            throw CalibrationError.message("The capture signal clipped on CAPTURE IN: turn BOOST off and retry.")
        }
        let ref = StimulusReference(frames: stim.count, onsetIndex: pre, edgeToOnset: onset - edgeIdx,
                                    endIndex: muted ? stim.count : nil, peakDB: peakDB,
                                    outputLevelRaw: outputLevel, recordedAt: Date(), firmware: ble.firmwareVersion)
        try CalibrationStore.saveStimulus(ref, samples: stim)
        return (ref, stim)
    }

    private func finishAfterTraining(status: @escaping (String, Double?) -> Void) async {
        if await queryCaptureMode() == true {
            _ = await waitForTrainingDone(timeout: 300) { p in
                status("Waiting for the Nano to finish its training (cannot be skipped)…", p)
            }
        }
        status("Leaving capture mode…", nil)
        await exitCaptureMode()
    }

    // MARK: 2. Output path

    /// Measures the Mac output → CAPTURE IN path. Requires the cable from the Mac output to CAPTURE IN.
    /// Runs in play mode: USB In 2 streams CAPTURE IN (pre gain) in both modes, so no BLE is needed.
    func calibrateOutput(device: AudioDeviceInfo, status: @escaping (String, Double?) -> Void) async throws -> OutputPathCalibration {
        guard audio.runState.isRunning else { throw CalibrationError.message("Nano USB audio not running.") }
        if ble.isReady, await queryCaptureMode() == true {
            status("Leaving capture mode…", nil)
            await exitCaptureMode()
        }
        let player = audio.player
        status("Starting \(device.name)…", nil)
        try player.start(device: device, volume: Float(settings.outputVolume))
        CLSetPlayerGain(link, 1)
        defer {
            CLStopPlayback(link)
            player.stop()
        }
        // Built-in outputs take a moment to wake up: wait for the render callback to run.
        var warm = 0.0
        while CLPlayerFrame(link) < 9600, warm < 3 { await sleep(0.05); warm += 0.05 }
        guard CLPlayerFrame(link) >= 9600 else { throw CalibrationError.message("\(device.name) does not start.") }

        CLStartRecording(link)
        await sleep(0.3)

        // a) cable type: same 1 kHz tone with each drive mode
        let tone = Self.sine(1000, dB: -20, seconds: 0.7)
        var levels: [OutputDriveMode: Double] = [:]
        for (i, mode) in OutputDriveMode.allCases.enumerated() {
            status("Checking the cable (\(mode.shortTitle))…", Double(i) / 8)
            CLSetDriveMode(link, mode.clMode)
            _ = tone.withUnsafeBufferPointer { CLSetPlayback(link, $0.baseAddress, Int32($0.count)) }
            CLStartPlaybackAt(link, CLPlayerFrame(link) + 2400)
            await sleep(0.4)
            let r0 = Int(CLRecordedFrames(link))
            await sleep(0.2)
            let r1 = Int(CLRecordedFrames(link))
            let lvl = SignalMath.db(SignalMath.rms(UnsafeBufferPointer(start: CLRecordData(link) + r0, count: max(0, r1 - r0))))
            levels[mode] = lvl
            while CLPlaybackState(link) != CLPlayFinished { await sleep(0.05) }
            await sleep(0.15)
        }
        let best = Self.chooseDriveMode(levels)
        guard let best, (levels[best] ?? -200) > -85 else {
            CLStopRecording(link)
            throw CalibrationError.message("No signal from \(device.name) reaches CAPTURE IN. Check the cable and the output volume.")
        }
        var notes: [String] = []
        let l = levels[.left] ?? -200, r = levels[.right] ?? -200
        if abs(l - r) > 20, (levels[.balanced] ?? -200) < max(l, r) + 3 {
            let dead = l < r ? "left (tip)" : "right (ring)"
            notes.append("Only one leg of the cable reaches CAPTURE IN (the \(dead) channel is missing). With a TRS→XLR cable, push the 3.5 mm plug fully in: balanced wiring gives +6 dB.")
        }

        // b) response, gain, drift, noise with the chosen mode
        status("Measuring level, frequency response and clock drift (\(best.shortTitle))…", 0.5)
        CLSetDriveMode(link, best.clMode)
        let ess = Self.ess(seconds: 4, dB: -12)
        let long = Self.sine(1000, dB: -12, seconds: 6)
        var signal = [Float](repeating: 0, count: 9600)
        let essStart = signal.count
        signal += ess
        signal += [Float](repeating: 0, count: 14_400)
        let sineStart = signal.count
        signal += long
        signal += [Float](repeating: 0, count: 24_000)
        _ = signal.withUnsafeBufferPointer { CLSetPlayback(link, $0.baseAddress, Int32($0.count)) }
        let recBefore = Int(CLRecordedFrames(link))
        CLStartPlaybackAt(link, CLPlayerFrame(link) + 2400)
        let seconds = Double(signal.count) / SignalMath.sampleRate
        var t = 0.0
        while CLPlaybackState(link) != CLPlayFinished {
            await sleep(0.1); t += 0.1
            status("Measuring level, frequency response and clock drift (\(best.shortTitle))…", 0.5 + 0.5 * min(1, t / seconds))
            if t > seconds + 3 { break }
        }
        await sleep(0.3)
        CLStopRecording(link)
        let n = Int(CLRecordedFrames(link))
        let rec = Array(UnsafeBufferPointer(start: CLRecordData(link), count: n))
        CalibrationStore.saveDiagnostic(rec, name: "output-calibration")

        // Locate the playback in the recording via the ESS.
        let searchStart = recBefore
        let tail = Array(rec[searchStart...])
        guard let found = SignalMath.locate(ess, in: tail), abs(found.ncc) > 0.2 else {
            throw CalibrationError.message("Could not find the test sweep on CAPTURE IN. Check the cable and retry.")
        }
        let lag = found.index
        let inverted = found.ncc < 0
        if inverted {
            notes.append("The cable inverts the polarity (the signal reaches CAPTURE IN through the XLR cold pin): the app compensates it.")
        }
        let base = searchStart + lag - essStart // recording index of playback sample 0
        func recSlice(_ from: Int, _ count: Int) -> [Float] {
            let a = max(0, base + from), b = min(rec.count, base + from + count)
            return a < b ? Array(rec[a..<b]) : []
        }
        let essRec = recSlice(essStart - 2400, ess.count + 9600)
        let essPlayed = [Float](repeating: 0, count: 2400) + ess
        let response = SignalMath.smoothedResponse(recorded: essRec, played: essPlayed)
        let sineRec = recSlice(sineStart + 24_000, long.count - 48_000)
        let gain = SignalMath.db(SignalMath.rms(sineRec, 0..<sineRec.count)) - SignalMath.db(pow(10, -12.0 / 20) / sqrt(2))
        let drift = SignalMath.sineFrequencyErrorPPM(sineRec, nominal: 1000) ?? 0
        let noiseRec = recSlice(sineStart + long.count + 4800, 14_400)
        let noise = SignalMath.db(SignalMath.rms(noiseRec, 0..<noiseRec.count))

        let cal = OutputPathCalibration(deviceUID: device.uid, deviceName: device.name, driveMode: best,
                                        volumeScalar: Float(settings.outputVolume), gainDB: gain, responseDB: response,
                                        driftPPM: drift, noiseFloorDB: noise, measuredAt: Date(),
                                        modeLevelsDB: Dictionary(uniqueKeysWithValues: levels.map { ($0.key.rawValue, $0.value) }),
                                        notes: notes, invertedPolarity: inverted)
        try CalibrationStore.saveOutputPath(cal)
        return cal
    }

    /// Balanced if L−R is clearly louder than a single leg (TRS→XLR); otherwise the loudest of
    /// left / mono / right (in this order of preference when they are equal).
    static func chooseDriveMode(_ levels: [OutputDriveMode: Double]) -> OutputDriveMode? {
        let single = max(levels[.left] ?? -200, levels[.right] ?? -200)
        if let bal = levels[.balanced], bal >= single + 3, bal >= (levels[.mono] ?? -200) { return .balanced }
        let order: [OutputDriveMode] = [.left, .mono, .right, .balanced]
        guard let loudest = levels.values.max() else { return nil }
        return order.first { (levels[$0] ?? -200) >= loudest - 1 }
    }

    // MARK: Test signals

    static func sine(_ f: Double, dB: Double, seconds: Double) -> [Float] {
        let a = pow(10, dB / 20)
        let n = Int(seconds * SignalMath.sampleRate)
        return (0..<n).map { k in
            let fade = min(1.0, Double(k) / 480, Double(n - k) / 480)
            return Float(a * fade * sin(2 * .pi * f * Double(k) / SignalMath.sampleRate))
        }
    }

    static func ess(seconds: Double, dB: Double, f1: Double = 20, f2: Double = 20_000) -> [Float] {
        let a = pow(10, dB / 20)
        let n = Int(seconds * SignalMath.sampleRate)
        let l = seconds / log(f2 / f1)
        return (0..<n).map { k in
            let t = Double(k) / SignalMath.sampleRate
            let fade = min(1.0, Double(k) / 2400, Double(n - k) / 2400)
            return Float(a * fade * sin(2 * .pi * f1 * l * (exp(t / l) - 1)))
        }
    }
}

@MainActor
final class DoneFlag { var done = false }

/// Collects the first sanity status (message 93) reported by the Nano.
@MainActor
final class SanityWatch {
    private(set) var status: Int?
    private var task: Task<Void, Never>?

    init(ble: NanoBLEManager) {
        let events = ble.events()
        task = Task { @MainActor [weak self] in
            for await e in events {
                if case .sanity(let s) = e, self?.status == nil { self?.status = s }
            }
        }
    }

    func stop() { task?.cancel(); task = nil }
}
