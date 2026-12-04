import SwiftUI
import UniformTypeIdentifiers

/// Tone browser: TONE3000 tones on the left, the selected tone's models on the right. Clicking a model (or moving
/// through the list with the arrow keys) downloads it and plays it live: guitar into the Nano, headphones on the Mac.
struct ToneBrowserView: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow

    private var browser: ToneBrowserController { app.toneBrowser }
    private var listen: ListenController { app.listen }

    var body: some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Divider()
            if browser.signedIn {
                HSplitView {
                    toneColumn
                        .frame(minWidth: 380, idealWidth: 430)
                    detailColumn
                        .frame(minWidth: 420)
                }
                Divider()
                playerBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            } else {
                signInPrompt
            }
        }
        .frame(minWidth: 880, minHeight: 620)
        .onAppear { browser.open(app: app) }
        .onDisappear { browser.close() }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Link(destination: Tone3000Client.site) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.circle.fill").font(.title2)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Tone Browser").font(.headline)
                        Text("Powered by TONE3000").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if let error = listen.error {
                StatusBadge(kind: .error, text: error)
                Button("Retry") { listen.start(devices: app.deviceMonitor) }
            } else if !listen.running {
                StatusBadge(kind: .warning, text: "Audio stopped: connect the Nano Cortex over USB.")
                Button("Start") { listen.start(devices: app.deviceMonitor) }
                    .disabled(app.deviceMonitor.nano == nil)
            }
            Button {
                browser.browseOnTone3000()
            } label: {
                Label("Browse TONE3000", systemImage: "safari")
            }
            .disabled(browser.signingIn)
            if browser.signedIn {
                Menu {
                    Button("Sign out") { browser.signOut() }
                } label: {
                    Image(systemName: "person.crop.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    private var signInPrompt: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "guitars").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Play TONE3000 tones live").font(.title2.weight(.semibold))
            Text("Sign in with your TONE3000 account, plug the guitar into the Nano Cortex INPUT and put your headphones on the Mac.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 440)
            Button {
                browser.signIn()
            } label: {
                Label("Sign in to TONE3000", systemImage: "person.crop.circle.badge.checkmark")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(browser.signingIn)
            if let e = browser.error { StatusBadge(kind: .error, text: e) }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    // MARK: Tones

    private var toneColumn: some View {
        @Bindable var browser = browser
        return VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $browser.tab) {
                ForEach(ToneBrowserController.Tab.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: browser.tab) { _, _ in browser.reload() }

            if browser.tab == .search { searchControls }
            if let e = browser.error { StatusBadge(kind: .error, text: e) }

            List(selection: Binding(get: { browser.selectedTone?.id }, set: { id in
                if let t = browser.tones.first(where: { $0.id == id }) { browser.select(t) }
            })) {
                ForEach(browser.tones) { tone in
                    ToneRow(tone: tone).tag(tone.id)
                }
                if browser.hasMore {
                    HStack {
                        Spacer()
                        Button("Load more") { browser.loadMore() }.disabled(browser.loadingList)
                        Spacer()
                    }
                    .onAppear { browser.loadMore() }
                }
            }
            .listStyle(.inset)
            .overlay {
                if browser.loadingList, browser.tones.isEmpty {
                    ProgressView()
                } else if !browser.loadingList, browser.tones.isEmpty {
                    Text(browser.tab == .search ? "No tones found." : "Nothing here yet.").foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
    }

    private var searchControls: some View {
        @Bindable var browser = browser
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search amps, pedals, creators…", text: $browser.query.text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if !browser.query.text.isEmpty { browser.query.sort = .bestMatch }
                        browser.reload()
                    }
                Button {
                    browser.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(browser.loadingList)
            }
            HStack(spacing: 8) {
                Picker("Sort", selection: $browser.query.sort) {
                    ForEach(T3K.Sort.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Menu {
                    ForEach(T3K.Gear.allCases) { g in
                        Toggle(g.label, isOn: Binding(get: { browser.query.gears.contains(g) }, set: { on in
                            if on { browser.query.gears.insert(g) } else { browser.query.gears.remove(g) }
                            browser.reload()
                        }))
                    }
                } label: {
                    Text(browser.query.gears.isEmpty ? "All gear" : browser.query.gears.map(\.label).sorted().joined(separator: ", "))
                }
                .fixedSize()
                Picker("Architecture", selection: Binding(get: { browser.query.architecture },
                                                          set: { browser.setArchitecture($0) })) {
                    ForEach(T3K.Architecture.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Toggle("Calibrated", isOn: $browser.query.calibratedOnly)
                    .toggleStyle(.checkbox)
                    .onChange(of: browser.query.calibratedOnly) { _, _ in browser.reload() }
            }
            .controlSize(.small)
            .onChange(of: browser.query.sort) { _, _ in browser.reload() }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detailColumn: some View {
        if let tone = browser.selectedTone {
            VStack(alignment: .leading, spacing: 12) {
                ToneHeader(tone: tone)
                Divider()
                HStack {
                    Text("Models").font(.headline)
                    if browser.loadingModels { ProgressView().controlSize(.small) }
                    Spacer()
                    Text("Click a model, then play. ↑ ↓ to switch.").font(.caption).foregroundStyle(.secondary)
                }
                List(selection: Binding(get: { browser.modelState.modelID }, set: { id in
                    if let m = browser.models.first(where: { $0.id == id }) { browser.play(m) }
                })) {
                    ForEach(browser.models) { model in
                        ModelRow(model: model, state: browser.modelState).tag(model.id)
                    }
                }
                .listStyle(.inset)
                .overlay {
                    if !browser.loadingModels, browser.models.isEmpty {
                        Text("No \(browser.query.architecture.label) models in this tone.").foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "hand.point.left").font(.largeTitle).foregroundStyle(.secondary)
                Text("Choose a tone").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Player

    private var playerBar: some View {
        @Bindable var browser = browser
        @Bindable var listen = listen
        return HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                nowPlaying
                HStack(spacing: 10) {
                    LevelMeterView(title: "In", value: listen.meters.inputs[max(0, listen.dryChannel - 1)])
                    LevelMeterView(title: "Out", value: listen.meters.output)
                }
                .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 6) {
                slider("Input", value: $browser.inputTrimDB, range: -24...24)
                slider("Volume", value: $listen.masterDB, range: -60...6)
                Toggle("Same loudness for every model", isOn: $browser.normalize)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }
            .frame(width: 300)

            VStack(alignment: .leading, spacing: 6) {
                cabRow
                Button {
                    browser.bringToNano()
                    openWindow(id: "main")
                } label: {
                    Label("Bring to Nano", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!browser.canBringToNano)
                .help("Opens this model in step 4 of the capture wizard.")
            }
            .frame(width: 230, alignment: .leading)
        }
    }

    @ViewBuilder
    private var nowPlaying: some View {
        switch browser.modelState {
        case .idle:
            Text("Nothing loaded").foregroundStyle(.secondary)
        case .downloading:
            StatusBadge(kind: .pending, text: "Downloading…")
        case .loading:
            StatusBadge(kind: .pending, text: "Loading the model…")
        case .ready:
            VStack(alignment: .leading, spacing: 2) {
                Text(browser.loadedInfo?.name ?? "Model").font(.headline).lineLimit(1)
                Text([browser.playingTone?.title, browser.playingTone?.user.map { "by \($0.name)" }]
                    .compactMap { $0 }.joined(separator: " "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        case .failed(_, let msg):
            StatusBadge(kind: .error, text: msg)
        }
    }

    private var cabRow: some View {
        @Bindable var browser = browser
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Cab IR").font(.caption.weight(.semibold))
                Picker("", selection: $browser.cabMode) {
                    ForEach(ToneBrowserController.CabMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .disabled(browser.irURL == nil)
            }
            HStack(spacing: 6) {
                Text(browser.irURL?.deletingPathExtension().lastPathComponent ?? "None")
                    .font(.caption)
                    .foregroundStyle(browser.cabActive ? .primary : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Choose…") { if let url = chooseIR() { browser.setIR(url) } }.controlSize(.small)
                if browser.irURL != nil {
                    Button {
                        browser.setIR(nil)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .controlSize(.small)
                }
            }
        }
        .help("Auto: the cab is added to amps and pedals, not to tones that already include one.")
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).font(.caption).frame(width: 46, alignment: .leading)
            Slider(value: value, in: range).controlSize(.small)
            Text(String(format: "%+.1f dB", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .frame(width: 58, alignment: .trailing)
        }
        .contextMenu { Button("Reset to 0 dB") { value.wrappedValue = 0 } }
    }

    private func chooseIR() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav, .aiff]
        panel.title = "Choose a cab impulse response (.wav)"
        if let dir = browser.irURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

// MARK: - Rows

private struct ToneRow: View {
    @Environment(AppState.self) private var app
    let tone: T3K.Tone

    var body: some View {
        HStack(spacing: 10) {
            RemoteImage(url: tone.imageURL, size: 44, placeholder: "waveform")
            VStack(alignment: .leading, spacing: 3) {
                Text(tone.title).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 5) {
                    if let u = tone.user {
                        RemoteImage(url: u.avatarURL.flatMap(URL.init(string:)), size: 14, placeholder: "person.crop.circle", circle: true)
                        Text(u.name).lineLimit(1)
                        if u.isVerified == true { Image(systemName: "checkmark.seal.fill").foregroundStyle(Brand.accent) }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    if let g = tone.gearKind { Tag(g.label) }
                    if let m = tone.makesText { Text(m).lineLimit(1) }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                Button {
                    app.toneBrowser.toggleFavorite(tone)
                } label: {
                    Image(systemName: tone.isFavorite == true ? "heart.fill" : "heart")
                        .foregroundStyle(tone.isFavorite == true ? Color.pink : Color.secondary)
                }
                .buttonStyle(.plain)
                if let d = tone.downloadsCount {
                    Label("\(d)", systemImage: "arrow.down.circle").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

private struct ToneHeader: View {
    @Environment(AppState.self) private var app
    let tone: T3K.Tone

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RemoteImage(url: tone.imageURL, size: 84, placeholder: "waveform")
            VStack(alignment: .leading, spacing: 4) {
                Text(tone.title).font(.title3.weight(.semibold)).lineLimit(2)
                if let u = tone.user {
                    HStack(spacing: 5) {
                        RemoteImage(url: u.avatarURL.flatMap(URL.init(string:)), size: 18, placeholder: "person.crop.circle", circle: true)
                        if let url = u.url.flatMap(URL.init(string:)) {
                            Link(u.name, destination: url)
                        } else {
                            Text(u.name)
                        }
                    }
                    .font(.callout)
                }
                HStack(spacing: 6) {
                    if let g = tone.gearKind { Tag(g.label) }
                    Tag(tone.licenseLabel)
                    if let m = tone.makesText { Text(m).lineLimit(1) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let d = tone.description, !d.isEmpty {
                    Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 6) {
                Button {
                    app.toneBrowser.toggleFavorite(tone)
                } label: {
                    Image(systemName: tone.isFavorite == true ? "heart.fill" : "heart")
                        .foregroundStyle(tone.isFavorite == true ? Color.pink : Color.secondary)
                        .font(.title3)
                }
                .buttonStyle(.plain)
                if let url = tone.pageURL {
                    Link("Open on TONE3000", destination: url).font(.caption)
                }
            }
        }
    }
}

private struct ModelRow: View {
    let model: T3K.Model
    let state: ToneBrowserController.ModelState

    var body: some View {
        HStack(spacing: 8) {
            Group {
                switch state {
                case .downloading(model.id), .loading(model.id):
                    ProgressView().controlSize(.small)
                case .ready(model.id):
                    Image(systemName: "speaker.wave.2.fill").foregroundStyle(Brand.accent)
                case .failed(model.id, _):
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                default:
                    Image(systemName: "play.circle").foregroundStyle(.secondary)
                }
            }
            .frame(width: 18)
            Text(model.name).lineLimit(1)
            Spacer()
            if let a = model.architectureLabel { Tag(a) }
            if let s = model.size { Tag(s.capitalized) }
        }
        .font(.callout)
        .padding(.vertical, 2)
    }
}

private struct Tag: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.15), in: Capsule())
    }
}

/// Image loaded on demand through the browser's in-memory cache.
private struct RemoteImage: View {
    @Environment(AppState.self) private var app
    let url: URL?
    let size: CGFloat
    let placeholder: String
    var circle = false
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: placeholder)
                    .font(.system(size: size * 0.45))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.1))
            }
        }
        .frame(width: size, height: size)
        .clipShape(circle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: size * 0.15, style: .continuous)))
        .task(id: url) { image = await app.toneBrowser.image(for: url) }
    }
}
