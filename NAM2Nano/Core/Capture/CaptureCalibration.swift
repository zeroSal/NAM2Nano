import Foundation

/// How the Mac output is wired to CAPTURE IN (mirrors `CLDriveMode`).
enum OutputDriveMode: Int, Codable, CaseIterable, Identifiable {
    case left = 0, right = 1, mono = 2, balanced = 3

    var id: Int { rawValue }
    var clMode: CLDriveMode { CLDriveMode(rawValue: UInt32(rawValue)) }

    var title: String {
        switch self {
        case .left: return "Left channel (TRS→TS cable)"
        case .right: return "Right channel"
        case .mono: return "Same signal on L and R"
        case .balanced: return "Balanced: L = +x, R = −x (TRS→XLR)"
        }
    }

    var shortTitle: String {
        switch self {
        case .left: return "L"
        case .right: return "R"
        case .mono: return "L+R"
        case .balanced: return "L−R (balanced)"
        }
    }
}

/// The Nano's own capture stimulus, recorded once through OUT 2R → CAPTURE IN (USB In 2).
///
/// The firmware plays the same ~49.6 s signal on every capture; USB In 3 drops to digital zero
/// `edgeToOnset` frames before it starts, which is the sync marker used during real captures.
struct StimulusReference: Codable, Equatable {
    var frames: Int
    /// Index (in the stored samples) of the stimulus onset: a short silent pre-roll precedes it.
    var onsetIndex: Int
    /// Frames from the In 3 mute edge to the onset seen on USB In 2 (≈ 3390).
    var edgeToOnset: Int
    /// Index where the Nano muted CAPTURE IN at the end of its stimulus (nil for older recordings).
    var endIndex: Int?
    var peakDB: Double
    var outputLevelRaw: Int
    var recordedAt: Date
    var firmware: String?
}

/// Measured path from the Mac output to the Nano's CAPTURE IN (as seen on USB In 2, pre CAPTURE IN gain).
struct OutputPathCalibration: Codable, Equatable {
    var deviceUID: String
    var deviceName: String
    var driveMode: OutputDriveMode
    /// Output device volume scalar used for the measurement (re-applied during captures).
    var volumeScalar: Float
    /// In2 level − played level for a 1 kHz tone (dB).
    var gainDB: Double
    /// Response normalised at 1 kHz on `SignalMath.responseGrid` (dB).
    var responseDB: [Double]
    /// Mac output clock vs Nano clock at measurement time (ppm, + = Mac faster). Informational:
    /// the capture tracks the drift live.
    var driftPPM: Double
    var noiseFloorDB: Double
    var measuredAt: Date
    /// Level per drive mode measured during the cable check (dB on In2 for the −20 dBFS tone).
    var modeLevelsDB: [Int: Double]
    /// Things the user should know about the cable (e.g. one leg missing).
    var notes: [String] = []
    /// The path inverts the signal (e.g. only the XLR cold pin is driven): the playback is flipped.
    var invertedPolarity = false
}

/// Persistence in ~/Library/Application Support/NAM2Nano.
enum CalibrationStore {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NAM2Nano", isDirectory: true)
    }

    private static var stimulusMeta: URL { directory.appendingPathComponent("stimulus.json") }
    private static var stimulusData: URL { directory.appendingPathComponent("stimulus.f32") }
    private static var outputMeta: URL { directory.appendingPathComponent("output-path.json") }
    static var diagnostics: URL { directory.appendingPathComponent("diagnostics", isDirectory: true) }

    private static func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: Stimulus

    static func loadStimulus() -> (StimulusReference, [Float])? {
        guard let meta = try? Data(contentsOf: stimulusMeta),
              let ref = try? decoder.decode(StimulusReference.self, from: meta),
              let raw = try? Data(contentsOf: stimulusData),
              raw.count == ref.frames * MemoryLayout<Float>.size else { return nil }
        let samples = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return (ref, samples)
    }

    static func saveStimulus(_ ref: StimulusReference, samples: [Float]) throws {
        try ensureDirectory()
        try samples.withUnsafeBytes { try Data($0).write(to: stimulusData, options: .atomic) }
        try encoder.encode(ref).write(to: stimulusMeta, options: .atomic)
    }

    static func deleteStimulus() {
        try? FileManager.default.removeItem(at: stimulusMeta)
        try? FileManager.default.removeItem(at: stimulusData)
    }

    // MARK: Output path

    static func loadOutputPath() -> OutputPathCalibration? {
        guard let data = try? Data(contentsOf: outputMeta) else { return nil }
        return try? decoder.decode(OutputPathCalibration.self, from: data)
    }

    static func saveOutputPath(_ cal: OutputPathCalibration) throws {
        try ensureDirectory()
        try encoder.encode(cal).write(to: outputMeta, options: .atomic)
    }

    static func deleteOutputPath() { try? FileManager.default.removeItem(at: outputMeta) }

    // MARK: Diagnostics

    /// Keeps the last recordings (USB In 2) for troubleshooting.
    static func saveDiagnostic(_ samples: [Float], name: String) {
        do {
            try FileManager.default.createDirectory(at: diagnostics, withIntermediateDirectories: true)
            try SignalMath.writeWav(samples, to: diagnostics.appendingPathComponent(name + ".wav"))
        } catch {
            NSLog("NAM2Nano: diagnostic \(name) not saved: \(error)")
        }
    }
}
