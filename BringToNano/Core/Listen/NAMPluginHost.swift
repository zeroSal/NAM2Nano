import AppKit
import AudioToolbox
import AVFoundation
import CoreAudioKit

/// Hosts the Neural Amp Modeler Audio Unit (the official plugin, AUv2 by Steven Atkinson, or a fork
/// with the same name) in-process: mono 48 kHz in, stereo (or mono) out, rendered by `LiveMonitor`
/// on its real-time thread through `renderBlock`.
@MainActor
final class NAMPluginHost {

    enum HostError: LocalizedError {
        case notInstalled
        case format(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled: return "The NeuralAmpModeler Audio Unit is not installed."
            case .format(let why): return "The plugin refused the audio format: \(why)"
            }
        }
    }

    /// Known builds (codes from their Info.plist), in order of preference: Gateway (Atkinson Advanced
    /// Modeling, notarized, maintained), then the open-source NeuralAmpModeler. Both use the same iPlug2 state
    /// layout ("###NeuralAmpModeler###", version, NAM path, IR path, params).
    static let gateway = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: fourCC("72RG"),
                                                   componentManufacturer: fourCC("AAMa"), componentFlags: 0, componentFlagsMask: 0)
    static let openSource = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: fourCC("1YEo"),
                                                      componentManufacturer: fourCC("SDAa"), componentFlags: 0, componentFlagsMask: 0)

    static func findComponent() -> AVAudioUnitComponent? {
        let manager = AVAudioUnitComponentManager.shared()
        for desc in [gateway, openSource] {
            if let c = manager.components(matching: desc).first { return c }
        }
        return manager.components { component, _ in
            let name = component.name.lowercased(), maker = component.manufacturerName.lowercased()
            return component.audioComponentDescription.componentType == kAudioUnitType_Effect
                && (name.contains("neuralampmodeler") || name.contains("neural amp modeler")
                    || maker.contains("steven atkinson") || maker.contains("atkinson advanced modeling"))
        }.first
    }

    let component: AVAudioUnitComponent
    private(set) var unit: AVAudioUnit
    private(set) var outputChannels: Int
    private(set) var renderBlock: AURenderBlock
    let outOfProcess: Bool
    private var window: NSWindow?

    var displayName: String { "\(component.name) \(component.versionString)" + (outOfProcess ? " · out of process" : "") }

    private init(component: AVAudioUnitComponent, unit: AVAudioUnit, outputChannels: Int, renderBlock: @escaping AURenderBlock,
                 outOfProcess: Bool) {
        self.component = component
        self.outOfProcess = outOfProcess
        self.unit = unit
        self.outputChannels = outputChannels
        self.renderBlock = renderBlock
    }

    static func load() async throws -> NAMPluginHost {
        guard let component = findComponent() else { throw HostError.notInstalled }
        // Always out of process (macOS AU hosting service): a plugin that throws (e.g. on a file it cannot
        // read) only kills its host process, not the app; it also avoids the hardened runtime's library
        // validation, which refuses plugins signed by another team in-process. The service is sandboxed:
        // see `ListenController.pluginReadableCopy` for model files.
        let unit = try await AVAudioUnit.instantiate(with: component.audioComponentDescription, options: .loadOutOfProcess)
        let outOfProcess = true
        let au = unit.auAudioUnit
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw HostError.format("AVAudioFormat")
        }
        guard au.inputBusses.count > 0, au.outputBusses.count > 0 else { throw HostError.format("no audio bus") }
        do { try au.inputBusses[0].setFormat(mono) } catch { throw HostError.format("mono input: \(error.localizedDescription)") }
        var outChannels = 2
        do {
            try au.outputBusses[0].setFormat(stereo)
        } catch {
            do { try au.outputBusses[0].setFormat(mono) } catch { throw HostError.format("output: \(error.localizedDescription)") }
            outChannels = 1
        }
        // AUv2 effects bridged to AUAudioUnit start with the input bus disabled: the plugin would never call
        // the pull-input block and would process silence.
        au.inputBusses[0].isEnabled = true
        au.outputBusses[0].isEnabled = true
        au.maximumFramesToRender = 4096
        try au.allocateRenderResources()
        return NAMPluginHost(component: component, unit: unit, outputChannels: outChannels, renderBlock: au.renderBlock,
                              outOfProcess: outOfProcess)
    }

    func shutdown() {
        window?.close()
        window = nil
        unit.auAudioUnit.deallocateRenderResources()
    }

    // MARK: Model

    /// Writes the model and IR paths into the plugin state (iPlug2 chunk: "###NeuralAmpModeler###", version,
    /// NAM path, IR path, params; strings are Int32-LE length + UTF-8) and restores it: the plugin then
    /// loads them as when a DAW session is reopened. `irPath` "" clears the IR. Returns false if the state layout
    /// is unknown or the plugin did not keep the model.
    @discardableResult
    func loadModel(path: String, irPath: String? = nil) -> Bool {
        let au = unit.auAudioUnit
        guard var state = au.fullState, let data = state[kAUPresetDataKey] as? Data,
              let patched = Self.patchPaths(in: data, model: path, ir: irPath) else { return false }
        state[kAUPresetDataKey] = patched
        au.fullState = state
        guard let check = au.fullState?[kAUPresetDataKey] as? Data else { return false }
        return Self.modelPath(in: check) == path
    }

    /// For a fair A/B against a bare capture: noise gate and EQ (tone stack) off, IR on if there is one.
    /// Matched by parameter name (NeuralAmpModeler: NoiseGateActive, ToneStack, IRToggle; Gateway alike).
    /// Returns the names of the parameters that were set.
    @discardableResult
    func configureForComparison(irOn: Bool) -> [String] {
        guard let params = unit.auAudioUnit.parameterTree?.allParameters else { return [] }
        var set: [String] = []
        for p in params {
            let name = (p.identifier + " " + p.displayName).lowercased().replacingOccurrences(of: " ", with: "")
            let isSwitch = p.unit == .boolean || (p.maxValue - p.minValue <= 1.0001 && p.unit != .decibels && p.unit != .linearGain
                                                   && !name.contains("threshold") && !name.contains("level"))
            guard isSwitch else { continue }
            if name.contains("gate") {
                p.setValue(p.minValue, originator: nil)
            } else if name.contains("tonestack") || name.contains("eqactive") || name.contains("eqtoggle") || p.displayName.lowercased() == "eq" {
                p.setValue(p.minValue, originator: nil)
            } else if name.contains("irtoggle") || p.displayName.lowercased() == "ir" {
                p.setValue(irOn ? p.maxValue : p.minValue, originator: nil)
            } else {
                continue
            }
            set.append(p.displayName)
        }
        return set
    }

    /// False once the out-of-process instance has died (its state can no longer be read).
    var isAlive: Bool { unit.auAudioUnit.fullState != nil }

    var currentModelPath: String? {
        (unit.auAudioUnit.fullState?[kAUPresetDataKey] as? Data).flatMap(Self.modelPath(in:))
    }

    static let stateHeader = "###NeuralAmpModeler###"

    private static func readString(_ bytes: [UInt8], at pos: Int) -> (String, Int)? {
        guard pos + 4 <= bytes.count else { return nil }
        let len = Int(Int32(littleEndian: bytes[pos..<pos + 4].withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        guard len >= 0, pos + 4 + len <= bytes.count else { return nil }
        return (String(decoding: bytes[pos + 4..<pos + 4 + len], as: UTF8.self), pos + 4 + len)
    }

    /// Byte ranges of the NAM and IR path strings (length prefix included), after header and version.
    private static func pathRanges(_ bytes: [UInt8]) -> (model: Range<Int>, modelPath: String, ir: Range<Int>?)? {
        guard let (header, p1) = readString(bytes, at: 0), header == stateHeader,
              let (_, p2) = readString(bytes, at: p1),
              let (path, p3) = readString(bytes, at: p2) else { return nil }
        let ir = readString(bytes, at: p3).map { p3..<$0.1 }
        return (p2..<p3, path, ir)
    }

    static func modelPath(in data: Data) -> String? { pathRanges([UInt8](data))?.modelPath }

    private static func encode(_ s: String) -> [UInt8] {
        let utf8 = Array(s.utf8)
        var len = Int32(utf8.count).littleEndian
        return withUnsafeBytes(of: &len) { Array($0) } + utf8
    }

    static func patchPaths(in data: Data, model: String, ir: String?) -> Data? {
        var bytes = [UInt8](data)
        guard let ranges = pathRanges(bytes) else { return nil }
        // The IR first: it comes after the model, so its range is still valid.
        if let ir, let irRange = ranges.ir { bytes.replaceSubrange(irRange, with: encode(ir)) }
        bytes.replaceSubrange(ranges.model, with: encode(model))
        return Data(bytes)
    }

    // MARK: GUI

    func showWindow() async {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let controller: NSViewController
        if let vc = await requestViewController() {
            controller = vc
        } else if let view = cocoaView() {
            let vc = NSViewController()
            vc.view = view
            controller = vc
        } else {
            return
        }
        var size = controller.preferredContentSize
        if size.width < 10 || size.height < 10 { size = controller.view.frame.size }
        if size.width < 10 || size.height < 10 { size = NSSize(width: 600, height: 400) }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.contentViewController = controller
        w.setContentSize(size)
        w.title = component.name
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    func closeWindow() { window?.close() }

    private func requestViewController() async -> NSViewController? {
        await withCheckedContinuation { cont in
            unit.auAudioUnit.requestViewController { vc in cont.resume(returning: vc) }
        }
    }

    /// AUv2 Cocoa UI (kAudioUnitProperty_CocoaUI), used if the AUAudioUnit bridge offers no view controller.
    private func cocoaView() -> NSView? {
        LiveMonitorCocoaViewForAudioUnit(unit.audioUnit, 600, 400)
    }
}

func fourCC(_ s: String) -> FourCharCode {
    s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
}
