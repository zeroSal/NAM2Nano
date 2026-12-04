import SwiftUI
import UniformTypeIdentifiers

/// Compare: guitar into the Nano, headphones on the Mac. A = the .nam in the NAM plugin, B = the new capture on
/// the Nano, both with the same IR and nothing else, switched at matched loudness.
struct ListenView: View {
    @Environment(AppState.self) private var app

    private var listen: ListenController { app.listen }

    /// The IR question is asked once per opening, before the setup.
    @State private var irChosen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if !irChosen {
                irPrompt
            } else {
                status
                abButtons
                loudnessBar
                irRow
            }
            Spacer(minLength: 0)
            advanced
        }
        .padding(24)
        .frame(minWidth: 660, minHeight: 560)
        .task {
            listen.endBrowsing(stopAudio: false)
            await listen.loadPluginIfNeeded()
            if !listen.running { listen.start(devices: app.deviceMonitor) }
        }
        .onDisappear {
            listen.close()
            irChosen = false
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Compare").font(.largeTitle.weight(.semibold))
            Text("\(modelName)  vs  “\(app.metadata.trimmedName.isEmpty ? "Nano Cortex" : app.metadata.trimmedName)” on the Nano Cortex")
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var modelName: String {
        app.namInfo?.name ?? listen.modelURL?.deletingPathExtension().lastPathComponent ?? "No model"
    }

    // MARK: IR prompt

    private var irPrompt: some View {
        Card {
            Text("Which IR (cab) do you want to hear?").font(.title3.weight(.semibold))
            Text("The NAM plugin and the Mac apply it to both sides, so they play the same cab.")
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                if let last = listen.irURL {
                    Button {
                        start(with: last)
                    } label: {
                        Label("Use “\(last.deletingPathExtension().lastPathComponent)”", systemImage: "waveform")
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Choose another…") { if let url = chooseIR() { start(with: url) } }
                } else {
                    Button {
                        if let url = chooseIR() { start(with: url) }
                    } label: {
                        Label("Choose IR…", systemImage: "waveform")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Without IR") { start(with: nil) }
            }
            .controlSize(.large)
        }
    }

    private func start(with ir: URL?) {
        listen.setIR(ir)
        irChosen = true
        Task { await listen.prepareComparison(app: app) }
    }

    private func chooseIR() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav, .aiff]
        panel.title = "Choose an impulse response (.wav)"
        if let dir = listen.irURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: Status

    @ViewBuilder
    private var status: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = listen.error {
                StatusBadge(kind: .error, text: error)
            }
            switch listen.preparation {
            case .idle:
                EmptyView()
            case .working(let msg):
                StatusBadge(kind: .pending, text: msg)
            case .ready:
                StatusBadge(kind: .ok, text: "Ready: play and switch with the space bar.")
            case .failed(let msg):
                StatusBadge(kind: .error, text: msg)
            }
            ForEach(listen.preparationNotes, id: \.self) { StatusBadge(kind: .warning, text: $0) }
            if let w = listen.pluginWarning { StatusBadge(kind: .warning, text: w) }
            if case .missing = listen.pluginStatus {
                StatusBadge(kind: .warning, text: "NAM plugin (Gateway) not installed: using the built-in engine, without IR.")
            }
        }
    }

    // MARK: A/B

    private var abButtons: some View {
        HStack(spacing: 14) {
            sideButton(.nam, title: "A · NAM", subtitle: listen.pluginName ?? "Built-in engine", level: listen.meters.nam)
            sideButton(.nano, title: "B · Nano Cortex", subtitle: "Capture", level: listen.meters.nano)
        }
        .background {
            Button("") { listen.toggleAB() }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
        }
    }

    private func sideButton(_ source: ListenController.Source, title: String, subtitle: String, level: Float) -> some View {
        let selected = listen.source == source
        return Button {
            listen.source = source
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                LevelMeterView(title: "", value: level)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Brand.accent.opacity(0.18) : Brand.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? Brand.accent : Color(nsColor: .separatorColor).opacity(0.6), lineWidth: selected ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Loudness + plugin

    private var loudnessBar: some View {
        HStack(spacing: 12) {
            Group {
                if let d = listen.meters.loudnessDiffDB {
                    Text(abs(d) < 0.5 ? "Same loudness" : String(format: "Nano Cortex %+.1f dB vs NAM", d))
                } else {
                    Text("Play a few seconds, then match the loudness")
                }
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            Spacer()
            Button {
                listen.matchLoudness()
            } label: {
                Label("Match loudness", systemImage: "speaker.wave.2")
            }
            .disabled(listen.meters.loudnessDiffDB == nil)
            Button {
                Task { await listen.showPluginWindow() }
            } label: {
                Label("Show plugin window", systemImage: "macwindow")
            }
            .disabled(!listen.pluginAvailable)
        }
        .controlSize(.large)
    }

    // MARK: IR

    private var irRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "waveform").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(listen.irURL.map { "IR: \($0.deletingPathExtension().lastPathComponent)" } ?? "No IR")
                if let note = irNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Change IR…") {
                if let url = chooseIR() {
                    listen.setIR(url)
                    Task { await listen.prepareComparison(app: app) }
                }
            }
            if listen.irURL != nil {
                Button("Remove") {
                    listen.setIR(nil)
                    Task { await listen.prepareComparison(app: app) }
                }
            }
        }
        .disabled({ if case .working = listen.preparation { return true } else { return false } }())
    }

    private var irNote: String? {
        listen.irURL == nil ? nil : "Applied to both sides (the Nano Cortex's cab is off)."
    }

    // MARK: Advanced

    private var advanced: some View {
        @Bindable var listen = listen
        let outputs = app.deviceMonitor.outputCandidates
        return Details(title: "Settings") {
            Picker("Headphones on", selection: $listen.outputUID) {
                Text("Automatic (\(listen.resolvedOutput(app.deviceMonitor)?.name ?? "none"))").tag("")
                ForEach(outputs) { Text($0.name).tag($0.uid) }
            }
            .onChange(of: listen.outputUID) { _, _ in listen.restart(devices: app.deviceMonitor) }
            gainSlider("Volume", value: $listen.masterDB, range: -60...6)
            gainSlider("NAM gain", value: $listen.namGainDB, range: -40...40)
            Picker("NAM", selection: $listen.processor) {
                ForEach(ListenController.Processor.allCases) { p in
                    Text(p == .plugin ? (listen.pluginName ?? p.label) : p.label).tag(p).disabled(p == .plugin && !listen.pluginAvailable)
                }
            }
            .pickerStyle(.segmented)
            Picker("Buffer", selection: $listen.bufferFrames) {
                ForEach(ListenController.bufferChoices, id: \.self) { n in
                    Text(String(format: "%d frames (%.1f ms)", n, Double(n) / 48)).tag(n)
                }
            }
            .onChange(of: listen.bufferFrames) { _, _ in listen.restart(devices: app.deviceMonitor) }
            HStack {
                channelPicker("Dry DI", $listen.dryChannel)
                channelPicker("Nano L", $listen.nanoLeftChannel)
                channelPicker("Nano R", $listen.nanoRightChannel)
            }
            Text(listen.running
                 ? String(format: "Audio running · buffer %d · CPU %.0f%% · dropouts %d",
                          listen.grantedBufferFrames, listen.meters.cpu * 100, listen.meters.xruns)
                 : "Audio stopped.")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func gainSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 90, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: "%+.1f dB", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .frame(width: 62, alignment: .trailing)
        }
        .contextMenu { Button("Reset to 0 dB") { value.wrappedValue = 0 } }
    }

    private func channelPicker(_ title: String, _ value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            ForEach(1...8, id: \.self) { Text("In \($0)").tag($0) }
        }
        .frame(maxWidth: 150)
    }
}
