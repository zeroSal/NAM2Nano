import Accelerate
import Foundation

/// Offline DSP helpers (never used on a real-time thread).
enum SignalMath {

    static let sampleRate = 48_000.0

    // MARK: Levels

    static func db(_ linear: Double) -> Double { linear > 1e-12 ? 20 * log10(linear) : -240 }

    static func rms(_ x: UnsafeBufferPointer<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        var r: Float = 0
        vDSP_rmsqv(x.baseAddress!, 1, &r, vDSP_Length(x.count))
        return Double(r)
    }

    static func peak(_ x: UnsafeBufferPointer<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        var p: Float = 0
        vDSP_maxmgv(x.baseAddress!, 1, &p, vDSP_Length(x.count))
        return Double(p)
    }

    static func rms(_ x: [Float], _ range: Range<Int>) -> Double {
        let r = range.clamped(to: 0..<x.count)
        return x.withUnsafeBufferPointer { rms(UnsafeBufferPointer(rebasing: $0[r])) }
    }

    static func peak(_ x: [Float], _ range: Range<Int>? = nil) -> Double {
        let r = (range ?? 0..<x.count).clamped(to: 0..<x.count)
        return x.withUnsafeBufferPointer { peak(UnsafeBufferPointer(rebasing: $0[r])) }
    }

    /// First index whose magnitude exceeds `threshold` (linear), searching from `from`.
    static func firstCrossing(_ x: UnsafeBufferPointer<Float>, threshold: Float, from: Int = 0) -> Int? {
        var i = max(0, from)
        while i < x.count {
            if abs(x[i]) > threshold { return i }
            i += 1
        }
        return nil
    }

    // MARK: FFT

    /// Real FFT of size 2^log2n (unpacked spectrum, bins 0...n/2, true DFT scaling).
    final class RealFFT {
        let log2n: vDSP_Length
        let n: Int
        private let setup: FFTSetup

        init?(log2n: Int) {
            guard let s = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else { return nil }
            self.log2n = vDSP_Length(log2n)
            self.n = 1 << log2n
            self.setup = s
        }

        deinit { vDSP_destroy_fftsetup(setup) }

        static func sizeLog2(atLeast count: Int) -> Int {
            var l = 1
            while (1 << l) < count { l += 1 }
            return l
        }

        /// Returns (re, im) with n/2+1 bins.
        func forward(_ x: [Float]) -> (re: [Float], im: [Float]) {
            let half = n / 2
            var input = [Float](repeating: 0, count: n)
            input.withUnsafeMutableBufferPointer { dst in
                x.withUnsafeBufferPointer { src in
                    let c = min(src.count, n)
                    if c > 0 { dst.baseAddress!.update(from: src.baseAddress!, count: c) }
                }
            }
            var re = [Float](repeating: 0, count: half)
            var im = [Float](repeating: 0, count: half)
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    input.withUnsafeBufferPointer { ib in
                        ib.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }
            var outRe = [Float](repeating: 0, count: half + 1)
            var outIm = [Float](repeating: 0, count: half + 1)
            outRe[0] = re[0] * 0.5
            outRe[half] = im[0] * 0.5
            for k in 1..<half {
                outRe[k] = re[k] * 0.5
                outIm[k] = im[k] * 0.5
            }
            return (outRe, outIm)
        }

        /// Inverse of `forward` (expects n/2+1 bins), returns n real samples.
        func inverse(re: [Float], im: [Float]) -> [Float] {
            let half = n / 2
            var pr = [Float](repeating: 0, count: half)
            var pi = [Float](repeating: 0, count: half)
            pr[0] = re[0]
            pi[0] = re[half]
            for k in 1..<half {
                pr[k] = re[k]
                pi[k] = im[k]
            }
            var out = [Float](repeating: 0, count: n)
            pr.withUnsafeMutableBufferPointer { rp in
                pi.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                    out.withUnsafeMutableBufferPointer { ob in
                        ob.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half))
                        }
                    }
                }
            }
            var scale = 1 / Float(n)
            vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(n))
            return out
        }
    }

    // MARK: Filtering

    /// Zero-phase filtering with a real magnitude response `gain(frequencyHz)`.
    /// The signal is padded on both sides so the (non-causal) impulse response does not wrap.
    static func zeroPhaseFilter(_ x: [Float], padSeconds: Double = 0.5, gain: (Double) -> Double) -> [Float] {
        let pad = Int(padSeconds * sampleRate)
        let total = x.count + 2 * pad
        guard let fft = RealFFT(log2n: RealFFT.sizeLog2(atLeast: total)) else { return x }
        var padded = [Float](repeating: 0, count: pad)
        padded.append(contentsOf: x)
        var (re, im) = fft.forward(padded)
        let df = sampleRate / Double(fft.n)
        for k in 0..<re.count {
            let g = Float(gain(Double(k) * df))
            re[k] *= g
            im[k] *= g
        }
        let y = fft.inverse(re: re, im: im)
        return Array(y[pad..<(pad + x.count)])
    }

    /// Removes DC with a 2nd-order-ish zero-phase high-pass at `cutoff` Hz.
    static func removeDC(_ x: [Float], cutoff: Double = 8) -> [Float] {
        zeroPhaseFilter(x) { f in
            let r = f / cutoff
            return (r * r) / (1 + r * r)
        }
    }

    // MARK: Transfer function

    /// Log-spaced frequency grid (1/6 octave) from 20 Hz to 20 kHz.
    static let responseGrid: [Double] = {
        var f: [Double] = []
        var x = 20.0
        while x <= 20_000 * 1.001 {
            f.append(x)
            x *= pow(2, 1.0 / 6)
        }
        return f
    }()

    /// Magnitude response (dB, normalised to 0 dB at 1 kHz) of `recorded` vs `played`,
    /// 1/6-octave smoothed, sampled on `responseGrid`.
    static func smoothedResponse(recorded: [Float], played: [Float]) -> [Double] {
        let count = max(recorded.count, played.count)
        guard let fft = RealFFT(log2n: RealFFT.sizeLog2(atLeast: 2 * count)) else { return [] }
        let r = fft.forward(recorded)
        let p = fft.forward(played)
        let df = sampleRate / Double(fft.n)
        var mag = [Double](repeating: 0, count: r.re.count)
        for k in 0..<mag.count {
            let pr = Double(p.re[k]), pi = Double(p.im[k])
            let den = pr * pr + pi * pi
            if den < 1e-20 { continue }
            let rr = Double(r.re[k]), ri = Double(r.im[k])
            mag[k] = sqrt((rr * rr + ri * ri) / den)
        }
        func band(_ f: Double) -> Double {
            let lo = max(1, Int(f * pow(2, -1.0 / 12) / df))
            let hi = min(mag.count - 1, Int(f * pow(2, 1.0 / 12) / df) + 1)
            guard hi >= lo else { return mag[min(mag.count - 1, lo)] }
            var s = 0.0
            for k in lo...hi { s += mag[k] }
            return s / Double(hi - lo + 1)
        }
        let ref = band(1000)
        return responseGrid.map { db(band($0) / max(ref, 1e-12)) }
    }

    /// Linear interpolation of a response defined on `responseGrid` (in log frequency).
    static func interpolateResponse(_ dB: [Double], at f: Double) -> Double {
        let grid = responseGrid
        guard dB.count == grid.count, !grid.isEmpty else { return 0 }
        if f <= grid[0] { return dB[0] }
        if f >= grid[grid.count - 1] { return dB[dB.count - 1] }
        let lf = log(f)
        var i = 0
        while i + 1 < grid.count, grid[i + 1] < f { i += 1 }
        let a = log(grid[i]), b = log(grid[i + 1])
        let t = (lf - a) / (b - a)
        return dB[i] + t * (dB[i + 1] - dB[i])
    }

    // MARK: Alignment

    /// Cross-correlation search: finds `lag` in −maxLag...maxLag maximising |Σ a[center+lag+k]·b[k]|.
    /// `a` must cover [center − maxLag, center + maxLag + b.count). Returns (lag, normalised correlation).
    static func bestLag(a: UnsafeBufferPointer<Float>, center: Int, b: UnsafeBufferPointer<Float>, maxLag: Int) -> (lag: Int, ncc: Double)? {
        let start = center - maxLag
        let span = b.count + 2 * maxLag
        guard start >= 0, start + span <= a.count, b.count > 0 else { return nil }
        let lags = 2 * maxLag + 1
        var result = [Float](repeating: 0, count: lags)
        vDSP_conv(a.baseAddress! + start, 1, b.baseAddress!, 1, &result, 1, vDSP_Length(lags), vDSP_Length(b.count))
        var best = 0
        var bestVal: Float = 0
        for i in 0..<lags where abs(result[i]) > bestVal {
            bestVal = abs(result[i])
            best = i
        }
        var eb: Float = 0, ea: Float = 0
        vDSP_svesq(b.baseAddress!, 1, &eb, vDSP_Length(b.count))
        vDSP_svesq(a.baseAddress! + start + best, 1, &ea, vDSP_Length(b.count))
        let ncc = Double(result[best]) / max(1e-20, sqrt(Double(ea) * Double(eb)))
        return (best - maxLag, ncc)
    }

    /// Finds where `pattern` best matches inside `signal` (FFT cross-correlation).
    /// Returns the start index in `signal` and the normalised correlation there.
    static func locate(_ pattern: [Float], in signal: [Float]) -> (index: Int, ncc: Double)? {
        guard !pattern.isEmpty, signal.count >= pattern.count,
              let fft = RealFFT(log2n: RealFFT.sizeLog2(atLeast: signal.count + pattern.count)) else { return nil }
        let s = fft.forward(signal)
        let p = fft.forward(pattern)
        var re = [Float](repeating: 0, count: s.re.count)
        var im = [Float](repeating: 0, count: s.re.count)
        for k in 0..<re.count {
            // S · conj(P)
            re[k] = s.re[k] * p.re[k] + s.im[k] * p.im[k]
            im[k] = s.im[k] * p.re[k] - s.re[k] * p.im[k]
        }
        let c = fft.inverse(re: re, im: im)
        let valid = signal.count - pattern.count + 1
        var best = 0
        var bestVal: Float = 0
        for i in 0..<valid where abs(c[i]) > bestVal {
            bestVal = abs(c[i])
            best = i
        }
        var ep: Float = 0, es: Float = 0
        vDSP_svesq(pattern, 1, &ep, vDSP_Length(pattern.count))
        signal.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + best, 1, &es, vDSP_Length(pattern.count)) }
        return (best, Double(c[best]) / max(1e-20, sqrt(Double(ep) * Double(es))))
    }

    /// Frequency error (ppm) of a sine of nominal frequency `f` (phase slope of block-wise demodulation).
    static func sineFrequencyErrorPPM(_ x: [Float], nominal f: Double) -> Double? {
        let block = 2400
        guard x.count > block * 8 else { return nil }
        var phases: [Double] = []
        var k = 0
        while k + block <= x.count {
            var re = 0.0, im = 0.0
            for i in k..<(k + block) {
                let w = 2 * Double.pi * f * Double(i) / sampleRate
                re += Double(x[i]) * cos(w)
                im -= Double(x[i]) * sin(w)
            }
            phases.append(atan2(im, re))
            k += block
        }
        // unwrap
        for i in 1..<phases.count {
            var d = phases[i] - phases[i - 1]
            while d > Double.pi { d -= 2 * Double.pi }
            while d < -Double.pi { d += 2 * Double.pi }
            phases[i] = phases[i - 1] + d
        }
        let n = Double(phases.count)
        let ts = (0..<phases.count).map { Double($0 * block) / sampleRate }
        let mt = ts.reduce(0, +) / n, mp = phases.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for i in 0..<phases.count {
            num += (ts[i] - mt) * (phases[i] - mp)
            den += (ts[i] - mt) * (ts[i] - mt)
        }
        guard den > 0 else { return nil }
        let df = (num / den) / (2 * Double.pi)
        return df / f * 1e6
    }

    // MARK: Files

    static func writeWav(_ samples: [Float], to url: URL) throws {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + samples.count * 4)); d.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(3); u16(1); u32(48_000); u32(48_000 * 4); u16(4); u16(32)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(samples.count * 4))
        samples.withUnsafeBytes { d.append(contentsOf: $0) }
        try d.write(to: url, options: .atomic)
    }
}
