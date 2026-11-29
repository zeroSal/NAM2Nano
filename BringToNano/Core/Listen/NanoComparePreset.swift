import Foundation

/// Turns the preset loaded on the Nano into an "empty" one for the A/B: the new capture, every effect, the gate
/// and the cab off, capture knobs centred (the IR is applied by the Mac).
/// Nothing is saved: the preset is only edited live, so switching preset on the Nano brings the old one back.
@MainActor
enum NanoComparePreset {

    /// Capture slot used when the capture was saved to the library only.
    static let fallbackCaptureSlot = 25

    struct Result {
        var captureSlot: Int?
        var notes: [String] = []
    }

    static func prepare(ble: NanoBLEManager, captureSlot: Int?, captureID: Data?,
                        status: (String) -> Void) async -> Result {
        var result = Result()

        // 1. The capture into a slot (saved to the library only: slot 5–5).
        var slot = captureSlot
        if slot == nil, let captureID {
            status("Putting the capture in slot \(CaptureTarget.bankSlotLabel(fallbackCaptureSlot))…")
            ble.send(NanoCommand.setCaptureSlot(fallbackCaptureSlot, captureID: captureID), label: "Compare: capture → slot \(fallbackCaptureSlot)")
            let reply = await ble.waitFor(timeout: 8) { if case .slotResponse = $0 { return true } else { return false } }
            if case .slotResponse(true)? = reply {
                slot = fallbackCaptureSlot
            } else {
                result.notes.append("The Nano Cortex didn't put the capture in a slot: select it on the pedal.")
            }
        }
        if let slot {
            status("Loading the capture…")
            ble.send(NanoCommand.selectCaptureSlot(slot), label: "Compare: capture slot \(slot)")
            result.captureSlot = slot
            try? await Task.sleep(for: .milliseconds(250))
        }

        // 2. Nothing else in the chain.
        status("Turning off effects…")
        for block in NanoCommand.fxBlocks { ble.send(NanoCommand.setBlock(block, on: false), label: "Compare: FX block \(block) off") }
        ble.send(NanoCommand.setBlock(NanoCommand.gateBlock, on: false), label: "Compare: gate off")
        for knob in NanoCommand.PresetKnob.allCases {
            ble.send(NanoCommand.setKnob(knob, raw: 128), label: "Compare: \(knob) centre")
        }
        try? await Task.sleep(for: .milliseconds(250))

        // 3. No cab on the Nano: the IR is applied by the Mac to both sides.
        ble.send(NanoCommand.selectCabSlot(0), label: "Compare: cab off")
        return result
    }
}
