import Foundation

/// Capture diagnostics: with the OUT 2R → INPUT cable, USB In 1 carries the Nano's capture signal (the input
/// of the real-time loop). The analysis compares the In 1 recording with the stored capture signal in 1 s steps and
/// reports, per window, the offset of the Nano's timeline vs the reference (+ = the Nano is later), which shows
/// the random gap before the second half (`CaptureStats.part2OffsetSamples`).
struct In1Probe: Codable, Equatable {
    struct Window: Codable, Equatable {
        var t: Double          // seconds after the stimulus onset (reference timeline)
        var offset: Int        // samples, + = Nano later than the reference
        var ncc: Double
        var gainDB: Double     // In 1 level vs stimulus (as recorded on In 2 at stimulus time)
        var residualDB: Double // energy of In 1 − gain·stimulus vs In 1 (≈ how far from a clean copy)
    }

    var noiseDB: Double        // In 1 RMS before the marker edge
    var peakDB: Double         // In 1 peak during the stimulus
    var clipped: Int           // samples with |x| ≥ 0.995
    var windows: [Window]
    var part1Offset: Int?      // median offset, t ≤ 25 s
    var part2Offset: Int?      // median offset, t ≥ 31 s (level ramps)

    var carriesStimulus: Bool {
        let good = windows.filter { abs($0.ncc) > 0.8 }
        return good.count >= max(5, windows.count * 2 / 3)
    }

    static let windowLength = 8192
    static let maxLag = 4800 // 100 ms: covers the observed 0…86 ms gap

    /// `in1` and the In 2 recording share the start frame; `edgeIdx` is the marker edge in that recording.
    static func analyze(in1: [Float], stimulus: [Float], ref: StimulusReference, edgeIdx: Int) -> In1Probe {
        let sr = 48_000
        let pre = max(0, min(in1.count, edgeIdx))
        let noise = pre > 0 ? SignalMath.db(SignalMath.rms(in1, 0..<pre)) : -240
        let body = pre..<in1.count
        let peak = body.isEmpty ? -240 : SignalMath.db(SignalMath.peak(in1, body))
        let clipped = in1[body].reduce(0) { $0 + (abs($1) >= 0.995 ? 1 : 0) }

        var windows: [Window] = []
        let w = windowLength
        let total = Double(stimulus.count - ref.onsetIndex) / Double(sr)
        var t = 0.5
        while t + Double(w) / Double(sr) < total {
            defer { t += 1 }
            let j = ref.onsetIndex + Int(t * Double(sr))                // stimulus index
            let r = edgeIdx + ref.edgeToOnset + (j - ref.onsetIndex)    // expected In 1 index
            guard j - maxLag >= 0, j + w + maxLag <= stimulus.count, r >= 0, r + w <= in1.count else { continue }
            guard SignalMath.rms(stimulus, j..<(j + w)) > 3e-3 else { continue } // skip silence
            let found: (lag: Int, ncc: Double)? = stimulus.withUnsafeBufferPointer { a in
                in1.withUnsafeBufferPointer { b in
                    SignalMath.bestLag(a: a, center: j, b: UnsafeBufferPointer(rebasing: b[r..<(r + w)]), maxLag: maxLag)
                }
            }
            guard let found else { continue }
            let s0 = j + found.lag
            var sx = 0.0, ss = 0.0, xx = 0.0
            for k in 0..<w {
                let s = Double(stimulus[s0 + k]), x = Double(in1[r + k])
                sx += s * x; ss += s * s; xx += x * x
            }
            let g = ss > 0 ? sx / ss : 0
            let res = max(0, xx - 2 * g * sx + g * g * ss)
            windows.append(Window(t: t, offset: -found.lag, ncc: found.ncc,
                                  gainDB: SignalMath.db(abs(g)),
                                  residualDB: xx > 0 ? 10 * log10(max(1e-12, res / xx)) : 0))
        }

        func median(_ ws: [Window]) -> Int? {
            let v = ws.filter { abs($0.ncc) > 0.8 }.map(\.offset).sorted()
            return v.isEmpty ? nil : v[v.count / 2]
        }
        return In1Probe(noiseDB: noise, peakDB: peak, clipped: clipped, windows: windows,
                        part1Offset: median(windows.filter { $0.t <= 25 }),
                        part2Offset: median(windows.filter { $0.t >= 31 }))
    }

    var summary: String {
        String(format: "In1: noise %.1f dB, peak %.1f dB, clipped %d, stimulus %@, offset part1 %@ part2 %@ (samples, + = Nano later)",
               noiseDB, peakDB, clipped, carriesStimulus ? "YES" : "NO",
               part1Offset.map(String.init) ?? "-", part2Offset.map(String.init) ?? "-")
    }

    var table: [String] {
        windows.map { String(format: "  t=%4.1f off %+5d ncc %.3f gain %+.1f dB resid %.1f dB", $0.t, $0.offset, $0.ncc, $0.gainDB, $0.residualDB) }
    }
}
