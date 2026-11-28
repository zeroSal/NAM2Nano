import SwiftUI

struct Step6CaptureView: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        switch app.capture.phase {
        case .done(let summary):
            completion(summary)
        default:
            VStack(alignment: .leading, spacing: 14) {
                StepHeader(title: "Capture", instructions: headerText)
                summaryCard
                phaseView
                meters
                Spacer(minLength: 0)
                actions
            }
        }
    }

    private var headerText: String {
        switch app.capture.phase {
        case .streaming: return "Do not touch cables or volume: the Mac is running the Nano's capture signal through the NAM model into CAPTURE IN, live."
        case .training: return "The Nano is training the capture (about 2½ minutes). It cannot be interrupted from the Mac."
        default: return "Cables: OUT 2R → INPUT (guitar unplugged) and Mac headphone jack → CAPTURE IN. Press Start Capture: the Mac runs the Nano's capture signal through the NAM model into CAPTURE IN, like a DAW. Unplug OUT 2R → INPUT afterwards (it feeds back in play mode)."
        }
    }

    // MARK: Summary

    private var summaryCard: some View {
        Card {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    InfoRow(label: "File .nam", value: app.namInfo?.fileURL.lastPathComponent ?? "—")
                    InfoRow(label: "Architecture", value: app.namInfo.map { "\($0.displayArchitecture) · \($0.generation.label)" } ?? "—")
                    InfoRow(label: "Capture name", value: app.metadata.trimmedName)
                    InfoRow(label: "Type / destination", value: "\(app.metadata.category.title) · \(app.metadata.target.title)")
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if let c = app.outputCalibration {
                        Text("\(c.deviceName) (\(c.driveMode.shortTitle)) → CAPTURE IN")
                    }
                    Text("Real-time loop: OUT 2R → INPUT → USB In 1 → NAM → CAPTURE IN")
                    if let raw = app.capture.captureInRaw ?? app.playback?.captureInRaw {
                        Text(String(format: "CAPTURE IN gain %+.1f dB", NanoCommand.captureInDB(raw: raw)))
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Phase

    @ViewBuilder
    private var phaseView: some View {
        switch app.capture.phase {
        case .idle:
            EmptyView()
        case .preparing(let msg), .saving(let msg):
            StatusBadge(kind: .pending, text: msg)
        case .streaming:
            progressBlock(title: app.capture.stageLabel + (app.capture.attempt > 1 ? " (attempt \(app.capture.attempt))" : ""),
                          value: app.capture.streamProgress, tint: Brand.orange)
        case .training:
            progressBlock(title: app.capture.stageLabel, value: app.capture.progress, tint: Brand.violet)
        case .failed(let msg):
            StatusBadge(kind: .error, text: msg)
        case .cancelled:
            StatusBadge(kind: .warning, text: "Capture cancelled.")
        case .done:
            EmptyView()
        }
        if let warning = app.capture.warning {
            StatusBadge(kind: .warning, text: warning)
        }
    }

    private func progressBlock(title: String, value: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(elapsedText(now: ctx.date)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            ProgressView(value: value).tint(tint)
            HStack(spacing: 0) {
                ForEach(["Capture signal (≈50 s)", "Neural network training", "Save"], id: \.self) { stage in
                    Text(stage)
                        .font(.caption2)
                        .foregroundStyle(isCurrent(stage) ? .primary : .tertiary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func isCurrent(_ stage: String) -> Bool {
        switch app.capture.phase {
        case .streaming: return stage.hasPrefix("Capture")
        case .training: return stage.hasPrefix("Neural")
        case .saving: return stage == "Save"
        default: return false
        }
    }

    private func elapsedText(now: Date) -> String {
        guard let start = app.capture.startedAt else { return "" }
        let s = Int(now.timeIntervalSince(start))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Meters

    private var meters: some View {
        let m = app.audio.meters
        let stats = app.capture.stats
        return Card {
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 8) {
                    LevelMeterView(title: "Mac → CAPTURE IN", value: stats.loopOutputDB)
                    LevelMeterView(title: "CAPTURE IN (USB In \(app.settings.captureInChannel), pre gain)", value: m.captureInDB)
                }
                VStack(spacing: 8) {
                    LevelMeterView(title: "Nano · CAPTURE IN", nanoRaw: app.ble.captureInMeter)
                    LevelMeterView(title: "Nano · OUTPUT", nanoRaw: app.ble.outputMeter)
                }
            }
            HStack(spacing: 16) {
                stat("Loop CPU", String(format: "%.0f%%", stats.loopCPU * 100), ok: stats.loopCPU < 0.8)
                stat("Loop dropouts", "\(stats.loopXruns)", ok: stats.loopXruns == 0)
                stat("USB dropouts", "\(m.totalDropouts)", ok: m.totalDropouts == 0)
                Spacer()
            }
        }
    }

    private func stat(_ label: String, _ value: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Circle().fill(ok ? Color.green : Color.orange).frame(width: 6, height: 6)
            Text(label).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
        .font(.caption)
    }

    // MARK: Actions

    private var actions: some View {
        HStack {
            if app.capture.canCancel {
                Button(role: .destructive) {
                    app.capture.cancel(app: app)
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .controlSize(.large)
            } else if case .training = app.capture.phase {
                Text("The training cannot be stopped from the Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                app.capture.start(app: app)
            } label: {
                Label(startTitle, systemImage: "record.circle.fill")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(Brand.pink)
            .controlSize(.large)
            .disabled(app.capture.phase.isActive || !app.hardwareReady || !app.playbackReady || !app.metadata.isNameValid)
        }
    }

    private var startTitle: String {
        switch app.capture.phase {
        case .failed, .cancelled: return "Retry capture"
        default: return "Start Capture"
        }
    }

    // MARK: Completion

    private func completion(_ summary: String) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 64))
                .foregroundStyle(Brand.gradient)
            Text("Capture complete").font(.largeTitle.weight(.semibold))
            Text("Unplug the OUT 2R → INPUT cable before playing: it feeds back in play mode.")
                .font(.callout).foregroundStyle(.orange)
            Text(summary)
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 560)
            if let latency = app.capture.stats.loopLatencyMs {
                Text(String(format: "Real-time loop latency %.1f ms", latency)
                     + (app.capture.stats.part2OffsetSamples.map { String(format: " · the Nano's mid-signal gap %+.1f ms (followed live)", Double($0) / 48) } ?? "") + ".")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let warning = app.capture.warning {
                StatusBadge(kind: .warning, text: warning).frame(maxWidth: 560)
            }
            HStack(spacing: 14) {
                Button {
                    app.captureAnother()
                } label: {
                    Label("Capture another .nam file", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    openWindow(id: "listen")
                } label: {
                    Label("A/B with the original .nam…", systemImage: "headphones")
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.large)
            Text("USB, Bluetooth and calibration are kept: you restart from step 4.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
