import SwiftUI

/// The loaded model: gear icon with the NAM tag, name, gear / author, and chips for type, tone and format.
struct NAMModelCard: View {
    let info: NAMModelInfo
    var highlighted = false
    var replaceDisabled = false
    var onReplace: () -> Void = {}
    var onTry: () -> Void = {}

    var body: some View {
        let gear = GearKind(info.gearType)
        return HStack(alignment: .center, spacing: 20) {
            // Gear icon with the NAM badge
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Brand.accent)
                    .frame(width: 112, height: 112)
                    .overlay(
                        Image(systemName: gear.symbol)
                            .font(.system(size: 46, weight: .regular))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                    )
                    .shadow(color: Brand.accent.opacity(0.35), radius: 12, y: 6)
                NAMBadge()
                    .offset(x: 10, y: -10)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(info.name)
                    .font(.system(size: 22, weight: .bold))
                    .lineLimit(2)
                if let line = subtitle(info) {
                    Text(line)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                FlowChips {
                    Chip(text: gear.title, systemImage: gear.symbol, tint: Brand.accent)
                    if let tone = toneTitle(info.toneType) {
                        Chip(text: tone, systemImage: "waveform", tint: Brand.accent)
                    }
                    Chip(text: formatTitle(info), systemImage: "cpu", tint: info.generation.isA2 ? Brand.accent : .gray,
                         filled: info.generation.isA2)
                    Chip(text: info.displayArchitecture, systemImage: "point.3.connected.trianglepath.dotted", tint: Brand.accent)
                }
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 10) {
                Button(action: onReplace) {
                    Label("Replace…", systemImage: "arrow.triangle.2.circlepath")
                }
                .controlSize(.large)
                .disabled(replaceDisabled)
                Button(action: onTry) {
                    Label("Try it with your guitar…", systemImage: "headphones")
                }
                .help("Play your guitar through this model, and compare it with the Nano Cortex")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Brand.panel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(highlighted ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(Color.primary.opacity(0.08)),
                              lineWidth: highlighted ? 2 : 1)
        )
    }

    private func subtitle(_ info: NAMModelInfo) -> String? {
        let parts = [info.gearDescription, info.modeledBy.map { "by \($0)" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func formatTitle(_ info: NAMModelInfo) -> String {
        switch info.generation {
        case .a1(let size): return size.map { "A1 · \($0)" } ?? "A1"
        case .a2(let variant): return variant
        case .notApplicable: return info.family.rawValue
        }
    }

    private func toneTitle(_ tone: String?) -> String? {
        guard let t = tone?.lowercased(), !t.isEmpty else { return nil }
        switch t {
        case "clean": return "Clean"
        case "crunch": return "Crunch"
        case "overdrive": return "Overdrive"
        case "hi_gain", "high_gain": return "High gain"
        case "fuzz": return "Fuzz"
        default: return t.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// Kind of gear from the `.nam` metadata `gear_type` (NAM trainer values).
private struct GearKind {
    let title: String
    let symbol: String

    init(_ gearType: String?) {
        switch gearType?.lowercased() {
        case "amp": (title, symbol) = ("Amp", "amplifier")
        case "cab": (title, symbol) = ("Cab", "hifispeaker.fill")
        case "amp_cab", "amp_and_cab": (title, symbol) = ("Amp + Cab", "hifispeaker.2.fill")
        case "amp_pedal_cab": (title, symbol) = ("Pedal + Amp + Cab", "hifispeaker.2.fill")
        case "pedal": (title, symbol) = ("Pedal", "rectangle.portrait.bottomhalf.inset.filled")
        case "pedal_amp": (title, symbol) = ("Pedal + Amp", "amplifier")
        case "preamp": (title, symbol) = ("Preamp", "dial.medium.fill")
        case "studio": (title, symbol) = ("Studio", "slider.horizontal.3")
        default: (title, symbol) = ("Gear", "waveform.path.ecg")
        }
    }
}

/// Small "NAM" tag (Neural Amp Modeler) shown on the model icon.
private struct NAMBadge: View {
    var body: some View {
        Text("NAM")
            .font(.system(size: 11, weight: .black, design: .rounded))
            .tracking(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.85)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.6), lineWidth: 1))
    }
}

private struct Chip: View {
    let text: String
    let systemImage: String
    let tint: Color
    var filled = false

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.callout.weight(.semibold))
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(filled ? AnyShapeStyle(.white) : AnyShapeStyle(tint))
            .background(Capsule().fill(filled ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(tint.opacity(0.15))))
    }
}

/// Wrapping row of chips.
private struct FlowChips<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        FlowLayout(spacing: 6) { content }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
            maxX = max(maxX, x - spacing)
        }
        return CGSize(width: maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
    }
}
