import Foundation

/// Developer automation, active only when the app is launched with `-automation`
/// (e.g. `open NAM2Nano.app --args -automation`). Reads one command per line from
/// ~/nam2nano-automation.txt and logs to ~/nam2nano-automation.log, so the whole flow can
/// be exercised on real hardware from a terminal/SSH session.
///
/// Commands: status · ble · stimulus · output · nam <path> · name <text> · capture · goto <step 0-5> · quit
/// · in1probe <dB|keep> [ch] · listen (open Listen & A/B) · listenstat [seconds] · plugin (show the plugin window) · source nam|nano|dry
@MainActor
final class Automation {
    static var isEnabled: Bool { CommandLine.arguments.contains("-automation") }

    private let app: AppState
    private let cmdURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("nam2nano-automation.txt")
    private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("nam2nano-automation.log")
    private var busy = false
    private var lastPhase = ""

    init(app: AppState) { self.app = app }

    func start() {
        try? "".write(to: logURL, atomically: true, encoding: .utf8)
        log("automation ready — commands in \(cmdURL.path)")
        Task { @MainActor in
            while true {
                try? await Task.sleep(for: .milliseconds(300))
                observe()
                guard !busy, let text = try? String(contentsOf: cmdURL, encoding: .utf8) else { continue }
                try? FileManager.default.removeItem(at: cmdURL)
                busy = true
                for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    let l = line.trimmingCharacters(in: .whitespaces)
                    log("> \(l)")
                    await run(l)
                    log("done: \(l)")
                }
                busy = false
            }
        }
    }

    private func log(_ s: String) {
        let line = "[\(Date().formatted(.dateTime.hour().minute().second()))] \(s)\n"
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        }
    }

    /// Logs phase changes of the long-running tasks.
    private func observe() {
        func strip(_ t: AppState.TaskState) -> String { if case .running(let m, _) = t { return "running(\(m))" }; return "\(t)" }
        let s = "\(strip(app.stimulusTask)) | \(strip(app.outputTask)) | \(app.modelLoad) | \(app.capture.phase) p=\(Int(app.capture.progress * 10)) s=\(Int(app.capture.streamProgress * 10)) loop=\(Int(app.capture.stats.loopOutputDB)) dB"
        if s != lastPhase {
            lastPhase = s
            log("state: " + s)
        }
    }

    private func logListen() {
        let l = app.listen, m = l.meters
        log("listen: running \(l.running) error \(l.error ?? "-") plugin \(l.pluginStatus) model \(l.modelURL?.lastPathComponent ?? "-") "
            + "inPlugin \(l.pluginModelLoaded) warn \(l.pluginWarning ?? "-") engine \(l.engineStatus ?? "ok") processor \(l.processor.label) source \(l.source.label)")
        log("  inputs dBFS: " + m.inputs.enumerated().map { String(format: "In%d %.1f", $0.offset + 1, $0.element) }.joined(separator: "  "))
        log(String(format: "  NAM %.1f  Nano %.1f  out %.1f  cpu %.0f%%  xruns %d  buffer %d  diff %@",
                   m.nam, m.nano, m.output, m.cpu * 100, m.xruns, l.grantedBufferFrames,
                   m.loudnessDiffDB.map { String(format: "%+.1f dB", $0) } ?? "-"))
    }

    private func wait(until done: () -> Bool, timeout: TimeInterval) async {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end {
            try? await Task.sleep(for: .milliseconds(250))
            observe()
        }
    }

    private func run(_ line: String) async {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "status":
            log("usb \(app.usbReady) ble \(app.bleReady) stimulus \(app.stimulus != nil) output \(app.outputCalibrationValid) step \(app.step) device \(app.deviceMonitor.captureOutput?.name ?? "-")")
            if let c = app.outputCalibration {
                log(String(format: "output cal: %@ %@ gain %.1f dB drift %.1f ppm noise %.1f dB levels %@ notes %@", c.deviceName, c.driveMode.shortTitle, c.gainDB, c.driftPPM, c.noiseFloorDB, "\(c.modeLevelsDB)", c.notes.joined(separator: " / ")))
                log("response dB: " + c.responseDB.map { String(format: "%.1f", $0) }.joined(separator: " "))
            }
            if let s = app.stimulus {
                log(String(format: "stimulus: %d frames, edge→onset %d, peak %.1f dB", s.ref.frames, s.ref.edgeToOnset, s.ref.peakDB))
            }
            if let p = app.playback {
                log(String(format: "playback: peak %.1f dB, expected In2 %.1f dB, gain raw %d (%.1f dB), scale %.2f", p.peakDB, p.expectedCaptureInPeakDB, p.captureInRaw, p.captureInDB, p.outputScale))
            }
        case "ble":
            app.ble.start()
            await wait(until: { app.bleReady }, timeout: 120)
            log("ble ready: \(app.bleReady)")
        case "goto":
            if let n = Int(arg), let s = AppState.Step(rawValue: n) { app.go(to: s) }
            log("step: \(app.step)")
        case "stimulus":
            app.recordStimulus()
            await wait(until: { !app.stimulusTask.isRunning }, timeout: 400)
            log("stimulus: \(app.stimulusTask) present=\(app.stimulus != nil)")
        case "output":
            app.calibrateOutput()
            await wait(until: { !app.outputTask.isRunning }, timeout: 120)
            log("output: \(app.outputTask) valid=\(app.outputCalibrationValid)")
        case "nam":
            app.selectNAM(url: URL(fileURLWithPath: arg))
            await wait(until: {
                switch app.modelLoad { case .ready, .failed: return true; default: return false }
            }, timeout: 300)
            log("model: \(app.modelLoad)")
        case "name":
            app.metadata.name = arg
            log("name valid: \(app.metadata.isNameValid)")
        case "capture":
            app.step = .capture
            app.capture.start(app: app)
            try? await Task.sleep(for: .milliseconds(300))
            await wait(until: { !app.capture.phase.isActive }, timeout: 900)
            if let p = app.capture.in1Probe {
                log(p.summary)
                p.table.forEach { log($0) }
            }
            if !app.capture.stats.loopLatencySamples.isEmpty {
                log("loop latency (samples): " + app.capture.stats.loopLatencySamples.map(String.init).joined(separator: " "))
            }
            log("capture: \(app.capture.phase) warning=\(app.capture.warning ?? "-") part2=\(app.capture.stats.part2OffsetSamples.map(String.init) ?? "-") loopPeak=\(String(format: "%.1f", app.capture.stats.loopPeakDB)) xruns=\(app.capture.stats.loopXruns)")
        case "in1probe":
            // in1probe <dB|keep> [auxChannel 1-based, default 1]: capture mode with that OUTPUT LEVEL, start the Nano's
            // capture signal, record In 2 + the aux channel for 12 s, then try to leave (EXIT works only before training).
            let a = arg.split(separator: " ").map(String.init)
            let raw: Int? = a.first.flatMap(Double.init).map { NanoCommand.outputLevelRaw(forDB: $0) }
            let aux = (a.count > 1 ? Int(a[1]) : nil) ?? 1
            let link = app.audio.link.handle
            guard app.bleReady else { log("ble not ready"); return }
            guard await app.calibrator.enterFreshCaptureMode(outputLevelRaw: raw, captureInRaw: 0) else { log("capture mode failed"); return }
            _ = await app.calibrator.queryCaptureMode()
            log("capture mode; OUTPUT LEVEL sent \(raw.map(String.init) ?? "-") reported \(app.ble.outputLevelRaw.map { String(format: "%d (%.1f dB)", $0, NanoCommand.outputLevelDB(raw: $0)) } ?? "-")")
            CLSetAuxChannel(link, Int32(aux - 1))
            defer { CLSetAuxChannel(link, 0) }
            CLStartRecording(link)
            try? await Task.sleep(for: .milliseconds(400))
            CLArmEdge(link)
            guard await app.calibrator.markerIsLive() else { CLDisarmEdge(link); CLStopRecording(link); log("marker silent"); await app.calibrator.exitCaptureMode(); return }
            app.ble.send(NanoCommand.startTraining, label: "Start training (in1probe)")
            var waited = 0.0
            while CLEdgeFrame(link) < 0, waited < 4 { try? await Task.sleep(for: .milliseconds(50)); waited += 0.05 }
            let edge = CLEdgeFrame(link), recStart = CLRecordStartFrame(link)
            try? await Task.sleep(for: .seconds(12))
            CLStopRecording(link)
            let n = Int(CLRecordedFrames(link))
            let in2 = Array(UnsafeBufferPointer(start: CLRecordData(link), count: n))
            let ax = Array(UnsafeBufferPointer(start: CLAuxRecordData(link), count: n))
            CalibrationStore.saveDiagnostic(in2, name: "in1probe_in2")
            CalibrationStore.saveDiagnostic(ax, name: "in1probe_in\(aux)")
            let e = edge >= 0 ? Int(edge - recStart) : 0
            log("edge \(edge >= 0 ? "found" : "MISSING") at rec \(e)")
            var i = max(0, e - 24_000)
            while i < n {
                let r = i..<min(n, i + 24_000)
                log(String(format: "  %+5.1fs In%d pk %6.1f rms %6.1f | In2 pk %6.1f", Double(i - e) / 48_000, aux,
                           SignalMath.db(SignalMath.peak(ax, r)), SignalMath.db(SignalMath.rms(ax, r)), SignalMath.db(SignalMath.peak(in2, r))))
                i += 24_000
            }
            let left = await app.calibrator.exitCaptureMode()
            if !left {
                log("EXIT refused (training): waiting for it to finish")
                _ = await app.calibrator.waitForTrainingDone(timeout: 400) { _ in }
                await app.calibrator.exitCaptureMode()
            }
            log("in1probe: left capture mode")
        case "drivetest":
            guard let device = app.deviceMonitor.captureOutput else { log("no output device"); return }
            let link = app.audio.link.handle
            if app.bleReady { _ = await app.calibrator.enterFreshCaptureMode(outputLevelRaw: 0, captureInRaw: 0) }
            do { try app.audio.player.start(device: device, volume: Float(app.settings.outputVolume)) } catch { log("player: \(error)"); return }
            try? await Task.sleep(for: .milliseconds(1500))
            log("player diag (buffers, ch/buffer, callbacks): \(app.audio.player.diagnostics) playerFrame \(CLPlayerFrame(link))")
            CLStartRecording(link)
            let tone = CaptureCalibrator.sine(1000, dB: -20, seconds: 0.8)
            for mode in OutputDriveMode.allCases {
                CLSetDriveMode(link, mode.clMode)
                _ = tone.withUnsafeBufferPointer { CLSetPlayback(link, $0.baseAddress, Int32($0.count)) }
                CLStartPlaybackAt(link, CLPlayerFrame(link) + 2400)
                try? await Task.sleep(for: .milliseconds(350))
                let r0 = Int(CLRecordedFrames(link))
                try? await Task.sleep(for: .milliseconds(250))
                let r1 = Int(CLRecordedFrames(link))
                let lvl = SignalMath.db(SignalMath.rms(UnsafeBufferPointer(start: CLRecordData(link) + r0, count: max(0, r1 - r0))))
                log(String(format: "mode %@: In2 %.1f dB, state %d", mode.shortTitle, lvl, Int(CLPlaybackState(link).rawValue)))
                while CLPlaybackState(link) != CLPlayFinished { try? await Task.sleep(for: .milliseconds(50)) }
                try? await Task.sleep(for: .milliseconds(200))
            }
            CLStopRecording(link)
            app.audio.player.stop()
            if app.bleReady { await app.calibrator.exitCaptureMode() }
        case "listen":
            NotificationCenter.default.post(name: .openListenWindow, object: nil)
            await wait(until: { app.listen.running || app.listen.error != nil }, timeout: 10)
            try? await Task.sleep(for: .seconds(3))
            logListen()
        case "listenstat":
            let n = max(1, Int(arg) ?? 1)
            for _ in 0..<n { logListen(); try? await Task.sleep(for: .seconds(1)) }
        case "plugin":
            await app.listen.showPluginWindow()
        case "source":
            app.listen.source = ["nano": .nano, "dry": .dry][arg] ?? .nam
            log("source: \(app.listen.source.label)")
        case "reamp":
            // reamp <startSec> <durSec> <gainDB,gainDB,…>: segment of the stored capture signal → USB Out 3 → INPUT,
            // records USB In 1…4 into diagnostics/reamp_<gain>_in<N>.wav (Nano must be in play mode).
            let a = arg.split(separator: " ").map(String.init)
            guard a.count >= 3, let start = Double(a[0]), let dur = Double(a[1]), let stim = app.stimulus else {
                log("usage: reamp <startSec> <durSec> <gainDB,…> (needs the stored capture signal)"); return
            }
            if !app.listen.running { app.listen.start(devices: app.deviceMonitor) }
            let saveMaster = app.listen.masterDB
            app.listen.source = .nano
            let i0 = stim.ref.onsetIndex + Int(start * 48_000)
            let seg = Array(stim.samples[max(0, i0)..<min(stim.samples.count, i0 + Int(dur * 48_000))])
            CalibrationStore.saveDiagnostic(seg, name: "reamp_input")
            for g in a[2].split(separator: ",").compactMap({ Double($0) }) {
                let k = Float(pow(10, g / 20))
                guard let rec = await app.listen.reamp(seg.map { $0 * k }) else { log("reamp: monitor not running"); return }
                for (c, x) in rec.enumerated() {
                    CalibrationStore.saveDiagnostic(x, name: String(format: "reamp_%+.0f_in%d", g, c + 1))
                }
                let lv = rec.map { String(format: "%.1f", SignalMath.db(SignalMath.peak($0))) }.joined(separator: " ")
                log(String(format: "reamp %+.0f dB: peak In1..4 %@", g, lv))
                try? await Task.sleep(for: .milliseconds(500))
            }
            app.listen.masterDB = saveMaster
        case "quit":
            exit(0)
        default:
            log("unknown command")
        }
    }
}
