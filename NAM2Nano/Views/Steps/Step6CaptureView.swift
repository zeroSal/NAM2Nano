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
                if showCables {
                    NanoDiagramView(mode: .cabling(.captureLoop, cableState))
                        .frame(maxHeight: 190)
                        .frame(maxWidth: .infinity)
                }
                phaseView
                meters
                Spacer(minLength: 0)
                actions
            }
        }
    }

    /// The cabling diagram is shown until the Nano starts training (the cables matter only up to then).
    private var showCables: Bool {
        switch app.capture.phase {
        case .idle, .preparing, .streaming, .failed, .cancelled: return true
        default: return false
        }
    }

    private var cableState: NanoDiagramView.CableState {
        switch app.capture.phase {
        case .preparing, .streaming: return .testing
        case .failed: return .failed
        default: return .idle
        }
    }

    private var headerText: String {
        switch app.capture.phase {
        case .streaming: return "Don't touch the cables: the Nano Cortex is listening to the model."
        case .training: return "The Nano Cortex is learning the sound. About 3 minutes to go."
        default: return "Unplug the guitar and connect a short cable from OUT 2R to INPUT, as shown. Then press Start: it takes about 5 minutes."
        }
    }

    // MARK: Summary

    private var summaryCard: some View {
        Card {
            InfoRow(label: "Model", value: app.namInfo?.name ?? "—")
            InfoRow(label: "Name on the Nano Cortex", value: app.metadata.trimmedName)
            InfoRow(label: "Saved to", value: app.metadata.target.title)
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
            progressBlock(title: app.capture.stageLabel, value: app.capture.streamProgress, tint: Brand.accent)
        case .training:
            progressBlock(title: app.capture.stageLabel, value: app.capture.progress, tint: Brand.accent)
        case .failed(let msg):
            StatusBadge(kind: .error, text: msg)
        case .cancelled:
            StatusBadge(kind: .warning, text: "Capture stopped.")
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
                ForEach(["Recording", "Learning", "Saving"], id: \.self) { stage in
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
        case .streaming: return stage == "Recording"
        case .training: return stage == "Learning"
        case .saving: return stage == "Saving"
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
        return Details(title: "Levels") {
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 8) {
                    LevelMeterView(title: "Mac → CAPTURE IN", value: stats.loopOutputDB)
                    LevelMeterView(title: "CAPTURE IN (USB In \(app.settings.captureInChannel), pre gain)", value: m.captureInDB)
                }
                VStack(spacing: 8) {
                    LevelMeterView(title: "Nano Cortex · CAPTURE IN", nanoRaw: app.ble.captureInMeter)
                    LevelMeterView(title: "Nano Cortex · OUTPUT", nanoRaw: app.ble.outputMeter)
                }
            }
            HStack(spacing: 16) {
                stat("Loop CPU", String(format: "%.0f%%", stats.loopCPU * 100), ok: stats.loopCPU < 0.8)
                stat("Loop dropouts", "\(stats.loopXruns)", ok: stats.loopXruns == 0)
                stat("USB dropouts", "\(m.totalDropouts)", ok: m.totalDropouts == 0)
                if let raw = app.capture.captureInRaw ?? app.playback?.captureInRaw {
                    stat("CAPTURE IN gain", String(format: "%+.1f dB", NanoCommand.captureInDB(raw: raw)), ok: true)
                }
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
                Text("This part can't be stopped.")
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
            .tint(Brand.accent)
            .controlSize(.large)
            .disabled(app.capture.phase.isActive || !app.hardwareReady || !app.playbackReady || !app.metadata.isNameValid)
        }
    }

    private var startTitle: String {
        switch app.capture.phase {
        case .failed, .cancelled: return "Try again"
        default: return "Start"
        }
    }

    // MARK: Completion

    private func completion(_ summary: String) -> some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 56))
                .foregroundStyle(Brand.accent)
            Text("Done!").font(.largeTitle.weight(.semibold))
            Text(summary)
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 560)
            if let warning = app.capture.warning {
                StatusBadge(kind: .warning, text: warning).frame(maxWidth: 560)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("To hear it:").font(.headline)
                instruction(1, "Unplug the short cable from OUT 2R to INPUT.", symbol: "cable.connector.slash")
                instruction(2, "Plug your guitar into INPUT.", symbol: "guitars")
                instruction(3, "Unplug the cable from the Mac's headphone jack and plug your headphones in.", symbol: "headphones")
            }
            .padding(18)
            .frame(maxWidth: 560, alignment: .leading)
            .background(Brand.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Button {
                openWindow(id: "listen")
            } label: {
                Label("Compare with the model", systemImage: "headphones")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(Brand.accent)
            .controlSize(.large)
            HStack(spacing: 14) {
                Button {
                    app.captureAnother()
                } label: {
                    Label("Capture another model", systemImage: "arrow.triangle.2.circlepath")
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.regular)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func instruction(_ n: Int, _ text: String, symbol: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)")
                .font(.callout.weight(.bold))
                .frame(width: 24, height: 24)
                .background(Brand.accent.opacity(0.2), in: Circle())
            Text(text).font(.body)
            Spacer(minLength: 0)
            Image(systemName: symbol).foregroundStyle(.secondary)
        }
    }
}
