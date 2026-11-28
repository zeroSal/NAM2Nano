import SwiftUI

struct Step4DropNAMView: View {
    @Environment(AppState.self) private var app
    @State private var isTargeted = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(title: "Choose a model",
                           instructions: "Drop the Neural Amp Modeler (.nam) file you want to put on your Nano Cortex.")
                if let info = app.namInfo {
                    modelCard(info)
                    loadStatus
                    technicalDetails(info)
                } else {
                    dropZone
                    loadStatus
                }
            }
            .padding(.trailing, 6)
        }
    }

    // MARK: Drop zone (no model yet)

    private var dropZone: some View {
        VStack(spacing: 12) {
            if case .parsing = app.modelLoad {
                ProgressView().controlSize(.large)
            } else {
                Image(systemName: "square.and.arrow.down.on.square")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(isTargeted ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
            }
            Text("Drop a .nam file here")
                .font(.title3.weight(.semibold))
            Text("Any model from Neural Amp Modeler works.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Choose file…") { app.chooseNAMWithPanel() }
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 260)
        .background(isTargeted ? Brand.accent.opacity(0.10) : Color.secondary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .foregroundStyle(isTargeted ? Brand.accent : Color.secondary.opacity(0.4))
        )
        .modifier(NAMDrop(isTargeted: $isTargeted, enabled: !app.capture.phase.isActive) { app.selectNAM(url: $0) })
    }

    // MARK: Model card

    private func modelCard(_ info: NAMModelInfo) -> some View {
        NAMModelCard(info: info, highlighted: isTargeted, replaceDisabled: app.capture.phase.isActive,
                     onReplace: { app.chooseNAMWithPanel() }, onTry: { openWindow(id: "listen") })
            // Dropping another file on the card replaces the model.
            .modifier(NAMDrop(isTargeted: $isTargeted, enabled: !app.capture.phase.isActive) { app.selectNAM(url: $0) })
    }

    // MARK: Status

    @ViewBuilder
    private var loadStatus: some View {
        switch app.modelLoad {
        case .none:
            EmptyView()
        case .parsing:
            StatusBadge(kind: .pending, text: "Reading the file…")
        case .rendering:
            StatusBadge(kind: .pending, text: "Getting the model ready…")
        case .ready:
            if let p = app.playback {
                StatusBadge(kind: .ok, text: "Ready")
                ForEach(p.warnings, id: \.self) { StatusBadge(kind: .warning, text: $0) }
            }
        case .failed(let why):
            StatusBadge(kind: .error, text: "This file can't be used: \(why)")
        }
    }

    // MARK: Technical details

    private func technicalDetails(_ info: NAMModelInfo) -> some View {
        Details(title: "Technical details") {
            InfoRow(label: "File", value: info.fileURL.lastPathComponent)
            InfoRow(label: "Architecture", value: info.displayArchitecture)
            InfoRow(label: "Format", value: info.generation.label, highlight: info.generation.isA2 ? Brand.accent : nil)
            if !info.architectureDetail.isEmpty {
                InfoRow(label: "Structure", value: info.architectureDetail)
            }
            InfoRow(label: "Sample rate",
                    value: "\(Int(info.sampleRate)) Hz" + (info.declaredSampleRate == nil ? " (not declared, assumed)" : "")
                        + (info.needsResampling ? " → resampled to 48 kHz" : ""),
                    highlight: info.needsResampling ? .orange : .green)
            InfoRow(label: "File version", value: info.fileVersion)
            if let params = info.parameterCount {
                InfoRow(label: "Parameters", value: params.formatted())
            }
            InfoRow(label: "Size", value: ByteCountFormatter.string(fromByteCount: info.fileSize, countStyle: .file))
            Divider()
            InfoRow(label: "input_level_dbu", value: info.inputLevelDBu.map { String(format: "%.1f dBu", $0) } ?? "—")
            InfoRow(label: "output_level_dbu", value: info.outputLevelDBu.map { String(format: "%.1f dBu", $0) } ?? "—")
            InfoRow(label: "loudness", value: info.loudness.map { String(format: "%.1f dB", $0) } ?? "—")
            InfoRow(label: "gain", value: info.gain.map { String(format: "%.2f", $0) } ?? "—")
            if let esr = info.validationESR {
                InfoRow(label: "Validation ESR", value: String(format: "%.4f", esr))
            }
            if let staging = app.gainStaging {
                Divider()
                InfoRow(label: "Input trim", value: String(format: "%+.1f dB", staging.inputTrimDB))
                if let p = app.playback {
                    InfoRow(label: "Mac output peak", value: String(format: "%.1f dBFS", p.peakDB))
                    InfoRow(label: "Expected at CAPTURE IN", value: String(format: "%.1f dBFS → gain %+.1f dB",
                                                                            p.expectedCaptureInPeakDB, p.captureInDB))
                }
                ForEach(staging.notes, id: \.self) { note in
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let date = info.date { InfoRow(label: "Date", value: date.formatted(date: .abbreviated, time: .shortened)) }
        }
    }
}

/// Accepts a dropped `.nam` file.
private struct NAMDrop: ViewModifier {
    @Binding var isTargeted: Bool
    let enabled: Bool
    let onDrop: (URL) -> Void

    func body(content: Content) -> some View {
        content
            .dropDestination(for: URL.self) { urls, _ in
                guard enabled, let url = urls.first(where: { $0.pathExtension.lowercased() == "nam" }) else { return false }
                onDrop(url)
                return true
            } isTargeted: { isTargeted = $0 }
    }
}
