// reamp_compare — compares the Nano's reamp recordings (automation `reamp`) with the NAM model rendered on the
// same DI, per reamp level: 1/3-octave spectral shape difference (Nano − NAM, each normalised to its own
// 1 kHz band) and ESR after alignment and best gain. NAM input = reamp_input.wav × level (In 1 is silent).
//
//   reamp_compare <model.nam> <dir with reamp_<g>_in1.wav / _in3.wav> <gain,gain,…> [nam_render path]
// Build: xcrun swiftc -O Tools/reamp_compare/main.swift -o Tools/reamp_compare/reamp_compare
import Accelerate
import Foundation

func readWav(_ path: String) -> [Float] {
    let d = try! Data(contentsOf: URL(fileURLWithPath: path))
    var i = 12
    var fmt = 0, bits = 0, ch = 1
    while i + 8 <= d.count {
        let id = String(data: d[i..<(i + 4)], encoding: .ascii)!
        let sz = Int(d[(i + 4)..<(i + 8)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        if id == "fmt " {
            fmt = Int(d[(i + 8)..<(i + 10)].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) })
            ch = Int(d[(i + 10)..<(i + 12)].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) })
            bits = Int(d[(i + 22)..<(i + 24)].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) })
        }
        if id == "data" {
            precondition(fmt == 3 && bits == 32, "float32 WAV expected: \(path)")
            let n = sz / 4 / ch
            return d[(i + 8)..<(i + 8 + sz)].withUnsafeBytes { raw in (0..<n).map { raw.loadUnaligned(fromByteOffset: $0 * 4 * ch, as: Float.self) } }
        }
        i += 8 + sz + (sz & 1)
    }
    fatalError("no data in \(path)")
}

func fftSize(_ n: Int) -> Int { var m = 1; while m < n { m <<= 1 }; return m }

/// Power spectrum (|X|²) of x, Hann-windowed segments of 8192 averaged.
func powerSpectrum(_ x: [Float]) -> [Double] {
    let n = 8192, log2n = vDSP_Length(13)
    let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    defer { vDSP_destroy_fftsetup(setup) }
    var win = [Float](repeating: 0, count: n)
    vDSP_hann_window(&win, vDSP_Length(n), Int32(vDSP_HANN_NORM))
    var acc = [Double](repeating: 0, count: n / 2)
    var segs = 0
    var start = 0
    while start + n <= x.count {
        var seg = [Float](repeating: 0, count: n)
        vDSP_vmul(Array(x[start..<(start + n)]), 1, win, 1, &seg, 1, vDSP_Length(n))
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                seg.withUnsafeBufferPointer { sp in
                    sp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }
        for k in 1..<(n / 2) { acc[k] += Double(re[k] * re[k] + im[k] * im[k]) }
        segs += 1
        start += n / 2
    }
    return acc.map { $0 / Double(max(1, segs)) }
}

let bands: [Double] = [63, 125, 250, 500, 1000, 2000, 4000, 8000, 12_800]
func bandDB(_ p: [Double]) -> [Double] {
    let df = 48_000.0 / 8192
    return bands.map { fc in
        let lo = Int(fc / pow(2, 1.0 / 6) / df), hi = Int(fc * pow(2, 1.0 / 6) / df)
        let e = p[max(1, lo)...min(p.count - 1, max(lo + 1, hi))].reduce(0, +)
        return 10 * log10(max(e, 1e-30))
    }
}

/// Lag of b vs a (b[k] ≈ a[k − lag]) within ±maxLag, by direct correlation on a 2 s excerpt.
func lag(_ a: [Float], _ b: [Float], maxLag: Int) -> Int {
    let s = min(a.count, b.count) / 3, w = 96_000
    var best = 0, bestV: Float = 0
    var out = [Float](repeating: 0, count: 2 * maxLag + 1)
    // out[i] = Σ b[s − maxLag + i + k] · a[s + k]
    b.withUnsafeBufferPointer { bp in
        a.withUnsafeBufferPointer { ap in
            vDSP_conv(bp.baseAddress! + s - maxLag, 1, ap.baseAddress! + s, 1, &out, 1, vDSP_Length(2 * maxLag + 1), vDSP_Length(w))
        }
    }
    for (i, v) in out.enumerated() where abs(v) > bestV { bestV = abs(v); best = i }
    return best - maxLag
}

let args = CommandLine.arguments
guard args.count >= 4 else { print("usage: reamp_compare model.nam dir gains [nam_render]"); exit(1) }
let model = args[1], dir = args[2]
let gains = args[3].split(separator: ",").map(String.init)
let renderer = args.count > 4 ? args[4] : URL(fileURLWithPath: args[0]).deletingLastPathComponent().appendingPathComponent("../nam_render/build/nam_render").path
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("reamp_compare_\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

print("level | Nano rms  NAM rms |  ESR  | Nano−NAM shape (dB, each normalised at 1 kHz): " + bands.map { $0 >= 1000 ? String(format: "%.1fk", $0 / 1000) : String(Int($0)) }.joined(separator: " "))
for g in gains {
    let tag = String(format: "%+d", Int(g)!)
    // USB In 1 is silent during a reamp: the DI is the segment sent on USB Out 3, scaled by the level.
    let di = "\(dir)/reamp_input.wav", nanoPath = "\(dir)/reamp_\(tag)_in3.wav"
    let out = tmp.appendingPathComponent("nam_\(tag).wav").path
    let p = Process()
    p.executableURL = URL(fileURLWithPath: renderer)
    p.arguments = [model, di, out, g, "-12"]
    p.standardOutput = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
    var nam = readWav(out)
    let nano = readWav(nanoPath)
    let l = lag(nam, nano, maxLag: 4800)
    // align: nano[k] ≈ nam[k − l]
    let n = min(nano.count, nam.count) - abs(l) - 48_000
    let a0 = max(0, -l) + 24_000, b0 = max(0, l) + 24_000
    let namA = Array(nam[a0..<(a0 + n - 24_000)]), nanoA = Array(nano[b0..<(b0 + n - 24_000)])
    nam = []
    var sab: Float = 0, saa: Float = 0, sbb: Float = 0
    vDSP_dotpr(namA, 1, nanoA, 1, &sab, vDSP_Length(namA.count))
    vDSP_svesq(namA, 1, &saa, vDSP_Length(namA.count))
    vDSP_svesq(nanoA, 1, &sbb, vDSP_Length(nanoA.count))
    let k = sab / saa
    let esr = Double((sbb - 2 * k * sab + k * k * saa) / sbb)
    let rms = { (e: Float, c: Int) in 10 * log10(Double(e) / Double(c)) }
    let sn = bandDB(powerSpectrum(nanoA)), sm = bandDB(powerSpectrum(namA))
    let i1k = bands.firstIndex(of: 1000)!
    let diff = zip(sn, sm).map { ($0 - sn[i1k]) - ($1 - sm[i1k]) }
    print(String(format: "%5@ | %7.1f  %7.1f | %.3f | ", tag, rms(sbb, nanoA.count), rms(saa, namA.count), esr)
          + diff.map { String(format: "%+5.1f", $0) }.joined(separator: " ") + "   (lag \(l))")
}
