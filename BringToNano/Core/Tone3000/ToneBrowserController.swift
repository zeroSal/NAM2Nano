import AppKit
import Foundation
import Observation

/// Tone browser: TONE3000 search / library → the tone's models → download on click → live in the built-in
/// engine (guitar into the Nano INPUT, headphones on the Mac) → optionally to the capture wizard.
@MainActor
@Observable
final class ToneBrowserController {

    enum Tab: String, CaseIterable, Identifiable {
        case search, favorites, downloaded
        var id: String { rawValue }
        var label: String {
            switch self {
            case .search: return "Browse"
            case .favorites: return "Favorites"
            case .downloaded: return "Downloaded"
            }
        }
    }

    enum CabMode: Int, CaseIterable, Identifiable {
        case auto, on, off
        var id: Int { rawValue }
        var label: String { ["Auto", "On", "Off"][rawValue] }
    }

    enum ModelState: Equatable {
        case idle
        case downloading(Int)
        case loading(Int)
        case ready(Int)
        case failed(Int, String)

        var modelID: Int? {
            switch self {
            case .idle: return nil
            case .downloading(let id), .loading(let id), .ready(let id), .failed(let id, _): return id
            }
        }
    }

    private enum Key {
        static let ir = "browser.irPath", cab = "browser.cabMode", normalize = "browser.normalize"
        static let arch = "browser.architecture"
    }

    // MARK: State

    private(set) var signedIn: Bool
    private(set) var signingIn = false
    var tab: Tab = .search
    var query = Tone3000Client.SearchQuery()
    private(set) var tones: [T3K.Tone] = []
    private(set) var totalPages = 1
    private(set) var loadingList = false
    private(set) var error: String?

    private(set) var selectedTone: T3K.Tone?
    private(set) var models: [T3K.Model] = []
    private(set) var loadingModels = false
    private(set) var modelState: ModelState = .idle
    private(set) var loadedInfo: NAMModelInfo?
    /// The tone of the model being played (the selection may have moved on).
    private(set) var playingTone: T3K.Tone?
    private(set) var loadedFile: URL?

    private(set) var irURL: URL?
    var cabMode: CabMode { didSet { defaults.set(cabMode.rawValue, forKey: Key.cab); applyCab() } }
    var normalize: Bool { didSet { defaults.set(normalize, forKey: Key.normalize); applyLevels() } }
    /// Added to the model's own input calibration.
    var inputTrimDB: Double = 0 { didSet { applyLevels() } }

    @ObservationIgnored let client = Tone3000Client()
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var images: [URL: NSImage] = [:]
    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var modelTask: Task<Void, Never>?
    @ObservationIgnored private weak var app: AppState?

    static var downloadDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("BringToNano/tone3000", isDirectory: true)
    }

    init() {
        defaults.register(defaults: [Key.cab: CabMode.auto.rawValue, Key.normalize: true,
                                     Key.arch: T3K.Architecture.a2.rawValue])
        signedIn = client.isSignedIn
        cabMode = CabMode(rawValue: defaults.integer(forKey: Key.cab)) ?? .auto
        normalize = defaults.bool(forKey: Key.normalize)
        query.architecture = T3K.Architecture(rawValue: defaults.string(forKey: Key.arch) ?? "") ?? .a2
        if let path = defaults.string(forKey: Key.ir), FileManager.default.fileExists(atPath: path) {
            irURL = URL(fileURLWithPath: path)
        }
    }

    private var listen: ListenController? { app?.listen }

    // MARK: Window lifecycle

    func open(app: AppState) {
        self.app = app
        app.listen.beginBrowsing(devices: app.deviceMonitor)
        applyCab()
        if let url = loadedFile, let info = loadedInfo {
            app.listen.loadModel(url: url, inputTrimDB: trim(for: info), namGainDB: gain(for: info))
        }
        if signedIn, tones.isEmpty { reload() }
    }

    func close() {
        listen?.endBrowsing(stopAudio: true)
    }

    // MARK: Account

    func signIn() {
        guard !signingIn else { return }
        signingIn = true
        error = nil
        Task {
            defer { signingIn = false }
            do {
                try await client.signIn()
                signedIn = true
                reload()
            } catch Tone3000Client.ClientError.canceled {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func signOut() {
        client.signOut()
        signedIn = false
        tones = []
        selectedTone = nil
        models = []
    }

    /// TONE3000's own browser ("Select"): pick a tone on tone3000.com, then audition its models here.
    func browseOnTone3000() {
        guard !signingIn else { return }
        signingIn = true
        error = nil
        Task {
            defer { signingIn = false }
            do {
                let id = try await client.selectTone(architecture: query.architecture)
                signedIn = true
                if tones.isEmpty { reload() }
                if let id { select(try await client.tone(id: id, architecture: query.architecture)) }
            } catch Tone3000Client.ClientError.canceled {
            } catch {
                handle(error)
            }
        }
    }

    // MARK: Lists

    func setArchitecture(_ a: T3K.Architecture) {
        guard query.architecture != a else { return }
        query.architecture = a
        defaults.set(a.rawValue, forKey: Key.arch)
        reload()
        if let t = selectedTone { select(t) }
    }

    /// Reloads the current tab from page 1.
    func reload() {
        query.page = 1
        fetch(append: false)
    }

    var hasMore: Bool { query.page < totalPages }

    func loadMore() {
        guard hasMore, !loadingList else { return }
        query.page += 1
        fetch(append: true)
    }

    private func fetch(append: Bool) {
        guard signedIn else { return }
        listTask?.cancel()
        loadingList = true
        error = nil
        let q = query, tab = tab
        listTask = Task {
            defer { if !Task.isCancelled { loadingList = false } }
            do {
                let page: T3K.Page<T3K.Tone>
                switch tab {
                case .search: page = try await client.search(q)
                case .favorites: page = try await client.library(.favorited, page: q.page)
                case .downloaded: page = try await client.library(.downloaded, page: q.page)
                }
                if Task.isCancelled { return }
                tones = append ? tones + page.data.filter { t in !tones.contains { $0.id == t.id } } : page.data
                totalPages = page.totalPages ?? 1
            } catch {
                if Task.isCancelled { return }
                if append { query.page -= 1 }
                handle(error)
            }
        }
    }

    // MARK: Tone

    func select(_ tone: T3K.Tone) {
        selectedTone = tone
        models = []
        loadingModels = true
        let arch = query.architecture
        Task {
            defer { if selectedTone?.id == tone.id { loadingModels = false } }
            do {
                let list = try await client.models(toneID: tone.id, architecture: arch)
                guard selectedTone?.id == tone.id else { return }
                models = list
            } catch {
                handle(error)
            }
        }
    }

    func toggleFavorite(_ tone: T3K.Tone) {
        let on = !(tone.isFavorite ?? false)
        update(tone.id) { $0.isFavorite = on; $0.favoritesCount = max(0, ($0.favoritesCount ?? 0) + (on ? 1 : -1)) }
        Task {
            do {
                try await client.setFavorite(on, toneID: tone.id)
            } catch {
                update(tone.id) { $0.isFavorite = !on; $0.favoritesCount = max(0, ($0.favoritesCount ?? 0) + (on ? -1 : 1)) }
                handle(error)
            }
        }
    }

    private func update(_ id: Int, _ change: (inout T3K.Tone) -> Void) {
        if let i = tones.firstIndex(where: { $0.id == id }) { change(&tones[i]) }
        if selectedTone?.id == id, var t = selectedTone { change(&t); selectedTone = t }
        if playingTone?.id == id, var t = playingTone { change(&t); playingTone = t }
    }

    func image(for url: URL?) async -> NSImage? {
        guard let url else { return nil }
        if let img = images[url] { return img }
        let img = await client.image(url)
        if images.count > 400 { images.removeAll() }
        images[url] = img
        return img
    }

    // MARK: Model

    /// Downloads (if not already on disk) and loads `model` into the live engine.
    func play(_ model: T3K.Model) {
        guard let listen else { return }
        modelTask?.cancel()
        modelState = .downloading(model.id)
        let tone = selectedTone
        modelTask = Task { [weak self] in
            guard let self else { return }
            do {
                let file = try await localFile(for: model)
                if Task.isCancelled { return }
                modelState = .loading(model.id)
                let info = try await Task.detached(priority: .userInitiated) { try NAMParser.parse(url: file) }.value
                if Task.isCancelled { return }
                loadedInfo = info
                loadedFile = file
                playingTone = tone
                applyCab()
                listen.loadModel(url: file, inputTrimDB: trim(for: info), namGainDB: gain(for: info)) { [weak self] err in
                    guard let self, self.modelState.modelID == model.id else { return }
                    self.modelState = err.map { .failed(model.id, $0) } ?? .ready(model.id)
                }
            } catch {
                if Task.isCancelled { return }
                modelState = .failed(model.id, error.localizedDescription)
                handle(error, silent: true)
            }
        }
    }

    /// ↑/↓ in the model list.
    func step(_ delta: Int) {
        guard !models.isEmpty else { return }
        let current = models.firstIndex { $0.id == modelState.modelID } ?? (delta > 0 ? -1 : models.count)
        let next = min(max(current + delta, 0), models.count - 1)
        if next != current { play(models[next]) }
    }

    private func localFile(for model: T3K.Model) async throws -> URL {
        let dir = Self.downloadDirectory
        let prefix = "\(model.toneID.map { "\($0)-" } ?? "")\(model.id)-"
        if let existing = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .first(where: { $0.lastPathComponent.hasPrefix(prefix) }) {
            return existing
        }
        return try await client.download(model, to: dir)
    }

    private func trim(for info: NAMModelInfo) -> Double {
        guard let app else { return inputTrimDB }
        return GainStaging.compute(for: info, settings: app.settings).inputTrimDB + inputTrimDB
    }

    /// NAM's loudness normalisation: −18 dB for every model, so switching does not jump in level.
    private func gain(for info: NAMModelInfo) -> Double {
        guard normalize, let l = info.loudness else { return 0 }
        return max(-24, min(24, -18 - l))
    }

    private func applyLevels() {
        guard let listen, let info = loadedInfo else { return }
        listen.inputTrimDB = trim(for: info)
        listen.namGainDB = gain(for: info)
    }

    // MARK: Cab

    /// Whether the cab IR is applied to the current tone.
    var cabActive: Bool {
        guard irURL != nil else { return false }
        switch cabMode {
        case .on: return true
        case .off: return false
        case .auto: return (playingTone ?? selectedTone)?.gearKind?.wantsCab ?? false
        }
    }

    func setIR(_ url: URL?) {
        irURL = url
        defaults.set(url?.path, forKey: Key.ir)
        if url != nil, cabMode == .off { cabMode = .auto }
        applyCab()
    }

    private func applyCab() {
        guard let listen else { return }
        if !listen.setBrowserIR(cabActive ? irURL : nil) { error = "Could not read the IR file." }
    }

    // MARK: Wizard

    /// Hands the loaded model to step 4 of the capture wizard.
    func bringToNano() {
        guard let app, let file = loadedFile else { return }
        var source = "TONE3000"
        if let t = playingTone {
            source += ": \(t.title)"
            if let u = t.user { source += " by \(u.name)" }
        }
        app.selectNAM(url: file, source: source)
        if app.isReachable(.nam) { app.go(to: .nam) }
    }

    var canBringToNano: Bool {
        if case .ready = modelState, loadedFile != nil, app?.capture.phase.isActive == false { return true }
        return false
    }

    // MARK: Errors

    private func handle(_ error: Error, silent: Bool = false) {
        if case Tone3000Client.ClientError.notSignedIn = error {
            signedIn = false
        }
        if !silent { self.error = error.localizedDescription }
    }
}
