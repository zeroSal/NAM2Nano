// BringToNano app icon generator — flat white neural network glyph on a graphite macOS squircle.
//
// A minimal 1 -> 3 -> 1 neural network, drawn in white.
//
// Usage:
//     xcrun swift Tools/generate_icon.swift [output_dir]
// Default output: BringToNano/Resources/Assets.xcassets/AppIcon.appiconset
// No dependencies (CoreGraphics + ImageIO).
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let base: CGFloat = 1024
let bgTop = CGColor(srgbRed: 48 / 255, green: 51 / 255, blue: 58 / 255, alpha: 1)
let bgBottom = CGColor(srgbRed: 20 / 255, green: 21 / 255, blue: 25 / 255, alpha: 1)
let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

// Network geometry (1024 grid, y down)
let xIn: CGFloat = 278, xHid: CGFloat = 512, xOut: CGFloat = 746
let ySpread: CGFloat = 228
let lineW: CGFloat = 26
let rIn: CGFloat = 52, rHid: CGFloat = 46, rOut: CGFloat = 52

func squircle(cx: CGFloat, cy: CGFloat, half: CGFloat, n: CGFloat = 5, steps: Int = 720) -> CGPath {
    let p = CGMutablePath()
    for i in 0..<steps {
        let a = 2 * CGFloat.pi * CGFloat(i) / CGFloat(steps)
        let c = cos(a), s = sin(a)
        let x = cx + half * copysign(pow(abs(c), 2 / n), c)
        let y = cy + half * copysign(pow(abs(s), 2 / n), s)
        i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
    }
    p.closeSubpath()
    return p
}

func render(size: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(size) / base
    // Work in the 1024 grid with y pointing down.
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: k, y: -k)
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)

    let shape = squircle(cx: 512, cy: 512, half: 412)

    // Soft drop shadow (Apple icon grid style)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 28 * k, color: CGColor(gray: 0, alpha: 0.4))
    ctx.addPath(shape)
    ctx.setFillColor(bgBottom)
    ctx.fillPath()
    ctx.restoreGState()

    // Background: the graphite squircle (unchanged)
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [bgTop, bgBottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])

    // White network
    let a = CGPoint(x: xIn, y: 512)
    let hidden = [CGPoint(x: xHid, y: 512 - ySpread), CGPoint(x: xHid, y: 512), CGPoint(x: xHid, y: 512 + ySpread)]
    let z = CGPoint(x: xOut, y: 512)
    ctx.setStrokeColor(white)
    ctx.setFillColor(white)
    ctx.setLineWidth(lineW)
    ctx.setLineCap(.round)
    for h in hidden {
        ctx.move(to: a); ctx.addLine(to: h)
        ctx.move(to: h); ctx.addLine(to: z)
    }
    ctx.strokePath()
    let nodes: [(CGPoint, CGFloat)] = [(a, rIn)] + hidden.map { ($0, rHid) } + [(z, rOut)]
    for (p, r) in nodes {
        ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
    }
    ctx.restoreGState()
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "cannot write \(url.path)")
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let out = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : root.appendingPathComponent("BringToNano/Resources/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

writePNG(render(size: 1024), to: out.appendingPathComponent("icon_1024.png"))
let sizes: [(Int, Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
var images: [[String: String]] = []
for (pt, sc) in sizes {
    let name = "icon_\(pt)x\(pt)\(sc == 2 ? "@2x" : "").png"
    writePNG(render(size: pt * sc), to: out.appendingPathComponent(name))
    images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(sc)x", "filename": name])
}
let json: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    .write(to: out.appendingPathComponent("Contents.json"))
print("Icon written to", out.path)
