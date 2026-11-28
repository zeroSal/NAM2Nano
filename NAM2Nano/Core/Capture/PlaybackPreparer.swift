import Accelerate
import Foundation

/// Digital input gain derived from the `.nam` metadata (step 4).
///
/// The recorded stimulus is in CAPTURE IN dBFS (gain 0); `stimulusReferenceDBu` says which
/// level in dBu that 0 dBFS corresponds to, so a model calibrated with `input_level_dbu` sees
/// the stimulus at the level a real amp would get.
struct GainStaging: Equatable {
    var inputTrimDB: Double
    var notes: [String]

    @MainActor
    static func compute(for model: NAMModelInfo, settings: AppSettings) -> GainStaging {
        var notes: [String] = []
        var inputTrim = 0.0
        if settings.applyInputCalibration, let modelIn = model.inputLevelDBu {
            inputTrim = max(-24, min(24, settings.stimulusReferenceDBu - modelIn))
            notes.append(String(format: "Input: model captured with 0 dBFS = %.1f dBu, Nano capture signal reference %.1f dBu → %+.1f dB.",
                                modelIn, settings.stimulusReferenceDBu, inputTrim))
        } else if model.inputLevelDBu == nil {
            notes.append("Input: the file has no input_level_dbu, the Nano's capture signal is fed at its recorded level.")
        }
        notes.append("Output: the rendered signal is normalised to −1 dBFS and the CAPTURE IN gain is set over Bluetooth so the Nano sees peaks around \(Int(settings.captureInTargetPeakDB)) dBFS.")
        return GainStaging(inputTrimDB: inputTrim, notes: notes)
    }
}

/// Offline render of the stored capture signal through the model, compensated for the Mac → CAPTURE IN path.
/// The capture itself runs live (`RealtimeCaptureLoop`); this render fixes the levels the loop uses
/// (`outputScale`, CAPTURE IN gain) and is the reference for the loop-latency measurement.
struct PreparedPlayback {
    var samples: [Float]
    var modelURL: URL
    var calibrationDate: Date
    var stimulusDate: Date
    var inputTrimDB: Double
    var modelSampleRate: Double
    var resampling: Bool
    /// Peak of `samples` (dBFS) and expected peak on USB In 2 (pre CAPTURE IN gain).
    var peakDB: Double
    var expectedCaptureInPeakDB: Double
    var captureInRaw: Int
    var captureInDB: Double
    var warnings: [String]
    /// Linear factor applied after the path EQ (normalisation, polarity, digital attenuation): the real-time
    /// capture loop applies the same factor to the live NAM output (engine output gain −24 dB, as offline).
    var outputScale: Float = 1

    func isValid(stimulus: StimulusReference?, calibration: OutputPathCalibration?) -> Bool {
        stimulus?.recordedAt == stimulusDate && calibration?.measuredAt == calibrationDate
    }
}

enum PlaybackPreparer {

    /// CAPTURE IN slider mapping inverse (see `NanoCommand.captureInDB`).
    static func captureInRaw(forDB db: Double) -> Int {
        guard db > 0 else { return 0 }
        return max(0, min(255, Int((255 * pow(min(db, 24) / 24, 0.9)).rounded())))
    }

    /// Heavy work: run off the main actor.
    static func prepare(modelURL: URL, stimulus: [Float], stimulusRef: StimulusReference,
                        calibration: OutputPathCalibration, inputTrimDB: Double,
                        targetPeakDB: Double) throws -> PreparedPlayback {
        var warnings: [String] = []
        let input = stimulus.withUnsafeBytes { Data($0) }
        var loadResult: NAMModelLoadResult?
        let rendered = try NAMOfflineRenderer.renderModel(atPath: modelURL.path, input: input,
                                                          inputGainDB: Float(inputTrimDB), outputGainDB: renderOutputGainDB,
                                                          loadResult: &loadResult)
        var y = rendered.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }

        // DC/bias of the model and anything before the stimulus onset.
        y = SignalMath.removeDC(y)
        let fadeEnd = max(0, stimulusRef.onsetIndex - 40)
        for i in 0..<min(fadeEnd, y.count) { y[i] = 0 }

        // Inverse of the measured path response (±12 dB), zero phase.
        let response = calibration.responseDB
        y = SignalMath.zeroPhaseFilter(y) { f in
            let measured = SignalMath.interpolateResponse(response, at: max(f, 1))
            return pow(10, max(-12, min(12, -measured)) / 20)
        }

        let peak = SignalMath.peak(y)
        guard peak > 1e-6 else { throw CalibrationError.message("The model produced silence for the capture signal.") }
        var scale = pow(10, -1.0 / 20) / peak * (calibration.invertedPolarity ? -1 : 1)
        var peakDB = -1.0
        var expected = peakDB + calibration.gainDB
        var neededGain = targetPeakDB - expected
        if neededGain < 0 {
            // Path too hot even at 0 dB CAPTURE IN gain: attenuate digitally.
            scale *= pow(10, neededGain / 20)
            peakDB += neededGain
            expected += neededGain
            neededGain = 0
        }
        if neededGain > 24 {
            warnings.append(String(format: "The Mac output is weak: even at +24 dB CAPTURE IN gain the Nano will see peaks around %.0f dBFS. Raise the output volume or use a different cable.", expected + 24))
            neededGain = 24
        }
        var s = Float(scale)
        let count = y.count
        y.withUnsafeMutableBufferPointer { b in vDSPScale(b.baseAddress!, count, &s) }
        let raw = captureInRaw(forDB: neededGain)
        let rawDB = NanoCommand.captureInDB(raw: raw)

        return PreparedPlayback(samples: y, modelURL: modelURL, calibrationDate: calibration.measuredAt,
                                stimulusDate: stimulusRef.recordedAt, inputTrimDB: inputTrimDB,
                                modelSampleRate: loadResult?.modelSampleRate ?? 48_000,
                                resampling: loadResult?.resampling ?? false,
                                peakDB: peakDB, expectedCaptureInPeakDB: expected, captureInRaw: raw, captureInDB: rawDB,
                                warnings: warnings, outputScale: s)
    }

    /// Engine output gain used by the offline render; the real-time loop must use the same.
    static let renderOutputGainDB: Float = -24

    /// Linear-phase FIR (latency `taps/2` samples) with the same magnitude as the offline zero-phase path EQ:
    /// inverse of the measured Mac output → CAPTURE IN response, limited to ±12 dB.
    static func pathEQFIR(calibration: OutputPathCalibration, taps n: Int = 1024) -> [Float] {
        let response = calibration.responseDB
        let half = n / 2
        let fs = SignalMath.sampleRate
        let gains: [Double] = (0...half).map { k in
            let f = max(Double(k) * fs / Double(n), 1)
            let measured = SignalMath.interpolateResponse(response, at: f)
            return pow(10, max(-12, min(12, -measured)) / 20)
        }
        var h = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i - half)
            var acc = gains[0] + gains[half] * cos(Double.pi * t)
            for k in 1..<half { acc += 2 * gains[k] * cos(2 * Double.pi * Double(k) * t / Double(n)) }
            // Blackman window
            let w = 0.42 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1)) + 0.08 * cos(4 * Double.pi * Double(i) / Double(n - 1))
            h[i] = Float(acc / Double(n) * w)
        }
        return h
    }
}

private func vDSPScale(_ p: UnsafeMutablePointer<Float>, _ n: Int, _ s: inout Float) {
    vDSP_vsmul(p, 1, &s, p, 1, vDSP_Length(n))
}
