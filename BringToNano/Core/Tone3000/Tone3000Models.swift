import Foundation

/// TONE3000 API v1 types (https://www.tone3000.com/api). Optional wherever the API may send null or omit a field.
enum T3K {

    struct User: Decodable, Hashable, Sendable {
        var id: Int
        var username: String
        var displayName: String?
        var isVerified: Bool?
        var avatarURL: String?
        var url: String?

        /// `display_name` is only set for verified creators.
        var name: String { displayName?.isEmpty == false ? displayName! : username }

        enum CodingKeys: String, CodingKey {
            case id, username, url
            case displayName = "display_name", isVerified = "is_verified", avatarURL = "avatar_url"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexibleInt(.id) ?? 0
            username = c.flexibleString(.username) ?? ""
            displayName = c.flexibleString(.displayName)
            isVerified = c.lenient(.isVerified)
            avatarURL = c.flexibleString(.avatarURL)
            url = c.flexibleString(.url)
        }
    }

    /// Make / tag: `{id, name}` objects (a bare string is accepted too).
    struct Named: Decodable, Hashable, Sendable {
        var id: Int
        var name: String

        enum CodingKeys: String, CodingKey { case id, name }

        init(from decoder: Decoder) throws {
            if let s = try? decoder.singleValueContainer().decode(String.self) {
                id = 0
                name = s
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexibleInt(.id) ?? 0
            name = c.flexibleString(.name) ?? ""
        }
    }

    struct Tone: Decodable, Identifiable, Hashable, Sendable {
        var id: Int
        var user: User?
        var title: String
        var description: String?
        var gear: String?
        var images: [String]?
        var format: String?
        var license: String?
        var sizes: [String]?
        var makes: [Named]?
        var tags: [Named]?
        var modelsCount: Int?
        var a1ModelsCount: Int?
        var a2ModelsCount: Int?
        var downloadsCount: Int?
        var favoritesCount: Int?
        var isFavorite: Bool?
        var url: String?

        enum CodingKeys: String, CodingKey {
            case id, user, title, description, gear, images, format, license, sizes, makes, tags, url
            case modelsCount = "models_count", a1ModelsCount = "a1_models_count", a2ModelsCount = "a2_models_count"
            case downloadsCount = "downloads_count", favoritesCount = "favorites_count", isFavorite = "is_favorite"
        }

        /// Only `id` is required: one odd field must not hide the whole list.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard let id = c.flexibleInt(.id) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "tone without id")
            }
            self.id = id
            user = c.lenient(.user)
            title = c.flexibleString(.title) ?? "Untitled"
            description = c.flexibleString(.description)
            gear = c.flexibleString(.gear)
            images = c.lenient(.images)
            format = c.flexibleString(.format)
            license = c.flexibleString(.license)
            sizes = c.lenient(.sizes)
            makes = c.lenient(.makes)
            tags = c.lenient(.tags)
            modelsCount = c.flexibleInt(.modelsCount)
            a1ModelsCount = c.flexibleInt(.a1ModelsCount)
            a2ModelsCount = c.flexibleInt(.a2ModelsCount)
            downloadsCount = c.flexibleInt(.downloadsCount)
            favoritesCount = c.flexibleInt(.favoritesCount)
            isFavorite = c.lenient(.isFavorite)
            url = c.flexibleString(.url)
        }

        var gearKind: Gear? { gear.flatMap(Gear.init(rawValue:)) }
        var imageURL: URL? { images?.first.flatMap(URL.init(string:)) }
        var pageURL: URL? { url.flatMap(URL.init(string:)) }
        var makesText: String? {
            let names = (makes ?? []).map(\.name)
            return names.isEmpty ? nil : names.joined(separator: ", ")
        }
        var licenseLabel: String { License.label(license) }
    }

    struct Model: Decodable, Identifiable, Hashable, Sendable {
        var id: Int
        var name: String
        var modelURL: String
        var size: String?
        var toneID: Int?
        /// "1", "2", "custom"; nil for non-NAM files.
        var architectureVersion: String?

        enum CodingKeys: String, CodingKey {
            case id, name, size
            case modelURL = "model_url", toneID = "tone_id", architectureVersion = "architecture_version"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard let id = c.flexibleInt(.id), let url = c.flexibleString(.modelURL) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "model without id or model_url")
            }
            self.id = id
            modelURL = url
            name = c.flexibleString(.name) ?? "Model \(id)"
            size = c.flexibleString(.size)
            toneID = c.flexibleInt(.toneID)
            architectureVersion = c.flexibleString(.architectureVersion)
        }

        var architectureLabel: String? {
            switch architectureVersion {
            case "1": return "A1"
            case "2": return "A2"
            case "custom": return "Custom"
            default: return nil
            }
        }
    }

    struct Page<T: Decodable & Sendable>: Decodable, Sendable {
        var data: [T]
        var page: Int?
        var pageSize: Int?
        var total: Int?
        var totalPages: Int?

        enum CodingKeys: String, CodingKey {
            case data, page, total
            case pageSize = "page_size", totalPages = "total_pages"
        }

        /// Items that fail to decode are skipped.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            data = try c.decode([Lossy<T>].self, forKey: .data).compactMap(\.value)
            page = c.flexibleInt(.page)
            pageSize = c.flexibleInt(.pageSize)
            total = c.flexibleInt(.total)
            totalPages = c.flexibleInt(.totalPages)
        }
    }

    struct Lossy<T: Decodable>: Decodable {
        var value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    struct Session: Decodable, Sendable {
        var accessToken: String
        var refreshToken: String?
        var expiresIn: Double?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", expiresIn = "expires_in"
        }
    }

    enum Gear: String, CaseIterable, Identifiable, Sendable {
        case amp, ampCab = "amp-cab", pedal, outboard, fullRig = "full-rig"

        var id: String { rawValue }
        var label: String {
            switch self {
            case .amp: return "Amp"
            case .ampCab: return "Amp + Cab"
            case .pedal: return "Pedal"
            case .outboard: return "Outboard"
            case .fullRig: return "Full rig"
            }
        }
        /// A model of this gear needs a cab IR after it to sound like a guitar rig.
        var wantsCab: Bool { self == .amp || self == .pedal || self == .outboard }
    }

    enum Sort: String, CaseIterable, Identifiable, Sendable {
        case bestMatch = "best-match", trending, newest, downloads = "downloads-all-time"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .bestMatch: return "Best match"
            case .trending: return "Trending"
            case .newest: return "Newest"
            case .downloads: return "Most downloaded"
            }
        }
    }

    enum Architecture: String, CaseIterable, Identifiable, Sendable {
        case a2 = "2", a1 = "1"
        var id: String { rawValue }
        var label: String { self == .a2 ? "A2" : "A1 (classic)" }
    }

    enum License {
        static func label(_ raw: String?) -> String {
            switch raw {
            case "t3k": return "TONE3000 licence"
            case "cco": return "CC0"
            case let r?: return r.uppercased().replacingOccurrences(of: "CC-", with: "CC ")
            case nil: return "Licence not stated"
            }
        }
    }
}

extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ key: Key) -> T? { (try? decodeIfPresent(T.self, forKey: key)) ?? nil }

    /// Int from a number or a numeric string.
    func flexibleInt(_ key: Key) -> Int? {
        if let v: Int = lenient(key) { return v }
        if let d: Double = lenient(key) { return Int(d) }
        if let s: String = lenient(key) { return Int(s) }
        return nil
    }

    /// String from a string or a number.
    func flexibleString(_ key: Key) -> String? {
        if let v: String = lenient(key) { return v }
        if let i: Int = lenient(key) { return String(i) }
        if let d: Double = lenient(key) { return String(d) }
        return nil
    }
}
