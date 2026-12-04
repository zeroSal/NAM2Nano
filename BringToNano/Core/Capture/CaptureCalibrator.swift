import Foundation

enum CalibrationError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// Capture-mode control over BLE plus the two one-off calibrations of step 3:
///  1. recording the Nano's own capture signal from USB In 1 (patch cable OUT 2R → INPUT);
///  2. measuring the Mac output → CAPTURE IN path (cable type, level, response, clock drift).
@MainActor
final class CaptureCalibrator {

    private let audio: NanoAudioEngine
    private let ble: NanoBLEManager
    private let settings: AppSettings
    /// Why the last `enterFreshCaptureMode` failed, for the UI.
    private(set) var captureModeFailure = "The Nano Cortex didn't respond. Try again."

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
        switch await queryCaptureMode() {
        case true?:
            break
        case false?:
            // It answers but ignores the command: the pedal is locked (unlocked by holding EXIT for 3 s).
            captureModeFailure = "The Nano Cortex stayed in play mode: it is probably locked. Hold EXIT for 3 seconds to unlock it, then try again."
            return false
        case nil:
            captureModeFailure = "The Nano Cortex didn't respond over Bluetooth. Try again, or reconnect it in step 2."
            return false
        }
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

    /// Records the Nano's capture signal from USB In 1, with the same cables as a capture: patch cable
    /// OUT 2R → INPUT (guitar unplugged). On some starts the signal does not reach In 1: EXIT and start again.
    /// About a minute: the recording is left with EXIT (CAPTURE IN gets nothing, so the Nano does not train).
    /// `previous`: an earlier recording, used as the template to find the start (otherwise the opening sweep is detected).
    func recordStimulus(previous: (StimulusReference, [Float])?,
                        status: @escaping (String, Double?) -> Void) async throws -> (StimulusReference, [Float]) {
        guard ble.isReady else { throw CalibrationError.message("Connect Bluetooth first (step 2).") }
        guard audio.runState.isRunning else { throw CalibrationError.message("The Nano Cortex isn't connected over USB.") }

        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            status(attempt == 1 ? "Starting…" : "Trying again…", nil)
            guard await enterFreshCaptureMode(outputLevelRaw: nil, captureInRaw: 0) else {
                throw CalibrationError.message(captureModeFailure)
            }
            let outputLevel = ble.outputLevelRaw ?? 172
            CLStartRecording(link)
            await sleep(0.4)
            status("Starting…", 0)
            ble.send(NanoCommand.startTraining, label: "Start training (capture-signal recording)")

            // Onset of the capture signal on In 1 (whatever else INPUT carries before it, e.g. a decaying feedback tail).
            var onset: Int?
            var waited = 0.0
            while onset == nil, waited < 5 {
                await sleep(0.25); waited += 0.25
                let n = Int(CLRecordedFrames(link))
                guard n > 72_000 else { continue }
                let in1 = Array(UnsafeBufferPointer(start: CLAuxRecordData(link), count: n))
                if let (ref, samples) = previous {
                    let template = Array(samples[0..<min(samples.count, ref.onsetIndex + 24_000)])
                    if let f = SignalMath.locate(template, in: in1), f.ncc > 0.9 { onset = f.index + ref.onsetIndex }
                } else {
                    onset = in1.withUnsafeBufferPointer { Self.sweepOnset(in: $0) }
                }
            }
            guard let onset else {
                CLStopRecording(link)
                guard await exitCaptureMode() else {
                    throw CalibrationError.message("The Nano Cortex's sound didn't reach the Mac. Check the short cable from OUT 2R to INPUT and try again.")
                }
                continue
            }

            let total = 51.0
            while true {
                let n = Int(CLRecordedFrames(link))
                let seconds = Double(n - onset) / SignalMath.sampleRate
                status("Recording… \(Int(seconds)) / \(Int(total)) s", min(1, seconds / total))
                if seconds >= total || n >= CaptureLinkBox.maxRecordFrames - 48_000 { break }
                if !ble.isReady { CLStopRecording(link); throw CalibrationError.message("Bluetooth disconnected. Reconnect and try again.") }
                await sleep(0.25)
            }
            CLStopRecording(link)
            let n = Int(CLRecordedFrames(link))
            let rec = Array(UnsafeBufferPointer(start: CLAuxRecordData(link), count: n))
            CalibrationStore.saveDiagnostic(rec, name: "stimulus-recording")
            status("Finishing…", nil)
            if !(await exitCaptureMode()) { await finishAfterTraining(status: status) }

            // End: In 1 stays below −60 dBFS for 0.5 s (after at least 40 s).
            var end = rec.count
            var quiet = 0
            for i in (onset + 40 * 48_000)..<rec.count {
                if abs(rec[i]) < 1e-3 { quiet += 1; if quiet == 24_000 { end = i - quiet + 1; break } } else { quiet = 0 }
            }
            let pre = 200
            guard onset >= pre else { throw CalibrationError.message("Something went wrong. Please try again.") }
            var stim = Array(rec[(onset - pre)..<end])
            for i in 0..<(pre - 50) { stim[i] = 0 }
            let peakDB = SignalMath.db(SignalMath.peak(stim))
            let seconds = Double(stim.count) / SignalMath.sampleRate
            guard seconds > 40, end < rec.count else {
                throw CalibrationError.message("The recording was cut short. Please try again.")
            }
            guard peakDB < -0.2 else {
                throw CalibrationError.message("Too loud: switch BOOST off on the side of the Nano Cortex and try again.")
            }
            let ref = StimulusReference(frames: stim.count, onsetIndex: pre, endIndex: stim.count, peakDB: peakDB,
                                        outputLevelRaw: outputLevel, recordedAt: Date(), firmware: ble.firmwareVersion)
            try CalibrationStore.saveStimulus(ref, samples: stim)
            return (ref, stim)
        }
        throw CalibrationError.message("The Nano Cortex's sound didn't reach the Mac. Connect a short cable from OUT 2R to INPUT (guitar unplugged) and try again.")
    }

    /// Start of the Nano's capture signal without a template: it opens with a constant-amplitude exponential sweep
    /// (≈ 20 Hz → 20 kHz in 0.65 s, −20 dBFS peak). Accepts a position where six 0.1 s blocks are sine-like
    /// (crest 2…5 dB), equally loud (−30…−16 dBFS RMS, spread < 3 dB) and rise in frequency, then walks back to the
    /// first sample above the noise. Returns the index of that sample.
    static func sweepOnset(in x: UnsafeBufferPointer<Float>) -> Int? {
        let block = 4800, hop = 240
        func stats(_ a: Int) -> (rms: Double, crest: Double, zc: Int) {
            let b = UnsafeBufferPointer(rebasing: x[a..<(a + block)])
            let rms = SignalMath.rms(b), peak = SignalMath.peak(b)
            var zc = 0
            for k in 1..<block where (b[k - 1] < 0) != (b[k] < 0) { zc += 1 }
            return (SignalMath.db(rms), SignalMath.db(peak / max(rms, 1e-12)), zc)
        }
        var p = 0
        while p + 6 * block <= x.count {
            let s = (0..<6).map { stats(p + $0 * block) }
            let levels = s.map(\.rms)
            let sineLike = s.allSatisfy { $0.crest > 2 && $0.crest < 5 && $0.rms > -30 && $0.rms < -16 }
            let rising = zip(s, s.dropFirst()).allSatisfy { Double($1.zc) > Double($0.zc) * 1.3 }
            if sineLike, rising, (levels.max()! - levels.min()!) < 3 {
                // Walk back in 10 ms blocks while it still looks like the start of the sweep (low frequency at sweep
                // level), then take the first sample above the noise in the block before.
                var k = p
                while k >= 480 {
                    let b = UnsafeBufferPointer(rebasing: x[(k - 480)..<k])
                    var zc = 0
                    for m in 1..<480 where (b[m - 1] < 0) != (b[m] < 0) { zc += 1 }
                    if zc <= 2, SignalMath.peak(b) > 0.003 { k -= 480 } else { break }
                }
                let from = max(0, k - 480)
                return SignalMath.firstCrossing(UnsafeBufferPointer(rebasing: x[from..<(k + 480)]), threshold: 1e-3).map { from + $0 } ?? k
            }
            p += hop
        }
        return nil
    }

    private func finishAfterTraining(status: @escaping (String, Double?) -> Void) async {
        if await queryCaptureMode() == true {
            _ = await waitForTrainingDone(timeout: 300) { p in
                status("Waiting for the Nano Cortex to finish…", p)
            }
        }
        status("Finishing…", nil)
        await exitCaptureMode()
    }

    // MARK: 2. Output path

    /// Measures the Mac output → CAPTURE IN path. Requires the cable from the Mac output to CAPTURE IN.
    /// Runs in play mode: USB In 2 streams CAPTURE IN (pre gain) in both modes, so no BLE is needed.
    func calibrateOutput(device: AudioDeviceInfo, status: @escaping (String, Double?) -> Void) async throws -> OutputPathCalibration {
        guard audio.runState.isRunning else { throw CalibrationError.message("The Nano Cortex isn't connected over USB.") }
        if ble.isReady, await queryCaptureMode() == true {
            status("Finishing…", nil)
            await exitCaptureMode()
        }
        let player = audio.player
        status("Starting…", nil)
        try player.start(device: device, volume: Float(settings.outputVolume))
        CLSetPlayerGain(link, 1)
        defer {
            CLStopPlayback(link)
            player.stop()
        }
        // Built-in outputs take a moment to wake up: wait for the render callback to run.
        var warm = 0.0
        while CLPlayerFrame(link) < 9600, warm < 3 { await sleep(0.05); warm += 0.05 }
        guard CLPlayerFrame(link) >= 9600 else { throw CalibrationError.message("The Mac's headphone output doesn't start. Try again.") }

        CLStartRecording(link)
        await sleep(0.3)

        // a) cable type: same 1 kHz tone with each drive mode
        let tone = Self.sine(1000, dB: -20, seconds: 0.7)
        var levels: [OutputDriveMode: Double] = [:]
        for (i, mode) in OutputDriveMode.allCases.enumerated() {
            status("Checking the cable…", Double(i) / 8)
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
            throw CalibrationError.message("No sound reaches CAPTURE IN. Check that the cable is pushed fully in at both ends.")
        }
        var notes: [String] = []
        let l = levels[.left] ?? -200, r = levels[.right] ?? -200
        if abs(l - r) > 20, (levels[.balanced] ?? -200) < max(l, r) + 3 {
            let dead = l < r ? "left (tip)" : "right (ring)"
            notes.append("The plug may not be fully in: push the cable fully into the Mac and check again (you get a stronger signal).")
        }

        // b) response, gain, drift, noise with the chosen mode
        status("Measuring…", 0.5)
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
            status("Measuring…", 0.5 + 0.5 * min(1, t / seconds))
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
            throw CalibrationError.message("The measurement didn't work. Check the cable and try again.")
        }
        let lag = found.index
        let inverted = found.ncc < 0
        if inverted {
            notes.append("Your cable flips the polarity: no problem, the app corrects it.")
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
