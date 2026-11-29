import Foundation
import Observation

/// Persisted record of a finished capture (keeps the fields the Nano cannot store:
/// gain character / level, notes, source .nam).
struct CaptureRecord: Codable, Identifiable {
    var id = UUID()
    var date: Date
    var namFile: String
    var architecture: String
    var metadata: NanoCaptureMetadata
    var captureInRaw: Int?
    var savedToSlot: Int?
    /// Gap the Nano inserted before the second half of its capture signal (ms, seen on USB In 1).
    var part2OffsetMs: Double?
    /// Real-time loop latency, Mac → CAPTURE IN (ms).
    var loopLatencyMs: Double?
}

enum CaptureHistoryStore {
    static var fileURL: URL {
        CalibrationStore.directory.appendingPathComponent("history.json")
    }

    static func load() -> [CaptureRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([CaptureRecord].self, from: data)) ?? []
    }

    static func append(_ record: CaptureRecord) {
        var all = load()
        all.append(record)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(all).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("BringToNano: history not saved: \(error)")
        }
    }
}

/// Flags shared between the BLE event listener and the capture loop.
@MainActor
private final class TrainingFlags {
    var done = false
    var sanity: Int?
    var exitPressed = false
    var progressRaw = 0
}

/// Measurements of the last capture, shown in step 6.
struct CaptureStats: Equatable {
    /// Gap the Nano inserted before the second half of its capture signal (samples, + = later than the
    /// reference recording), seen on USB In 1. The real-time loop follows it by construction.
    var part2OffsetSamples: Int?
    /// Loop latency on CAPTURE IN vs the offline render (samples, one value per probe window).
    var loopLatencySamples: [Int] = []
    /// Live output of the loop (Mac → CAPTURE IN, dBFS peak over the last ~0.2 s) and its maximum.
    var loopOutputDB: Float = -120
    var loopPeakDB: Double = -120
    var loopCPU: Float = 0
    var loopXruns: UInt32 = 0

    var loopLatencyMs: Double? { loopLatencySamples.isEmpty ? nil : Double(loopLatencySamples.sorted()[loopLatencySamples.count / 2]) / 48 }
}

/// Orchestrates step 6 with a real-time loop, like a DAW running the NAM plugin between the Nano's capture
/// output and CAPTURE IN: a patch cable OUT 2R → INPUT brings the Nano's capture signal to USB In 1, the Mac
/// runs it through the model (`RealtimeCaptureLoop`) into the output wired to CAPTURE IN.
///  start the loop → capture mode → StartTraining → check that In 1 carries the capture signal (on some starts
///  it does not: EXIT and start again) → wait for the end of the signal → training → save.
@MainActor
@Observable
final class CaptureSession {

    enum Phase: Equatable {
        case idle
        case preparing(String)
        case streaming
        case training
        case saving(String)
        case done(String)
        case failed(String)
        case cancelled

        var isActive: Bool {
            switch self {
            case .preparing, .streaming, .training, .saving: return true
            default: return false
            }
        }
    }

    private(set) var phase: Phase = .idle
    /// 0...1 within the ~50 s capture signal.
    private(set) var streamProgress: Double = 0
    /// 0...1 from TrainingProgress (raw/255).
    private(set) var progress: Double = 0
    private(set) var startedAt: Date?
    private(set) var warning: String?
    private(set) var captureInRaw: Int?
    private(set) var stats = CaptureStats()
    private(set) var attempt = 0
    /// Analysis of USB In 1 (the Nano's capture signal) recorded during the last capture.
    private(set) var in1Probe: In1Probe?
    /// The last saved capture: its library id (SaveCaptureResponse) and the slot it was put in, for the A/B.
    private(set) var lastCaptureID: Data?
    private(set) var lastCaptureSlot: Int?
    @ObservationIgnored let rtLoop = RealtimeCaptureLoop()

    /// Training can no longer be stopped from the Mac once the Nano trains (EXIT is ignored).
    var canCancel: Bool {
        switch phase {
        case .preparing, .streaming: return true
        default: return false
        }
    }

    var stageLabel: String {
        switch phase {
        case .streaming: return "Recording"
        case .training: return progress < 0.9 ? "The Nano Cortex is learning the sound" : "Almost done"
        default: return ""
        }
    }

    @ObservationIgnored private var task: Task<Void, Never>?

    func start(app: AppState) {
        guard !phase.isActive else { return }
        warning = nil
        progress = 0
        streamProgress = 0
        captureInRaw = nil
        startedAt = nil
        stats = CaptureStats()
        attempt = 0
        in1Probe = nil
        task = Task { [weak self] in
            guard let self else { return }
            await self.run(app: app)
        }
    }

    func cancel(app: AppState) {
        guard canCancel else { return }
        task?.cancel()
        task = nil
        CLStopRecording(app.audio.link.handle)
        rtLoop.stop()
        phase = .cancelled
        Task { await app.calibrator.exitCaptureMode() }
    }

    func reset() {
        task?.cancel()
        task = nil
        phase = .idle
        progress = 0
        streamProgress = 0
        warning = nil
        startedAt = nil
        stats = CaptureStats()
    }

    // MARK: - Flow

    private func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }

    private func fail(_ message: String, app: AppState) async {
        CLStopRecording(app.audio.link.handle)
        rtLoop.stop()
        phase = .failed(message)
        await app.calibrator.exitCaptureMode()
    }

    private func run(app: AppState) async {
        let audio = app.audio
        let ble = app.ble

        phase = .preparing("Getting ready…")
        guard await app.ensureAudioRunning() else {
            phase = .failed("The Nano Cortex isn't connected over USB.")
            return
        }
        guard ble.isReady else { phase = .failed("Bluetooth isn't connected: go back to step 2."); return }
        guard let stimulusRef = app.stimulus?.ref, let calibration = app.outputCalibration,
              let device = app.deviceMonitor.captureOutput, device.uid == calibration.deviceUID else {
            phase = .failed("Please check the headphone cable again (step 3).")
            return
        }
        guard let playback = app.playback, playback.isValid(stimulus: stimulusRef, calibration: calibration) else {
            phase = .failed("Please choose the model again (step 4).")
            return
        }

        var gainRaw = playback.captureInRaw
        let maxAttempts = app.settings.autoRetryLevel ? 3 : 1
        var lastSanity: Int?
        for n in 1...maxAttempts {
            attempt = n
            if n > 1 {
                let stepDB = lastSanity == 1 ? -6.0 : 6.0
                let newDB = max(0, min(24, NanoCommand.captureInDB(raw: gainRaw) + stepDB))
                let newRaw = PlaybackPreparer.captureInRaw(forDB: newDB)
                if newRaw == gainRaw {
                    await fail(lastSanity == 1
                        ? "The sound reaching the Nano Cortex is too loud. Lower the output volume in Settings, then check the cable again (step 3)."
                        : "The sound reaching the Nano Cortex is too quiet. Check the headphone cable and the volume, then check the cable again (step 3).", app: app)
                    return
                }
                gainRaw = newRaw
                warning = lastSanity == 1 ? "A bit too loud: adjusting the level and trying again." : "A bit too quiet: adjusting the level and trying again."
            }
            let result = await stream(app: app, playback: playback, stimulusRef: stimulusRef, calibration: calibration,
                                      device: device, gainRaw: gainRaw)
            switch result {
            case .ok: break
            case .sanity(let s):
                lastSanity = s
                await app.calibrator.exitCaptureMode()
                if n < maxAttempts { continue }
                await fail(s == 1
                    ? "The sound reaching the Nano Cortex is too loud. Lower the output volume in Settings and try again."
                    : "The Nano Cortex isn't getting enough sound. Check the headphone cable into CAPTURE IN and try again.", app: app)
                return
            case .failed(let msg):
                await fail(msg, app: app)
                return
            case .cancelled:
                return
            }
            break
        }

        // Training on the Nano (EXIT is ignored from here on).
        phase = .training
        audio.player.stop()
        let flags = TrainingFlags()
        let events = ble.events()
        let listener = Task { @MainActor [weak self] in
            for await event in events {
                switch event {
                case .trainingProgress(let raw): self?.progress = min(1, Double(raw) / 255)
                case .trainingDone: flags.done = true
                case .button(0): flags.exitPressed = true
                default: break
                }
            }
        }
        defer { listener.cancel() }
        let trainingStart = Date()
        while !flags.done {
            await sleep(0.25)
            if Task.isCancelled { return }
            if !ble.isReady {
                phase = .failed("Bluetooth disconnected. The Nano Cortex will finish by itself: save the capture on the pedal with SAVE.")
                return
            }
            if flags.exitPressed {
                phase = .cancelled
                return
            }
            if Date().timeIntervalSince(trainingStart) > 8 * 60 {
                await fail("The Nano Cortex is taking too long. Check the pedal and try again.", app: app)
                return
            }
        }

        // Save
        progress = 1
        let meta = app.metadata
        phase = .saving("Saving on the Nano Cortex…")
        ble.send(NanoCommand.saveCapture(name: meta.trimmedName, firmwareType: meta.category.firmwareType,
                                         gain: Int(meta.gainLevel.rounded()), tags: [meta.gainCharacter.title],
                                         description: meta.notes),
                 label: "Save capture")
        let saveReply = await ble.waitFor(timeout: 12) { if case .saveResponse = $0 { return true } else { return false } }
        guard case .saveResponse(let ok, let captureID, let reason)? = saveReply else {
            phase = .failed("The Nano Cortex didn't confirm the save. You can save it on the pedal by holding SAVE.")
            return
        }
        guard ok else {
            phase = .failed("The Nano Cortex couldn't save it" + (reason.map { " (\($0))" } ?? "") + ". Maybe the name is taken or the library is full. You can still save it on the pedal.")
            return
        }

        var savedSlot: Int?
        var summary = "\"\(meta.trimmedName)\" is saved on your Nano Cortex"
        if case .slot(let slot) = meta.target {
            if let captureID {
                phase = .saving("Putting it in slot \(CaptureTarget.bankSlotLabel(slot))…")
                ble.send(NanoCommand.setCaptureSlot(slot, captureID: captureID), label: "Capture → slot \(slot)")
                let slotReply = await ble.waitFor(timeout: 8) { if case .slotResponse = $0 { return true } else { return false } }
                if case .slotResponse(true)? = slotReply {
                    savedSlot = slot
                    summary += ", in slot \(CaptureTarget.bankSlotLabel(slot))"
                } else {
                    summary += " (the slot was not changed)"
                }
            } else {
                summary += " (the slot was not changed)"
            }
        }

        lastCaptureID = captureID
        lastCaptureSlot = savedSlot
        await app.calibrator.exitCaptureMode()
        CaptureHistoryStore.append(CaptureRecord(
            date: Date(),
            namFile: app.namInfo?.fileURL.lastPathComponent ?? "?",
            architecture: app.namInfo.map { "\($0.displayArchitecture) · \($0.generation.label)" } ?? "?",
            metadata: meta,
            captureInRaw: captureInRaw,
            savedToSlot: savedSlot,
            part2OffsetMs: stats.part2OffsetSamples.map { Double($0) / 48 },
            loopLatencyMs: stats.loopLatencyMs))
        phase = .done(summary + ".")
    }

    private enum StreamResult { case ok, sanity(Int), failed(String), cancelled }

    /// One attempt (at a given CAPTURE IN gain): loop In 1 → NAM → Mac output, then StartTraining. On some starts the
    /// capture signal does not reach In 1 (seen alternating with the cable in): if it is missing, EXIT and start again.
    private func stream(app: AppState, playback: PreparedPlayback, stimulusRef: StimulusReference,
                                calibration: OutputPathCalibration, device: AudioDeviceInfo, gainRaw: Int) async -> StreamResult {
        let ble = app.ble
        let link = app.audio.link.handle
        stats = CaptureStats()
        streamProgress = 0
        guard let stim = app.stimulus?.samples, let nano = app.deviceMonitor.nano else {
            return .failed("Record the Nano Cortex's capture sound first (Settings → Advanced).")
        }

        phase = .preparing("Getting ready…")
        do {
            try await rtLoop.prepareModel(url: playback.modelURL, inputTrimDB: playback.inputTrimDB)
        } catch {
            return .failed("The model couldn't be loaded: \(error.localizedDescription)")
        }
        app.audio.player.stop()
        phase = .preparing("Getting ready…")
        do {
            try rtLoop.start(nanoUID: nano.uid, output: device, volume: calibration.volumeScalar,
                             fir: PlaybackPreparer.pathEQFIR(calibration: calibration), scale: playback.outputScale,
                             driveMode: Int(calibration.driveMode.clMode.rawValue), bufferFrames: 64)
        } catch {
            return .failed("The Mac's headphone output didn't start: \(error.localizedDescription)")
        }
        defer { rtLoop.stop() }

        // Start of the capture signal (pre-roll + the opening sweep): unique thanks to the onset edge.
        let template = Array(stim[0..<min(stim.count, stimulusRef.onsetIndex + 24_000)])
        let stimLength = stim.count - stimulusRef.onsetIndex
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            phase = .preparing(attempt == 1 ? "Starting the Nano Cortex…" : "Starting the Nano Cortex again…")
            guard await app.calibrator.enterFreshCaptureMode(outputLevelRaw: 0, captureInRaw: gainRaw) else {
                return .failed("The Nano Cortex didn't respond. Try again.")
            }
            captureInRaw = gainRaw
            if Task.isCancelled { return .cancelled }
            CLStartRecording(link)
            await sleep(0.3)

            phase = .streaming
            startedAt = Date()
            let sanityWatch = SanityWatch(ble: ble)
            let progressWatch = Task { @MainActor [weak self] in
                for await e in ble.events() {
                    if case .trainingProgress(let raw) = e { self?.progress = min(1, Double(raw) / 255) }
                }
            }
            func cleanup() { sanityWatch.stop(); progressWatch.cancel() }
            ble.send(NanoCommand.startTraining, label: "Start training (real-time loop)")

            // 1) Is the Nano's capture signal on In 1 this time?
            var onset: Int?
            var waited = 0.0
            while onset == nil, waited < 5 {
                await sleep(0.25); waited += 0.25
                if Task.isCancelled { cleanup(); CLStopRecording(link); return .cancelled }
                let n = Int(CLRecordedFrames(link))
                guard n > template.count + 4800 else { continue }
                let in1 = Array(UnsafeBufferPointer(start: CLAuxRecordData(link), count: n))
                if let f = SignalMath.locate(template, in: in1), f.ncc > 0.9 { onset = f.index + stimulusRef.onsetIndex }
            }
            guard let in1Onset = onset else {
                cleanup()
                CLStopRecording(link)
                guard await app.calibrator.exitCaptureMode() else {
                    return .failed("The Nano Cortex's sound didn't reach the Mac. Check the short cable from OUT 2R to INPUT and try again.")
                }
                continue
            }

            // 2) The loop runs by itself: wait for the end of the capture signal.
            while true {
                if Task.isCancelled { cleanup(); CLStopRecording(link); return .cancelled }
                if let st = sanityWatch.status, st != 2 { cleanup(); CLStopRecording(link); return .sanity(st) }
                if !ble.isReady { cleanup(); CLStopRecording(link); return .failed("Bluetooth disconnected. Reconnect and try again.") }
                let m = rtLoop.readMeters()
                stats.loopOutputDB = Float(max(-120, m.outDB))
                stats.loopPeakDB = max(stats.loopPeakDB, m.outDB)
                stats.loopCPU = max(stats.loopCPU, m.cpu)
                stats.loopXruns = m.xruns
                let pos = Int(CLRecordedFrames(link)) - in1Onset
                streamProgress = min(1, Double(pos) / Double(stimLength))
                if pos >= stimLength + 24_000 { break }
                if Date().timeIntervalSince(startedAt ?? Date()) > 90 { break }
                await sleep(0.2)
            }
            CLStopRecording(link)
            stats.loopOutputDB = -120
            streamProgress = 1

            // 3) Diagnostics: In 1 timeline, loop latency on CAPTURE IN.
            let n = Int(CLRecordedFrames(link))
            let in2 = Array(UnsafeBufferPointer(start: CLRecordData(link), count: n))
            let in1 = Array(UnsafeBufferPointer(start: CLAuxRecordData(link), count: n))
            CalibrationStore.saveDiagnostic(in2, name: "last-capture-in2")
            CalibrationStore.saveDiagnostic(in1, name: "last-capture-in1")
            let ref = stimulusRef
            let probe = await Task.detached(priority: .userInitiated) {
                In1Probe.analyze(in1: in1, stimulus: stim, ref: ref, onset: in1Onset)
            }.value
            in1Probe = probe
            if let p1 = probe.part1Offset, let p2 = probe.part2Offset { stats.part2OffsetSamples = p2 - p1 }
            let gap = (probe.part2Offset ?? 0) - (probe.part1Offset ?? 0)
            var latencies: [Int] = []
            for t in [3.0, 10, 20, 27, 35, 45] {
                let j = stimulusRef.onsetIndex + Int(t * 48_000)                    // stimulus index on In 1
                let r = in1Onset + (j - stimulusRef.onsetIndex) + (t > 29 ? gap : 0) // where In 1 showed it
                let center = j // the offline render is sample-aligned with the stored capture signal
                let w = 8192, maxLag = 4800
                guard r >= 0, r + w <= in2.count, center - maxLag >= 0, center + w + maxLag <= playback.samples.count else { continue }
                let found = playback.samples.withUnsafeBufferPointer { a in
                    in2.withUnsafeBufferPointer { b in
                        SignalMath.bestLag(a: a, center: center, b: UnsafeBufferPointer(rebasing: b[r..<(r + w)]), maxLag: maxLag)
                    }
                }
                if let found, abs(found.ncc) > 0.5 { latencies.append(-found.lag) }
            }
            stats.loopLatencySamples = latencies
            let info: [String: Any] = ["attempt": attempt, "in1Onset": in1Onset, "loopLatency": latencies,
                                       "firLatency": rtLoop.firLatency, "bufferFrames": rtLoop.grantedBufferFrames,
                                       "part2Offset": stats.part2OffsetSamples ?? 0, "captureInRaw": gainRaw,
                                       "outputScale": playback.outputScale,
                                       "loopPeakDB": stats.loopPeakDB, "loopCPU": stats.loopCPU, "loopXruns": stats.loopXruns]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: CalibrationStore.diagnostics.appendingPathComponent("last-capture.json"))
            }
            if let data = try? JSONEncoder().encode(probe) {
                try? data.write(to: CalibrationStore.diagnostics.appendingPathComponent("last-capture-in1.json"))
            }

            // The Nano reports the signal check right after the stimulus.
            var t = 0.0
            while sanityWatch.status == nil, t < 6 { await sleep(0.1); t += 0.1 }
            let status = sanityWatch.status
            cleanup()
            if let status, status != 2 { return .sanity(status) }
            return .ok
        }
        return .failed("The Nano Cortex's sound didn't reach the Mac. Connect a short cable from OUT 2R to INPUT (guitar unplugged) and try again.")
    }
}
