import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        let inCount = max(app.deviceMonitor.nano?.inputChannels ?? 8, 3)

        Form {
            Section("Output to CAPTURE IN (Mac)") {
                Picker("Output device", selection: $settings.outputDeviceUID) {
                    Text("Automatic (headphone jack)").tag("")
                    ForEach(app.deviceMonitor.outputCandidates) { d in
                        Text(d.name).tag(d.uid)
                    }
                }
                LabeledContent("Output volume") {
                    Slider(value: $settings.outputVolume, in: 0.1...1)
                        .frame(width: 180)
                    Text("\(Int(settings.outputVolume * 100)) %").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                Text("Full volume gives the best signal-to-noise ratio. Changing device, cable or volume requires calibrating the output again (step 3 B).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Nano USB channels") {
                Picker("CAPTURE IN monitor", selection: $settings.captureInChannel) {
                    ForEach(1...inCount, id: \.self) { Text("In \($0)").tag($0) }
                }
                Picker("Capture start marker", selection: $settings.markerChannel) {
                    ForEach(1...inCount, id: \.self) { Text("In \($0)").tag($0) }
                }
                Picker("Buffer", selection: $settings.bufferFrames) {
                    ForEach(AppSettings.bufferChoices, id: \.self) { Text("\($0) samples").tag($0) }
                }
                Text("Firmware 2.3.0: In 2 carries CAPTURE IN (pre gain); In 3 drops to digital silence when the capture signal starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Levels and sync") {
                Toggle("Input calibration from input_level_dbu", isOn: $settings.applyInputCalibration)
                LabeledContent("Capture signal reference (dBu @ 0 dBFS)") {
                    TextField("", value: $settings.stimulusReferenceDBu, format: .number.precision(.fractionLength(1)))
                        .frame(width: 70)
                }
                LabeledContent("CAPTURE IN target peak (dBFS)") {
                    TextField("", value: $settings.captureInTargetPeakDB, format: .number.precision(.fractionLength(1)))
                        .frame(width: 70)
                }
                Toggle("Retry automatically if the Nano reports a too hot / too low signal", isOn: $settings.autoRetryLevel)
            }
            Section("Advanced · Nano capture signal") {
                stimulusSection
            }
            Section {
                HStack {
                    Button("Restore defaults") { settings.resetToDefaults() }
                    Spacer()
                    Button("Show calibration files") {
                        NSWorkspace.shared.open(CalibrationStore.directory)
                    }
                    Button("Restart audio") { Task { await app.restartAudio() } }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .padding(.vertical, 8)
        .onChange(of: settings.outputDeviceUID) { _, _ in app.applyOutputDevice() }
        .onChange(of: settings.captureInChannel) { _, _ in app.applyChannels() }
        .onChange(of: settings.markerChannel) { _, _ in app.applyChannels() }
        .onChange(of: settings.bufferFrames) { _, _ in Task { await app.restartAudio() } }
        .onChange(of: settings.applyInputCalibration) { _, _ in app.recomputeGainStaging() }
        .onChange(of: settings.stimulusReferenceDBu) { _, _ in app.recomputeGainStaging() }
        .onChange(of: settings.captureInTargetPeakDB) { _, _ in app.recomputeGainStaging() }
    }

    /// One-time recording of the Nano's own capture signal (moved out of step 3: it uses a different cable
    /// from every capture and is only needed again after a firmware update).
    @ViewBuilder
    private var stimulusSection: some View {
        if let s = app.stimulus {
            LabeledContent("Recorded") {
                Text(String(format: "%@ · %.1f s · FW %@", s.ref.recordedAt.formatted(date: .abbreviated, time: .shortened),
                            Double(s.ref.frames) / 48_000, s.ref.firmware ?? "?"))
                    .monospacedDigit()
            }
        } else {
            Text("Not recorded yet: captures need it.").foregroundStyle(.orange)
        }
        Text("The app records the Nano's capture signal once and reuses it for every capture. Record it again only after a Nano firmware update. Temporary cable: **OUT 2R (CAPTURE OUT) → CAPTURE IN**, BOOST off, preset without noise gate; Bluetooth connected. About 3½ minutes (the Nano finishes its training before it can be left). Then put the cable back on the Mac headphone jack.")
            .font(.caption).foregroundStyle(.secondary)
        switch app.stimulusTask {
        case .running(let msg, let p):
            StatusBadge(kind: .pending, text: msg)
            if let p { ProgressView(value: p).tint(Brand.violet) }
        case .failed(let msg):
            StatusBadge(kind: .error, text: msg)
        case .idle:
            EmptyView()
        }
        HStack {
            Spacer()
            Button(app.stimulus == nil ? "Record capture signal" : "Record again") { app.recordStimulus() }
                .disabled(app.calibrationBusy || !app.usbReady || !app.bleReady || app.capture.phase.isActive)
        }
        if !app.bleReady {
            Text("Needs Bluetooth: connect the Nano in step 2 first.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
