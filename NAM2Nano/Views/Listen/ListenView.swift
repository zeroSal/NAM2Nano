import SwiftUI
import UniformTypeIdentifiers

/// "Listen & A/B": play the guitar through the Nano, hear the .nam (official plugin or built-in engine)
/// on the Mac output and switch against the Nano's own capture at matched loudness.
struct ListenView: View {
    @Environment(AppState.self) private var app

    private var listen: ListenController { app.listen }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let error = listen.error { StatusBadge(kind: .error, text: error) }
                abSwitch
                HStack(alignment: .top, spacing: 14) {
                    VStack(spacing: 14) {
                        namCard
                        levelsCard
                    }
                    .frame(maxWidth: .infinity)
                    VStack(spacing: 14) {
                        routingCard
                        inputsCard
                    }
                    .frame(maxWidth: .infinity)
                }
                tips
            }
            .padding(20)
        }
        .frame(minWidth: 820, minHeight: 700)
        .task {
            await listen.loadPluginIfNeeded()
            syncModelFromApp()
            if !listen.running { listen.start(devices: app.deviceMonitor) }
        }
        .onChange(of: app.namInfo?.fileURL) { _, _ in syncModelFromApp() }
        .onDisappear { listen.close() }
    }

    private func syncModelFromApp() {
        if let info = app.namInfo {
            listen.loadModel(url: info.fileURL, inputTrimDB: app.gainStaging?.inputTrimDB ?? 0)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Listen & A/B").font(.title2.weight(.semibold))
                Text(listen.modelURL?.deletingPathExtension().lastPathComponent ?? "No model loaded")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Choose .nam…") { chooseModel() }
            Button {
                if listen.running { listen.stop() } else { listen.start(devices: app.deviceMonitor) }
            } label: {
                Label(listen.running ? "Stop audio" : "Start audio", systemImage: listen.running ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(app.capture.phase.isActive)
        }
    }

    private func chooseModel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "nam") ?? .namModel]
        panel.title = "Choose a Neural Amp Modeler model"
        if panel.runModal() == .OK, let url = panel.url {
            listen.loadModel(url: url, inputTrimDB: 0)
        }
    }

    // MARK: A/B

    private var abSwitch: some View {
        @Bindable var listen = listen
        return Card {
            HStack(spacing: 16) {
                Picker("Source", selection: $listen.source) {
                    ForEach(ListenController.Source.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.large)
                Button {
                    listen.toggleAB()
                } label: {
                    Label("A ⇄ B", systemImage: "arrow.left.arrow.right")
                }
                .keyboardShortcut(.space, modifiers: [])
                .controlSize(.large)
                .help("Space bar: switch between NAM and the Nano Cortex capture")
            }
            HStack(spacing: 18) {
                LevelMeterView(title: "A · NAM", value: listen.meters.nam)
                LevelMeterView(title: "B · Nano Cortex", value: listen.meters.nano)
                LevelMeterView(title: "Mac output", value: listen.meters.output)
            }
        }
    }

    // MARK: NAM

    private var namCard: some View {
        @Bindable var listen = listen
        return Card {
            Text("NAM").font(.headline)
            Picker("Processor", selection: $listen.processor) {
                ForEach(ListenController.Processor.allCases) { p in
                    Text(p == .plugin ? (listen.pluginName ?? p.label) : p.label).tag(p).disabled(p == .plugin && !listen.pluginAvailable)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            pluginStatus
            if let w = listen.pluginWarning { StatusBadge(kind: .warning, text: w) }
            switch listen.processor {
            case .plugin:
                if listen.pluginAvailable {
                    Button("Show plugin window") { Task { await listen.showPluginWindow() } }
                    if listen.modelURL != nil {
                        Text(listen.pluginModelLoaded
                             ? "The model was loaded into the plugin. Its own knobs (gain, EQ, gate, IR) are active."
                             : "Could not set the model automatically: load it with the plugin's model browser.")
                            .font(.caption).foregroundStyle(listen.pluginModelLoaded ? Color.secondary : Color.orange)
                    }
                }
            case .internalEngine:
                if let s = listen.engineStatus {
                    StatusBadge(kind: .warning, text: s)
                } else {
                    Text("NeuralAmpModelerCore — the same engine used to render the capture signal. No EQ, gate or IR.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var pluginStatus: some View {
        switch listen.pluginStatus {
        case .unknown, .loading:
            StatusBadge(kind: .pending, text: "Looking for the NAM plugin (Gateway or NeuralAmpModeler)…")
        case .ready(let name):
            StatusBadge(kind: .ok, text: name)
        case .missing:
            VStack(alignment: .leading, spacing: 6) {
                StatusBadge(kind: .warning, text: "NAM plugin (Gateway / NeuralAmpModeler AU) not installed — using the built-in engine.")
                HStack {
                    Link("Get the plugin", destination: URL(string: "https://www.neuralampmodeler.com/users")!)
                    Button("Rescan") { Task { await listen.rescanPlugin() } }
                }
                .font(.caption)
            }
        case .failed(let why):
            StatusBadge(kind: .error, text: "Plugin: \(why)")
        }
    }

    // MARK: Levels

    private var levelsCard: some View {
        @Bindable var listen = listen
        return Card {
            Text("Levels").font(.headline)
            gainSlider("DI → NAM trim", value: $listen.inputTrimDB, range: -24...24)
            gainSlider("NAM gain", value: $listen.namGainDB, range: -40...40)
            gainSlider("Nano Cortex gain", value: $listen.nanoGainDB, range: -40...40)
            gainSlider("Dry DI gain", value: $listen.diGainDB, range: -40...20)
            gainSlider("Master", value: $listen.masterDB, range: -60...6)
            Divider()
            HStack {
                if let d = listen.meters.loudnessDiffDB {
                    Text(abs(d) < 0.5 ? "A and B have the same loudness"
                         : String(format: "Nano Cortex is %+.1f dB vs NAM (%.0f s of playing)", d, listen.meters.playingSeconds))
                        .font(.caption.monospacedDigit())
                } else {
                    Text("Play a few seconds to measure the loudness of A and B")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset") { listen.resetLoudnessMeasurement() }
                Button("Match loudness") { listen.matchLoudness() }
                    .disabled(listen.meters.loudnessDiffDB == nil)
            }
        }
    }

    private func gainSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 110, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: "%+.1f dB", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .frame(width: 62, alignment: .trailing)
        }
        .contextMenu { Button("Reset to 0 dB") { value.wrappedValue = 0 } }
    }

    // MARK: Routing

    private var routingCard: some View {
        @Bindable var listen = listen
        let outputs = app.deviceMonitor.outputCandidates
        return Card {
            Text("Routing").font(.headline)
            Picker("Mac output", selection: $listen.outputUID) {
                Text("Automatic (\(listen.resolvedOutput(app.deviceMonitor)?.name ?? "none"))").tag("")
                ForEach(outputs) { Text($0.name).tag($0.uid) }
            }
            .onChange(of: listen.outputUID) { _, _ in listen.restart(devices: app.deviceMonitor) }
            Picker("Buffer", selection: $listen.bufferFrames) {
                ForEach(ListenController.bufferChoices, id: \.self) { n in
                    Text(String(format: "%d frames (%.1f ms)", n, Double(n) / 48)).tag(n)
                }
            }
            .onChange(of: listen.bufferFrames) { _, _ in listen.restart(devices: app.deviceMonitor) }
            if listen.running {
                Text(String(format: "Running · buffer %d · CPU %.0f%% · dropouts %d",
                            listen.grantedBufferFrames, listen.meters.cpu * 100, listen.meters.xruns))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(listen.meters.xruns == 0 ? Color.secondary : Color.orange)
            } else {
                Text(app.deviceMonitor.nano == nil ? "Connect the Nano Cortex over USB." : "Audio stopped.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Inputs

    private var inputsCard: some View {
        @Bindable var listen = listen
        return Card {
            Text("Nano Cortex USB inputs").font(.headline)
            ForEach(0..<4, id: \.self) { i in
                LevelMeterView(title: "In \(i + 1)" + role(i + 1), value: listen.meters.inputs[i])
            }
            HStack {
                channelPicker("Dry DI", $listen.dryChannel)
                channelPicker("Nano Cortex L", $listen.nanoLeftChannel)
                channelPicker("Nano Cortex R", $listen.nanoRightChannel)
            }
            Text("Play the guitar: the DI channel must move even with the Nano Cortex bypassed.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func role(_ ch: Int) -> String {
        var roles: [String] = []
        if ch == listen.dryChannel { roles.append("DI") }
        if ch == listen.nanoLeftChannel { roles.append("Nano Cortex L") }
        if ch == listen.nanoRightChannel { roles.append("Nano Cortex R") }
        return roles.isEmpty ? "" : " · " + roles.joined(separator: ", ")
    }

    private func channelPicker(_ title: String, _ value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            ForEach(1...8, id: \.self) { Text("In \($0)").tag($0) }
        }
        .frame(maxWidth: 150)
    }

    // MARK: Tips

    private var tips: some View {
        Card {
            Text("For a fair comparison").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text("• Guitar into the Nano Cortex INPUT, headphones on the Mac output (not the cable going to CAPTURE IN).")
                Text("• On the Nano Cortex: select the preset with the capture and turn off every other block (IR/cab, EQ, gate, reverb…).")
                Text("• In the plugin: IR and EQ off, noise gate off (the Nano Cortex capture has none of these).")
                Text("• Play a few seconds, press Match loudness, then switch with the space bar.")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }
}
