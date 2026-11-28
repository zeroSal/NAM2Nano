import Foundation
import Observation

/// User-tunable settings (persisted in UserDefaults). Channel numbers are 1-based as shown in
/// Audio MIDI Setup; defaults verified on a Nano Cortex with firmware 2.3.0.
@MainActor
@Observable
final class AppSettings {

    private enum Key {
        static let outputDeviceUID = "outputDeviceUID"
        static let outputVolume = "outputVolume"
        static let captureInChannel = "captureInChannel"
        static let markerChannel = "markerChannel"
        static let bufferFrames = "bufferFrames"
        static let stimulusReferenceDBu = "stimulusReferenceDBu"
        static let applyInputCalibration = "applyInputCalibration"
        static let captureInTargetPeakDB = "captureInTargetPeakDB"
        static let autoRetryLevel = "autoRetryLevel"
    }

    private let defaults: UserDefaults

    /// Mac output wired to CAPTURE IN ("" = built-in headphone jack).
    var outputDeviceUID: String { didSet { defaults.set(outputDeviceUID, forKey: Key.outputDeviceUID) } }
    /// Output device volume during calibration/capture (0...1). Full scale gives the best signal-to-noise ratio.
    var outputVolume: Double { didSet { defaults.set(outputVolume, forKey: Key.outputVolume) } }
    /// USB input carrying CAPTURE IN (pre gain). Firmware 2.3.0: In 2.
    var captureInChannel: Int { didSet { defaults.set(captureInChannel, forKey: Key.captureInChannel) } }
    /// USB input that drops to digital zero when the capture stimulus starts. Firmware 2.3.0: In 3.
    var markerChannel: Int { didSet { defaults.set(markerChannel, forKey: Key.markerChannel) } }
    var bufferFrames: Int { didSet { defaults.set(bufferFrames, forKey: Key.bufferFrames) } }
    /// dBu corresponding to 0 dBFS of the recorded capture signal (CAPTURE IN, max input +10 dBu).
    var stimulusReferenceDBu: Double { didSet { defaults.set(stimulusReferenceDBu, forKey: Key.stimulusReferenceDBu) } }
    var applyInputCalibration: Bool { didSet { defaults.set(applyInputCalibration, forKey: Key.applyInputCalibration) } }
    /// Peak level the Nano should see after its CAPTURE IN gain (peaks near 0 dBFS are reported "too hot").
    var captureInTargetPeakDB: Double { didSet { defaults.set(captureInTargetPeakDB, forKey: Key.captureInTargetPeakDB) } }
    /// If the Nano reports a too hot / too low signal, adjust the CAPTURE IN gain and retry automatically.
    var autoRetryLevel: Bool { didSet { defaults.set(autoRetryLevel, forKey: Key.autoRetryLevel) } }

    static let bufferChoices = [64, 128, 256, 512, 1024]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.outputDeviceUID: "",
            Key.outputVolume: 1.0,
            Key.captureInChannel: 2,
            Key.markerChannel: 3,
            Key.bufferFrames: 256,
            Key.stimulusReferenceDBu: 10.0,
            Key.applyInputCalibration: true,
            Key.captureInTargetPeakDB: -6.0,
            Key.autoRetryLevel: true,
        ])
        outputDeviceUID = defaults.string(forKey: Key.outputDeviceUID) ?? ""
        outputVolume = defaults.double(forKey: Key.outputVolume)
        captureInChannel = defaults.integer(forKey: Key.captureInChannel)
        markerChannel = defaults.integer(forKey: Key.markerChannel)
        bufferFrames = defaults.integer(forKey: Key.bufferFrames)
        stimulusReferenceDBu = defaults.double(forKey: Key.stimulusReferenceDBu)
        applyInputCalibration = defaults.bool(forKey: Key.applyInputCalibration)
        captureInTargetPeakDB = defaults.double(forKey: Key.captureInTargetPeakDB)
        autoRetryLevel = defaults.bool(forKey: Key.autoRetryLevel)
    }

    func resetToDefaults() {
        outputDeviceUID = ""
        outputVolume = 1
        captureInChannel = 2
        markerChannel = 3
        bufferFrames = 256
        stimulusReferenceDBu = 10
        applyInputCalibration = true
        captureInTargetPeakDB = -6
        autoRetryLevel = true
    }
}
