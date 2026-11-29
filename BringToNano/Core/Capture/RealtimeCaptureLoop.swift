import CoreAudio
import Foundation

/// Real-time capture loop: a patch cable OUT 2R → INPUT brings the Nano's capture signal to USB In 1; it runs
/// through the NAM model live and goes out of the Mac output wired to CAPTURE IN — the same thing as a DAW with
/// the NAM plugin, so the Nano's random timing gaps are followed by construction.
///
///   USB In 1 → NAM engine (input trim, output −24 dB as the offline render) → DC blocker → path-EQ FIR
///            → × outputScale → drive mode → Mac output (private aggregate: Nano clock, output drift-compensated)
@MainActor
final class RealtimeCaptureLoop {
    private let monitor = LiveMonitor()
    private var bridge: NAMProcessorBridge?
    private var bridgeURL: URL?
    private var outputDevice: AudioDeviceID?
    private var savedVolume: [UInt32: Float] = [:]
    private(set) var grantedBufferFrames = 0
    /// Latency added by the FIR (samples).
    private(set) var firLatency = 0

    var running: Bool { monitor.running }

    /// Loads the model into a dedicated engine (once per file) and sets the same gains as the offline render.
    func prepareModel(url: URL, inputTrimDB: Double) async throws {
        if bridge == nil || bridgeURL != url {
            let b = NAMProcessorBridge(hostSampleRate: NanoAudioEngine.sampleRate, maxBlockSize: 4096)
            nonisolated(unsafe) let unsafeBridge = b
            try await Task.detached(priority: .userInitiated) {
                _ = try unsafeBridge.loadModel(atPath: url.path)
            }.value
            bridge = b
            bridgeURL = url
        }
        guard let bridge else { return }
        bridge.processThroughModel = true
        bridge.outputMuted = false
        bridge.inputGainDB = Float(inputTrimDB)
        bridge.outputGainDB = PlaybackPreparer.renderOutputGainDB
    }

    func start(nanoUID: String, output: AudioDeviceInfo, volume: Float, fir: [Float], scale: Float,
               driveMode: Int, bufferFrames: Int) throws {
        guard let bridge else { throw CalibrationError.message("No model loaded for the real-time loop.") }
        stop()
        if !output.isAt48k { AudioDeviceMonitor.setNominalSampleRate(output.id, NanoAudioEngine.sampleRate) }
        monitor.processor = .internal
        monitor.setInternalEngine(bridge.engineHandle)
        monitor.dryChannel = 0
        monitor.inputTrimDB = 0
        monitor.source = .NAM
        monitor.setCaptureChain(fir: fir.withUnsafeBytes { Data($0) }, scale: scale, driveMode: driveMode)
        firLatency = fir.count / 2
        try monitor.start(withNanoUID: nanoUID, outputUID: output.uid, bufferFrames: UInt32(bufferFrames))
        grantedBufferFrames = Int(monitor.bufferFrames)
        outputDevice = output.id
        savedVolume = OutputPlayer.readVolumes(output.id)
        OutputPlayer.writeVolumes(output.id, savedVolume.mapValues { _ in volume })
    }

    func stop() {
        monitor.stop()
        monitor.setCaptureChain(fir: nil, scale: 1, driveMode: 3)
        if let outputDevice, !savedVolume.isEmpty { OutputPlayer.writeVolumes(outputDevice, savedVolume) }
        outputDevice = nil
        savedVolume = [:]
    }

    /// (output peak dBFS, cpu load, xruns) since the last call.
    func readMeters() -> (outDB: Double, cpu: Float, xruns: UInt32) {
        let m = monitor.readMeters(resettingPeaks: true, resetEnergy: false)
        return (SignalMath.db(Double(m.outputPeak)), m.cpuLoad, m.xruns)
    }
}
