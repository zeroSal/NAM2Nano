import SwiftUI

/// Step 3: the two calibrations that replace the old OUT 1L self-loop (the Nano mutes USB
/// playback in capture mode, so the processed signal comes from a Mac output instead).
struct Step3CalibrationView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    StepHeader(title: "Calibration",
                               instructions: "In capture mode the Nano mutes the Mac's USB playback, so the NAM-processed signal reaches CAPTURE IN from the Mac's headphone jack. Connect that cable and calibrate it once.")
                    if app.stimulus == nil || app.stimulusTask.isRunning { missingStimulusCard }
                    outputCard
                }
                .padding(.trailing, 6)
            }
            .frame(width: 410)

            VStack(spacing: 10) {
                NanoDiagramView(mode: .cabling(.macOutput, diagramState))
                Text("Mac headphone jack → CAPTURE IN")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                if app.outputTask.isRunning {
                    LevelMeterView(title: "CAPTURE IN (USB In \(app.settings.captureInChannel))", value: app.audio.meters.captureInDB)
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
                if let p { ProgressView(value: p).tint(Brand.violet) }
            } else {
                StatusBadge(kind: .warning, text: "The Nano's capture signal has not been recorded on this Mac yet. It is a one-time setup (with a separate cable), done in Settings → Advanced.")
                SettingsLink { Text("Open Settings…") }
            }
        }
    }

    // MARK: B — output path

    private var outputCard: some View {
        Card {
            Label("Calibrate the Mac output", systemImage: "headphones")
                .font(.headline)
            Text("Connect the **Mac headphone jack** to **CAPTURE IN** (3.5 mm → jack or → XLR cable). The app detects the cable wiring and measures level, frequency response and clock drift (~20 s, Bluetooth not needed). Repeat it if you change cable or output.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let device = app.deviceMonitor.captureOutput {
                InfoRow(label: "Output", value: device.name)
            } else {
                StatusBadge(kind: .warning, text: "No output found: plug the cable into the headphone jack, or choose an output in Settings (⌘,).")
            }
            taskStatus(app.outputTask)
            if let c = app.outputCalibration, !app.outputTask.isRunning {
                if app.outputCalibrationValid {
                    StatusBadge(kind: .ok, text: String(format: "%@ · %@ · path %+.1f dB · drift %+.0f ppm · noise %.0f dBFS",
                                                        c.deviceName, c.driveMode.shortTitle, c.gainDB, c.driftPPM, c.noiseFloorDB))
                    ForEach(c.notes, id: \.self) { StatusBadge(kind: .warning, text: $0) }
                    if let lo = c.responseDB.first, let hi = c.responseDB.last {
                        Text(String(format: "Response vs 1 kHz: %+.1f dB @ 20 Hz, %+.1f dB @ 20 kHz (compensated automatically).", lo, hi))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    StatusBadge(kind: .warning, text: "Calibrated on \(c.deviceName): calibrate again for the current output.")
                }
            }
            HStack {
                Button {
                    app.calibrateOutput()
                } label: {
                    Label(app.outputCalibrationValid ? "Calibrate again" : "Calibrate output", systemImage: "slider.horizontal.3")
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
                if let p { ProgressView(value: p).tint(Brand.violet) }
            }
        case .failed(let msg):
            StatusBadge(kind: .error, text: msg)
        }
    }
}
