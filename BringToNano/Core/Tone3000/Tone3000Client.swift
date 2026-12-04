import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security

/// TONE3000 API client: OAuth 2.0 + PKCE through ASWebAuthenticationSession (no client secret, no server),
/// tokens in the Keychain, proactive refresh, one retry on 401.
@MainActor
final class Tone3000Client: NSObject {

    enum ClientError: LocalizedError {
        case notSignedIn, canceled, badCallback(String), http(Int, String), rateLimited, noClientID

        var errorDescription: String? {
            switch self {
            case .notSignedIn: return "Sign in to TONE3000 first."
            case .canceled: return "Canceled."
            case .badCallback(let msg): return "TONE3000 sign-in failed: \(msg)"
            case .http(let code, let msg): return "TONE3000 error \(code)\(msg.isEmpty ? "" : ": \(msg)")"
            case .rateLimited: return "TONE3000 rate limit reached: wait a minute and try again."
            case .noClientID: return "No TONE3000 client ID: set one in Settings."
            }
        }
    }

    /// The app's publishable key (safe to ship: the PKCE flow needs no secret). Overridable in Settings.
    static let defaultClientID = "t3k_pub_GNDzknezvr_MZFI49EPW3sm_okzu2d7D"
    static let clientIDKey = "tone3000.clientID"
    static let redirectScheme = "bringtonano"
    static let redirectURI = "bringtonano://callback"
    static let site = URL(string: "https://www.tone3000.com")!
    private static let api = URL(string: "https://www.tone3000.com/api/v1/")!

    private struct Tokens: Codable {
        var access: String
        var refresh: String?
        var expiresAt: Date
    }

    private var tokens: Tokens?
    private var refreshTask: Task<Void, Error>?
    private var authSession: ASWebAuthenticationSession?

    override init() {
        super.init()
        tokens = Keychain.load().flatMap { try? JSONDecoder().decode(Tokens.self, from: $0) }
    }

    var isSignedIn: Bool { tokens != nil }

    var clientID: String {
        let custom = UserDefaults.standard.string(forKey: Self.clientIDKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return custom.isEmpty ? Self.defaultClientID : custom
    }

    // MARK: OAuth

    /// Plain sign-in.
    func signIn() async throws {
        _ = try await authorize(extra: [:])
    }

    /// TONE3000's own browser ("Select"): the user picks a tone there; signs in on the way. Returns the tone id.
    func selectTone(architecture: T3K.Architecture) async throws -> Int? {
        let params = try await authorize(extra: ["prompt": "select_tone", "format": "nam",
                                                 "architecture": architecture.rawValue])
        return params["tone_id"].flatMap { Int($0) }
    }

    private func authorize(extra: [String: String]) async throws -> [String: String] {
        let clientID = clientID
        guard !clientID.isEmpty else { throw ClientError.noClientID }
        let verifier = Self.randomURLSafe(bytes: 48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(bytes: 16)
        var comps = URLComponents(url: Self.api.appendingPathComponent("oauth/authorize"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        items += extra.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        comps.queryItems = items

        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: comps.url!, callbackURLScheme: Self.redirectScheme) { url, error in
                if let url { cont.resume(returning: url); return }
                if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin {
                    cont.resume(throwing: ClientError.canceled)
                } else {
                    cont.resume(throwing: error ?? ClientError.canceled)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            if !session.start() { cont.resume(throwing: ClientError.badCallback("could not open the sign-in window")) }
        }
        authSession = nil

        var params: [String: String] = [:]
        for item in URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            params[item.name] = item.value ?? ""
        }
        if params["canceled"] == "true" { throw ClientError.canceled }
        if let err = params["error"] { throw ClientError.badCallback(params["error_description"] ?? err) }
        guard params["state"] == state else { throw ClientError.badCallback("state mismatch") }
        guard let code = params["code"] else { throw ClientError.badCallback("no authorization code") }

        let session: T3K.Session = try await tokenRequest([
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier,
            "redirect_uri": Self.redirectURI, "client_id": clientID,
        ])
        store(session)
        return params
    }

    func signOut() {
        tokens = nil
        Keychain.delete()
    }

    private func tokenRequest(_ form: [String: String]) async throws -> T3K.Session {
        var req = URLRequest(url: Self.api.appendingPathComponent("oauth/token"))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var comps = URLComponents()
        comps.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        // URLComponents leaves "+" unescaped, which a form body decodes as a space.
        req.httpBody = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: req)
        try Self.check(response, data)
        return try JSONDecoder().decode(T3K.Session.self, from: data)
    }

    private func store(_ s: T3K.Session) {
        let t = Tokens(access: s.accessToken, refresh: s.refreshToken ?? tokens?.refresh,
                       expiresAt: Date().addingTimeInterval(s.expiresIn ?? 3600))
        tokens = t
        if let data = try? JSONEncoder().encode(t) { Keychain.save(data) }
    }

    /// Refreshes 60 s before expiry (or when forced). Concurrent callers share one refresh.
    private func validAccessToken(force: Bool = false) async throws -> String {
        guard let t = tokens else { throw ClientError.notSignedIn }
        if !force, t.expiresAt.timeIntervalSinceNow > 60 { return t.access }
        guard let refresh = t.refresh else { signOut(); throw ClientError.notSignedIn }
        if let pending = refreshTask {
            try await pending.value
        } else {
            let task = Task { @MainActor in
                do {
                    let s = try await self.tokenRequest(["grant_type": "refresh_token", "refresh_token": refresh,
                                                         "client_id": self.clientID])
                    self.store(s)
                } catch ClientError.http(let code, _) where code == 400 || code == 401 {
                    self.signOut()
                    throw ClientError.notSignedIn
                }
            }
            refreshTask = task
            defer { refreshTask = nil }
            try await task.value
        }
        guard let access = tokens?.access else { throw ClientError.notSignedIn }
        return access
    }

    // MARK: Requests

    private func send(_ url: URL, method: String = "GET") async throws -> Data {
        var retried = false
        while true {
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("Bearer \(try await validAccessToken(force: retried))", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: req)
            if (response as? HTTPURLResponse)?.statusCode == 401, !retried {
                retried = true
                continue
            }
            try Self.check(response, data)
            return data
        }
    }

    private func get<T: Decodable>(_ path: String, _ query: [String: String?] = [:]) async throws -> T {
        var comps = URLComponents(url: Self.api.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        let items = query.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }.sorted { $0.name < $1.name }
        if !items.isEmpty { comps.queryItems = items }
        let data = try await send(comps.url!)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let file = Self.saveDiagnostic(data, name: path)
            throw ClientError.http(200, "unexpected response \(Self.describe(error))\(file.map { " · saved to \($0.path)" } ?? "")")
        }
    }

    /// The failing body, for debugging (no token in it).
    private static func saveDiagnostic(_ data: Data, name: String) -> URL? {
        let dir = ToneBrowserController.downloadDirectory.deletingLastPathComponent().appendingPathComponent("diagnostics")
        let file = dir.appendingPathComponent("tone3000-" + name.replacingOccurrences(of: "/", with: "-") + ".json")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: file)
            return file
        } catch {
            return nil
        }
    }

    private static func describe(_ error: Error) -> String {
        func path(_ ctx: DecodingError.Context) -> String {
            ctx.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        }
        switch error as? DecodingError {
        case .keyNotFound(let key, let ctx)?: return "(missing \(path(ctx)).\(key.stringValue))"
        case .typeMismatch(let type, let ctx)?: return "(\(path(ctx)) is not \(type))"
        case .valueNotFound(let type, let ctx)?: return "(\(path(ctx)) is null, expected \(type))"
        case .dataCorrupted(let ctx)?: return "(\(path(ctx)): \(ctx.debugDescription))"
        default: return "(\(error.localizedDescription))"
        }
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if (200..<300).contains(http.statusCode) { return }
        if http.statusCode == 429 { throw ClientError.rateLimited }
        var msg = ""
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            msg = (json["error_description"] as? String) ?? (json["message"] as? String) ?? (json["error"] as? String) ?? ""
        }
        throw ClientError.http(http.statusCode, msg)
    }

    // MARK: API

    struct SearchQuery: Equatable {
        var text = ""
        var sort: T3K.Sort = .trending
        var gears: Set<T3K.Gear> = []
        var architecture: T3K.Architecture = .a2
        var calibratedOnly = false
        var page = 1
    }

    func search(_ q: SearchQuery) async throws -> T3K.Page<T3K.Tone> {
        let text = q.text.trimmingCharacters(in: .whitespaces)
        return try await get("tones/search", [
            "query": text.isEmpty ? nil : text,
            "sort": q.sort == .bestMatch && text.isEmpty ? T3K.Sort.trending.rawValue : q.sort.rawValue,
            "gears": q.gears.isEmpty ? nil : q.gears.map(\.rawValue).sorted().joined(separator: "_"),
            "format": "nam",
            "architecture": q.architecture.rawValue,
            "calibrated": q.calibratedOnly ? "true" : nil,
            "page": String(q.page),
            "page_size": "25",
        ])
    }

    enum Library: String { case favorited, downloaded }

    func library(_ which: Library, page: Int) async throws -> T3K.Page<T3K.Tone> {
        try await get("tones/\(which.rawValue)", ["page": String(page), "page_size": "50"])
    }

    func tone(id: Int, architecture: T3K.Architecture) async throws -> T3K.Tone {
        try await get("tones/\(id)", ["architecture": architecture.rawValue])
    }

    func models(toneID: Int, architecture: T3K.Architecture) async throws -> [T3K.Model] {
        let page: T3K.Page<T3K.Model> = try await get("models", ["tone_id": String(toneID), "page_size": "300",
                                                                 "architecture": architecture.rawValue])
        return page.data
    }

    func setFavorite(_ on: Bool, toneID: Int) async throws {
        _ = try await send(Self.api.appendingPathComponent("tones/\(toneID)/favorite"), method: on ? "PUT" : "DELETE")
    }

    /// Downloads a model only when the user asks for it (API terms: no catalog caching).
    func download(_ model: T3K.Model, to dir: URL) async throws -> URL {
        guard let url = URL(string: model.modelURL) else { throw ClientError.http(0, "invalid model URL") }
        let data = try await send(url)
        let ext = url.pathExtension.isEmpty ? "nam" : url.pathExtension
        var base = model.name.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.isEmpty { base = "model" }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("\(model.toneID.map { "\($0)-" } ?? "")\(model.id)-\(base).\(ext)")
        try data.write(to: dst, options: .atomic)
        return dst
    }

    func image(_ url: URL) async -> NSImage? {
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return NSImage(data: data)
    }

    // MARK: Helpers

    private static func randomURLSafe(bytes n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URL
    }
}

extension Tone3000Client: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow() }
    }
}

extension Data {
    fileprivate var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// One generic-password item holding the TONE3000 tokens.
private enum Keychain {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "it.zeroSal.BringToNano.tone3000",
        kSecAttrAccount as String: "oauth",
    ]

    static func load() -> Data? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static func save(_ data: Data) {
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = base
            q[kSecValueData as String] = data
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    static func delete() {
        SecItemDelete(base as CFDictionary)
    }
}
