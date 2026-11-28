import SwiftUI

/// Schematic, animated top view of the Nano Cortex (layout from the Neural DSP user manual 2.3.0: 14.4 × 10.3 cm;
/// rear jacks on the top edge, CAPTURE INPUT combo jack and BOOST switch on the right side).
struct NanoDiagramView: View {

    enum CableState: Equatable { case idle, testing, ok, failed }

    /// Which patch the cabling view shows.
    enum Patch: Equatable {
        /// Mac headphone jack → CAPTURE IN: the NAM-processed signal (output calibration, captures).
        case macOutput
        /// Captures and capture-signal recording: Mac headphone jack → CAPTURE IN plus the patch cable
        /// OUT 2R → INPUT that brings the Nano's capture signal to USB In 1.
        case captureLoop
    }

    enum Mode: Equatable {
        case usb(connected: Bool)
        case pairing(connected: Bool)
        case cabling(Patch, CableState)
    }

    let mode: Mode

    private enum Sym: Hashable { case laptop, hand }

    // MARK: Geometry (design space)

    private static let designSize = CGSize(width: 560, height: 400)
    /// 14.4 × 10.3 cm.
    private static let body = CGRect(x: 130, y: 130, width: 290, height: 207)

    private static func px(_ f: CGFloat) -> CGFloat { body.minX + f * body.width }
    private static func py(_ f: CGFloat) -> CGFloat { body.minY + f * body.height }

    /// Rear-edge connectors seen from above, left to right (fractions of the width, from the manual's rear view).
    private struct Jack { let name: String; let label: String; let f: CGFloat; let kind: Kind }
    private enum Kind { case quarterInch, mini, usb, dc, toggle }
    private static let rearJacks: [Jack] = [
        Jack(name: "DC", label: "9-12V", f: 0.13, kind: .dc),
        Jack(name: "USB-C", label: "USB-C", f: 0.205, kind: .usb),
        Jack(name: "HP", label: "HP", f: 0.278, kind: .mini),
        Jack(name: "EXP", label: "EXP/MIDI", f: 0.396, kind: .quarterInch),
        Jack(name: "GND", label: "GND", f: 0.494, kind: .toggle),
        Jack(name: "OUT 2R", label: "OUT 2R", f: 0.590, kind: .quarterInch),
        Jack(name: "OUT 1L", label: "OUT 1L", f: 0.727, kind: .quarterInch),
        Jack(name: "INPUT", label: "INPUT", f: 0.864, kind: .quarterInch),
    ]
    /// CAPTURE INPUT (XLR/TRS combo) on the right side, vertical span as fractions of the depth.
    private static let captureSpan: ClosedRange<CGFloat> = 0.46...0.69
    private static var captureIn: CGPoint { CGPoint(x: body.maxX + 9, y: py((captureSpan.lowerBound + captureSpan.upperBound) / 2)) }

    private static func jackPoint(_ name: String) -> CGPoint {
        let j = rearJacks.first { $0.name == name }!
        return CGPoint(x: px(j.f), y: body.minY - 9)
    }

    // Top panel
    private static let gain = CGPoint(x: px(0.12), y: py(0.165))
    private static let level = CGPoint(x: px(0.88), y: py(0.165))
    private static let buttons: [(name: String, p: CGPoint)] = [
        ("EXIT", CGPoint(x: px(0.32), y: py(0.165))),
        ("CAPTURE", CGPoint(x: px(0.50), y: py(0.165))),
        ("SAVE", CGPoint(x: px(0.68), y: py(0.165))),
    ]
    private static let toneKnobs: [(name: String, x: CGFloat)] = [("BASS", 0.23), ("MID", 0.41), ("TREBLE", 0.59), ("AMOUNT", 0.77)]
    private static let footswitches: [CGPoint] = [CGPoint(x: px(0.095), y: py(0.87)), CGPoint(x: px(0.905), y: py(0.87))]

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                var ctx = context
                let scale = min(size.width / Self.designSize.width, size.height / Self.designSize.height)
                ctx.translateBy(x: (size.width - Self.designSize.width * scale) / 2,
                                y: (size.height - Self.designSize.height * scale) / 2)
                ctx.scaleBy(x: scale, y: scale)
                draw(&ctx, t: t)
            } symbols: {
                Image(systemName: "laptopcomputer").font(.system(size: 60, weight: .light)).tag(Sym.laptop)
                Image(systemName: "hand.point.up.fill").font(.system(size: 18)).tag(Sym.hand)
            }
        }
        .aspectRatio(Self.designSize.width / Self.designSize.height, contentMode: .fit)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        switch mode {
        case .usb: return "Nano Cortex connected to the Mac over USB-C"
        case .pairing: return "Hold EXIT and CAPTURE for 1 second for Bluetooth pairing"
        case .cabling(.macOutput, _): return "Cable from the Mac headphone jack to CAPTURE INPUT on the right side"
        case .cabling(.captureLoop, _): return "Cable from the Mac headphone jack to CAPTURE INPUT, and patch cable from OUTPUT 2R to INPUT"
        }
    }

    // MARK: Drawing

    private func draw(_ ctx: inout GraphicsContext, t: Double) {
        drawUSBCable(&ctx, t: t)
        drawBody(&ctx, t: t)
        drawRearJacks(&ctx)
        drawSide(&ctx)
        drawTopPanel(&ctx, t: t)
        if case .cabling(let patch, let state) = mode { drawCables(&ctx, patch: patch, state: state, t: t) }
        drawJackLabels(&ctx)
    }

    private func isHighlighted(_ name: String) -> Bool {
        switch mode {
        case .usb: return name == "USB-C"
        case .pairing: return false
        case .cabling(.macOutput, _): return name == "CAPTURE IN"
        case .cabling(.captureLoop, _): return ["CAPTURE IN", "OUT 2R", "INPUT"].contains(name)
        }
    }

    private var dimJacks: Bool { if case .pairing = mode { return true } else { return false } }

    private func drawBody(_ ctx: inout GraphicsContext, t: Double) {
        let b = Self.body
        let shape = Path(roundedRect: b, cornerRadius: 16, style: .continuous)
        ctx.drawLayer { layer in
            layer.addFilter(.shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 6))
            layer.fill(shape, with: .color(Color(white: 0.22)))
        }
        ctx.stroke(shape, with: .color(.white.opacity(0.12)), lineWidth: 1)
        ctx.stroke(Path(roundedRect: b.insetBy(dx: 4, dy: 4), cornerRadius: 13, style: .continuous),
                   with: .color(.white.opacity(0.06)), lineWidth: 1)
    }

    private func label(_ ctx: inout GraphicsContext, _ s: String, at p: CGPoint, size: CGFloat = 6.5,
                       color: Color = .white.opacity(0.6), weight: Font.Weight = .semibold) {
        ctx.draw(Text(s).font(.system(size: size, weight: weight)).tracking(0.6).foregroundColor(color), at: p, anchor: .center)
    }

    private func knob(_ ctx: inout GraphicsContext, at c: CGPoint, r: CGFloat, ring: CGFloat = 0, ringLit: Double = 0, ringColor: Color = Brand.accent) {
        if ring > 0 {
            var arc = Path()
            arc.addArc(center: c, radius: ring, startAngle: .degrees(135), endAngle: .degrees(405), clockwise: false)
            ctx.stroke(arc, with: .color(.white.opacity(0.18)), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            if ringLit > 0 {
                var lit = Path()
                lit.addArc(center: c, radius: ring, startAngle: .degrees(135), endAngle: .degrees(135 + 270 * ringLit), clockwise: false)
                ctx.stroke(lit, with: .color(ringColor), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            }
        }
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                 with: .color(Color(white: 0.32)))
        var p = Path()
        p.move(to: c)
        p.addLine(to: CGPoint(x: c.x, y: c.y - r + 2.5))
        ctx.stroke(p, with: .color(.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
    }

    private func leds(_ ctx: inout GraphicsContext, centerX: CGFloat, y: CGFloat, count: Int = 5, lit: Int? = nil) {
        let gap: CGFloat = 5.5
        let x0 = centerX - gap * CGFloat(count - 1) / 2
        for i in 0..<count {
            let r = CGRect(x: x0 + CGFloat(i) * gap - 1.4, y: y - 1.4, width: 2.8, height: 2.8)
            ctx.fill(Path(ellipseIn: r), with: .color(lit == i ? Brand.accent : .white.opacity(0.25)))
        }
    }

    private func drawTopPanel(_ ctx: inout GraphicsContext, t: Double) {
        let b = Self.body
        let w = b.width
        var pairing = false, paired = false
        if case .pairing(let c) = mode { pairing = true; paired = c }

        // GAIN / LEVEL (with LED rings). Pairing mode: the GAIN ring lights up clockwise.
        let gainLit: Double = pairing ? (paired ? 1 : (t * 0.8).truncatingRemainder(dividingBy: 1)) : 0.55
        knob(&ctx, at: Self.gain, r: w * 0.05, ring: w * 0.07, ringLit: gainLit, ringColor: pairing ? Brand.accent : Brand.accent)
        knob(&ctx, at: Self.level, r: w * 0.05, ring: w * 0.07, ringLit: 0.6, ringColor: Brand.accent)
        label(&ctx, "GAIN", at: CGPoint(x: Self.gain.x, y: Self.py(0.30)))
        label(&ctx, "LEVEL", at: CGPoint(x: Self.level.x, y: Self.py(0.30)))

        // EXIT / CAPTURE / SAVE buttons
        for (name, p) in Self.buttons {
            let r = w * 0.032
            let target = pairing && name != "SAVE"
            if target {
                if paired {
                    ctx.stroke(Path(ellipseIn: CGRect(x: p.x - r - 4, y: p.y - r - 4, width: 2 * r + 8, height: 2 * r + 8)),
                               with: .color(.green), lineWidth: 2)
                } else {
                    let pulse = 0.5 + 0.5 * sin(t * 4)
                    let rr = r + 3 + 4 * CGFloat(pulse)
                    ctx.stroke(Path(ellipseIn: CGRect(x: p.x - rr, y: p.y - rr, width: 2 * rr, height: 2 * rr)),
                               with: .color(Brand.accent.opacity(1 - pulse * 0.6)), lineWidth: 2.2)
                }
            }
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r - 2, y: p.y - r - 2, width: 2 * r + 4, height: 2 * r + 4)), with: .color(Color(white: 0.12)))
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                     with: .color(Color(white: 0.6)))
            label(&ctx, name, at: CGPoint(x: p.x, y: p.y - r - 8), color: target ? Brand.accent : .white.opacity(0.6),
                  weight: target ? .bold : .semibold)
        }
        if pairing && !paired, let hand = ctx.resolveSymbol(id: Sym.hand) {
            for (name, p) in Self.buttons where name != "SAVE" {
                ctx.draw(hand, at: CGPoint(x: p.x + 3, y: p.y + 24 + 2.5 * sin(t * 4)))
            }
        }

        // Second row: BANK button, BASS / MID / TREBLE / AMOUNT, FX button
        let rowY = Self.py(0.375)
        for (name, f) in Self.toneKnobs {
            let c = CGPoint(x: Self.px(f), y: rowY)
            knob(&ctx, at: c, r: w * 0.045, ring: w * 0.062, ringLit: 0)
            label(&ctx, name, at: CGPoint(x: c.x, y: Self.py(0.505)))
        }
        for (name, f) in [("BANK", CGFloat(0.095)), ("FX", CGFloat(0.905))] {
            let c = CGPoint(x: Self.px(f), y: Self.py(0.395))
            let r = w * 0.018
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(Color(white: 0.55)))
            leds(&ctx, centerX: c.x, y: Self.py(0.455), lit: name == "BANK" ? 0 : nil)
            label(&ctx, name, at: CGPoint(x: c.x, y: Self.py(0.505)))
        }

        // Divider, capture-slot / IR LEDs, footswitches, logo
        var line = Path()
        line.move(to: CGPoint(x: Self.px(0.05), y: Self.py(0.546)))
        line.addLine(to: CGPoint(x: Self.px(0.95), y: Self.py(0.546)))
        ctx.stroke(line, with: .color(.white.opacity(0.35)), lineWidth: 1)
        leds(&ctx, centerX: Self.px(0.095), y: Self.py(0.63), lit: 0)
        leds(&ctx, centerX: Self.px(0.905), y: Self.py(0.63), lit: 0)

        for (i, c) in Self.footswitches.enumerated() {
            let r = w * 0.045
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r - 4, y: c.y - r - 4, width: 2 * r + 8, height: 2 * r + 8)), with: .color(Color(white: 0.12)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                     with: .color(Color(white: 0.78)))
            // Footswitch LED bar; footswitch I blinks slowly in pairing mode.
            let bar = CGRect(x: c.x - 11, y: Self.py(0.70) - 1.6, width: 22, height: 3.2)
            let on: Bool = pairing ? (i == 0 && (paired || sin(t * 3) > 0)) : i == 0
            ctx.fill(Path(roundedRect: bar, cornerRadius: 1.6), with: .color(on ? Brand.accent : .white.opacity(0.2)))
            label(&ctx, i == 0 ? "I" : "II", at: CGPoint(x: c.x, y: Self.py(0.77)))
        }
        let logo = CGRect(x: b.midX - 34, y: Self.py(0.87) - 8, width: 68, height: 16)
        ctx.stroke(Path(roundedRect: logo, cornerRadius: 5), with: .color(.white.opacity(0.4)), lineWidth: 0.8)
        label(&ctx, "NANO CORTEX", at: CGPoint(x: logo.midX, y: logo.midY), size: 6.5, color: .white.opacity(0.7), weight: .heavy)

        if pairing && !paired {
            ctx.draw(Text("HOLD EXIT + CAPTURE · 1 s").font(.system(size: 10, weight: .bold)).foregroundColor(Brand.accent),
                     at: CGPoint(x: b.midX, y: b.maxY + 24))
        }
    }

    private func drawRearJacks(_ ctx: inout GraphicsContext) {
        let top = Self.body.minY
        for (k, j) in Self.rearJacks.enumerated() {
            let x = Self.px(j.f)
            let hi = isHighlighted(j.name)
            _ = k
            let dim: Double = dimJacks ? 0.6 : (hi ? 1 : 0.45)
            let grey = Color(white: 0.55).opacity(dim)
            switch j.kind {
            case .usb:
                ctx.fill(Path(roundedRect: CGRect(x: x - 7, y: top - 6, width: 14, height: 7), cornerRadius: 3), with: .color(grey))
                // HP volume knob sits above the USB-C port
                ctx.fill(Path(ellipseIn: CGRect(x: x - 5, y: top - 16, width: 10, height: 9)), with: .color(Color(white: 0.4).opacity(dim)))
            case .toggle:
                ctx.fill(Path(roundedRect: CGRect(x: x - 3, y: top - 7, width: 6, height: 8), cornerRadius: 1.5), with: .color(grey))
            case .mini, .dc, .quarterInch:
                let s: CGFloat = j.kind == .quarterInch ? 18 : 13
                let socket = CGRect(x: x - s / 2, y: top - 10, width: s, height: 11)
                ctx.fill(Path(roundedRect: socket, cornerRadius: 2), with: .color(grey))
                let h: CGFloat = j.kind == .quarterInch ? 8 : 5
                ctx.fill(Path(ellipseIn: CGRect(x: x - h / 2, y: top - 4 - h / 2 - 2, width: h, height: h)), with: .color(.black.opacity(dim)))
            }
            if hi {
                ctx.stroke(Path(roundedRect: CGRect(x: x - 13, y: top - 15, width: 26, height: 19), cornerRadius: 6),
                           with: .color(Brand.accent), lineWidth: 2)
            }
        }
    }

    /// Jack labels, drawn last on a dark pill so cables never hide them. Rear labels are staggered on two rows.
    private func drawJackLabels(_ ctx: inout GraphicsContext) {
        func pill(_ text: String, at p: CGPoint, hi: Bool, anchor: UnitPoint = .center, size: CGFloat = 7.5) {
            let resolved = ctx.resolve(Text(text).font(.system(size: size, weight: hi ? .bold : .medium))
                .foregroundColor(hi ? .white : .secondary))
            let m = resolved.measure(in: CGSize(width: 200, height: 40))
            let x0 = p.x - m.width * anchor.x
            let r = CGRect(x: x0 - 3, y: p.y - m.height / 2 - 1, width: m.width + 6, height: m.height + 2)
            ctx.fill(Path(roundedRect: r, cornerRadius: 4), with: .color(Color(white: 0.1).opacity(0.85)))
            ctx.draw(resolved, at: CGPoint(x: x0 + m.width / 2, y: p.y), anchor: .center)
        }
        let top = Self.body.minY
        for (k, j) in Self.rearJacks.enumerated() {
            pill(j.label, at: CGPoint(x: Self.px(j.f), y: top - (k % 2 == 0 ? 24 : 35)), hi: isHighlighted(j.name))
        }
        let y0 = Self.py(Self.captureSpan.lowerBound)
        pill("CAPTURE IN", at: CGPoint(x: Self.body.maxX + 2, y: y0 - 12), hi: isHighlighted("CAPTURE IN"), anchor: .leading)
    }

    private func drawSide(_ ctx: inout GraphicsContext) {
        let b = Self.body
        let hi = isHighlighted("CAPTURE IN")
        let dim: Double = dimJacks ? 0.6 : (hi ? 1 : 0.45)
        let y0 = Self.py(Self.captureSpan.lowerBound), y1 = Self.py(Self.captureSpan.upperBound)
        let xlr = CGRect(x: b.maxX - 1, y: y0, width: 9, height: y1 - y0)
        ctx.fill(Path(roundedRect: xlr, cornerRadius: 2), with: .color(Color(white: 0.55).opacity(dim)))
        ctx.fill(Path(roundedRect: xlr.insetBy(dx: 2.5, dy: 6), cornerRadius: 2), with: .color(.black.opacity(dim)))
        // BOOST switch below it
        let boost = CGRect(x: b.maxX - 1, y: Self.py(0.72), width: 7, height: Self.py(0.76) - Self.py(0.72))
        ctx.fill(Path(roundedRect: boost, cornerRadius: 1.5), with: .color(Color(white: 0.55).opacity(dimJacks ? 0.6 : 0.45)))
        if hi {
            ctx.stroke(Path(roundedRect: xlr.insetBy(dx: -4, dy: -4), cornerRadius: 5), with: .color(Brand.accent), lineWidth: 2)
        }
    }

    private func drawUSBCable(_ ctx: inout GraphicsContext, t: Double) {
        let connected: Bool
        switch mode {
        case .usb(let c): connected = c
        default: connected = true
        }
        let emphasis: Double = {
            switch mode {
            case .usb: return 1
            case .cabling: return 0.8
            default: return 0.35
            }
        }()
        if let laptop = ctx.resolveSymbol(id: Sym.laptop) {
            var l = ctx
            l.opacity = emphasis
            l.draw(laptop, at: CGPoint(x: 52, y: 270))
        }
        let usb = Self.jackPoint("USB-C")
        var cable = Path()
        cable.move(to: CGPoint(x: 84, y: 278))
        cable.addCurve(to: CGPoint(x: usb.x, y: Self.body.minY - 7),
                       control1: CGPoint(x: 112, y: 278), control2: CGPoint(x: usb.x - 30, y: 40))
        let color = connected ? Color.green : Color.secondary
        let style = connected
            ? StrokeStyle(lineWidth: 4, lineCap: .round)
            : StrokeStyle(lineWidth: 4, lineCap: .round, dash: [8, 7], dashPhase: CGFloat(-t * 30))
        ctx.stroke(cable, with: .color(color.opacity(emphasis)), style: style)
    }

    private func cableColor(_ state: CableState, idle: Color) -> Color {
        switch state {
        case .idle, .testing: return idle
        case .ok: return .green
        case .failed: return .red
        }
    }

    private func strokeCable(_ ctx: inout GraphicsContext, _ path: Path, color: Color, width: CGFloat) {
        ctx.stroke(path, with: .color(.black.opacity(0.35)), style: StrokeStyle(lineWidth: width + 3, lineCap: .round))
        ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
    }

    private func flow(_ ctx: inout GraphicsContext, _ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p3: CGPoint,
                      t: Double, speed: Double, dots: Int) {
        for k in 0..<dots {
            var u = (t * speed + Double(k) / Double(dots)).truncatingRemainder(dividingBy: 1)
            if u < 0 { u += 1 }
            let p = cubic(p0, c1, c2, p3, u)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: .color(.white.opacity(0.9)))
        }
    }

    private func drawCables(_ ctx: inout GraphicsContext, patch: Patch, state: CableState, t: Double) {
        // Mac headphone jack → CAPTURE INPUT (right side): under the pedal, into the side.
        let start = CGPoint(x: 16, y: 286)
        let end = CGPoint(x: Self.captureIn.x + 6, y: Self.captureIn.y)
        let c1 = CGPoint(x: 0, y: 420), c2 = CGPoint(x: 560, y: 400)
        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: c1, control2: c2)
        let color = cableColor(state, idle: Brand.accent)
        strokeCable(&ctx, path, color: color, width: 5)
        ctx.fill(Path(roundedRect: CGRect(x: end.x - 2, y: end.y - 7, width: 14, height: 14), cornerRadius: 3), with: .color(Color(white: 0.2)))
        if state == .testing || state == .ok { flow(&ctx, start, c1, c2, end, t: t, speed: 0.4, dots: 6) }

        if patch == .captureLoop {
            // Short patch cable OUT 2R → INPUT, arched over the rear edge.
            let a = Self.jackPoint("OUT 2R"), b = Self.jackPoint("INPUT")
            let s = CGPoint(x: a.x, y: a.y - 6), e = CGPoint(x: b.x, y: b.y - 6)
            let k1 = CGPoint(x: a.x, y: 18), k2 = CGPoint(x: b.x, y: 18)
            var loop = Path()
            loop.move(to: s)
            loop.addCurve(to: e, control1: k1, control2: k2)
            let lc = cableColor(state, idle: Brand.accent)
            strokeCable(&ctx, loop, color: lc, width: 4)
            for p in [s, e] {
                ctx.fill(Path(roundedRect: CGRect(x: p.x - 6, y: p.y - 9, width: 12, height: 12), cornerRadius: 3), with: .color(Color(white: 0.2)))
            }
            if state == .testing || state == .ok { flow(&ctx, s, k1, k2, e, t: t, speed: 0.6, dots: 4) }
            ctx.draw(Text("OUT 2R → INPUT").font(.system(size: 9, weight: .semibold)).foregroundColor(lc),
                     at: CGPoint(x: (s.x + e.x) / 2, y: 30))
        }

        let text: String
        switch state {
        case .idle: text = "Mac headphone jack → CAPTURE IN"
        case .testing: text = patch == .captureLoop ? "capturing…" : "measuring…"
        case .ok: text = "OK"
        case .failed: text = "no signal"
        }
        ctx.draw(Text(text).font(.system(size: 10, weight: .semibold)).foregroundColor(color),
                 at: CGPoint(x: 16, y: 22), anchor: .leading)
    }

    private func cubic(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ tt: Double) -> CGPoint {
        let t = CGFloat(tt)
        let mt: CGFloat = 1 - t
        let a: CGFloat = mt * mt * mt
        let b: CGFloat = 3 * mt * mt * t
        let c: CGFloat = 3 * mt * t * t
        let d: CGFloat = t * t * t
        return CGPoint(x: a * p0.x + b * p1.x + c * p2.x + d * p3.x,
                       y: a * p0.y + b * p1.y + c * p2.y + d * p3.y)
    }
}

#Preview {
    VStack {
        NanoDiagramView(mode: .usb(connected: false))
        NanoDiagramView(mode: .pairing(connected: false))
        NanoDiagramView(mode: .cabling(.macOutput, .testing))
        NanoDiagramView(mode: .cabling(.captureLoop, .testing))
    }
    .padding()
    .frame(width: 560, height: 1400)
}
