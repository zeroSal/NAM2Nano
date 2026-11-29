import SwiftUI

/// Step 3: checks the cable from the Mac's headphone output to CAPTURE IN (level, response, wiring).
struct Step3CalibrationView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    StepHeader(title: "Set up the cable",
                               instructions: "Connect your Mac's headphone output to CAPTURE IN on the side of the Nano Cortex, then check the cable. You only do this once.")
                    if app.stimulus == nil || app.stimulusTask.isRunning { missingStimulusCard }
                    outputCard
                }
                .padding(.trailing, 6)
            }
            .frame(width: 410)

            VStack(spacing: 10) {
                NanoDiagramView(mode: .cabling(.macOutput, diagramState))
                Text("Mac headphone output → CAPTURE IN")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                if app.outputTask.isRunning {
                    LevelMeterView(title: "Signal", value: app.audio.meters.captureInDB)
                        .frame(maxWidth: 360)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var diagramState: NanoDiagramView.CableState {
        switch app.outputTask {
        case .running: return .testing
        case .failed: return .failed
        case .idle: return app.outputCalibrationValid ? .ok : .idle
        }
    }

    // MARK: Missing capture-signal recording (first run only)

    /// The Nano's capture signal is recorded once (Settings → Advanced); normally it already exists and this
    /// step only shows the Mac output calibration.
    private var missingStimulusCard: some View {
        Card {
            if case .running(let msg, let p) = app.stimulusTask {
                StatusBadge(kind: .pending, text: msg)
                if let p { ProgressView(value: p).tint(Brand.accent) }
            } else {
                StatusBadge(kind: .warning, text: "One more thing: the app needs to record the Nano Cortex's capture sound once (about a minute).")
                SettingsLink { Text("Open Settings → Advanced…") }
            }
        }
    }

    // MARK: B — output path

    private var outputCard: some View {
        Card {
            Label("Headphone cable", systemImage: "headphones")
                .font(.headline)
            Text("A 3.5 mm cable to a jack or XLR plug works. The check takes about 20 seconds; do it again if you change the cable.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if app.deviceMonitor.captureOutput == nil {
                StatusBadge(kind: .warning, text: "Plug the cable into your Mac's headphone output.")
            }
            taskStatus(app.outputTask)
            if let c = app.outputCalibration, !app.outputTask.isRunning {
                if app.outputCalibrationValid {
                    StatusBadge(kind: .ok, text: "Cable OK")
                    ForEach(c.notes, id: \.self) { StatusBadge(kind: .warning, text: $0) }
                    Details {
                        InfoRow(label: "Output", value: "\(c.deviceName) · \(c.driveMode.shortTitle)")
                        InfoRow(label: "Level", value: String(format: "%+.1f dB", c.gainDB))
                        InfoRow(label: "Clock drift", value: String(format: "%+.0f ppm", c.driftPPM))
                        InfoRow(label: "Noise", value: String(format: "%.0f dBFS", c.noiseFloorDB))
                        if let lo = c.responseDB.first, let hi = c.responseDB.last {
                            InfoRow(label: "Response", value: String(format: "%+.1f dB @ 20 Hz, %+.1f dB @ 20 kHz (compensated)", lo, hi))
                        }
                    }
                } else {
                    StatusBadge(kind: .warning, text: "The output changed: check the cable again.")
                }
            }
            HStack {
                Button {
                    app.calibrateOutput()
                } label: {
                    Label(app.outputCalibrationValid ? "Check again" : "Check cable", systemImage: "checkmark.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(app.calibrationBusy || !app.usbReady || app.deviceMonitor.captureOutput == nil)
            }
        }
    }

    @ViewBuilder
    private func taskStatus(_ task: AppState.TaskState) -> some View {
        switch task {
        case .idle:
            EmptyView()
        case .running(let msg, let p):
            VStack(alignment: .leading, spacing: 6) {
                StatusBadge(kind: .pending, text: msg)
                if let p { ProgressView(value: p).tint(Brand.accent) }
            }
        case .failed(let msg):
            StatusBadge(kind: .error, text: msg)
        }
    }
}
