# NAM2Nano

A native macOS utility (SwiftUI, macOS 14+) that re-captures **Neural Amp Modeler (`.nam`)** models
into the **Neural DSP Nano Cortex** without a DAW or an audio interface. It does what a DAW with the NAM
plugin would do, in real time: a patch cable OUT 2R → INPUT brings the Nano's capture signal to USB In 1, the
Mac runs it through the `.nam` model and sends it to **CAPTURE IN from the Mac's headphone jack** (the firmware
mutes USB playback in capture mode). A 6-step wizard: USB → Bluetooth → calibration → `.nam` file → metadata →
capture.

![icon](NAM2Nano/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png)

## Build (macOS)

```bash
brew install xcodegen
./Scripts/bootstrap.sh          # clones NeuralAmpModelerCore (pinned commit) + Eigen, generates the project
open NAM2Nano.xcodeproj         # Run the NAM2Nano scheme
```

Without Xcode (Command Line Tools only):

```bash
./Scripts/bootstrap.sh          # fetches NeuralAmpModelerCore + Eigen (XcodeGen optional)
./Scripts/build_cli.sh          # → build/NAM2Nano.app (ad-hoc signed)
```

Requirements: Xcode 15+ or the Command Line Tools with a macOS 26.x SDK, macOS 14 Sonoma. No App Sandbox; hardened runtime with
`audio-input` (macOS treats the Nano's USB audio as a "microphone", so grant access on first launch).

Offline test of the C++ engine (also runs on Linux):

```bash
Tools/engine_test/build.sh                      # uses the ThirdParty/ copy created by bootstrap
Tools/engine_test/build/engine_test path/to/*.nam
```

It checks: the 48k↔44.1k/96k resampler (0.00 dB gain, SNR > 84 dB, zero jitter), pink-noise
calibration, loading/processing of every `.nam` passed in (A1, A2, LSTM, Slimmable, condition DSP),
zero underruns, and model hot-swap while rendering (also clean under ThreadSanitizer).

## Cables

| When | Cable |
|---|---|
| Always (step 3 output calibration, captures) | **Mac headphone jack (3.5 mm) → CAPTURE IN** (to 6.35 mm jack or to XLR; a TRS→XLR cable is driven balanced) |
| Captures (step 6) and the one-time capture-signal recording (Settings → Advanced) | plus a short jack cable **OUT 2R → INPUT** (guitar unplugged). Remove it afterwards: in play mode it feeds back |

## Architecture

| Area | File | Notes |
|---|---|---|
| App / state machine | `App/AppState.swift`, `App/AppSettings.swift` | `@Observable`; a step unlocks only after its check passes |
| USB / CoreAudio | `Core/Audio/AudioDeviceMonitor.swift` | Nano + output device (built-in headphones by default) |
| Audio engines | `Core/Audio/NanoAudioEngine.swift` | Nano input AUHAL + `OutputPlayer` on the Mac output (calibration) |
| Link | `Core/Capture/Link/CaptureLink.{h,cpp}` | frame counters, In 2 + In 1 recorder, test playback |
| Calibration | `Core/Capture/CaptureCalibrator.swift` | capture-mode control, capture-signal recording from In 1, output path (wiring, polarity, level, response, drift) |
| Gain staging | `Core/Capture/PlaybackPreparer.swift`, `Core/NAM/NAMProcessorBridge.mm` | offline NAM render of the capture signal → output scale, CAPTURE IN gain, path-EQ FIR |
| Real-time loop | `Core/Capture/RealtimeCaptureLoop.swift`, `Core/Listen/LiveMonitor.mm` | private aggregate (Nano clock, output drift-compensated): In 1 → NAM → DC block → FIR → scale → L/−L |
| Capture | `Core/Capture/CaptureSession.swift`, `Core/Capture/In1Probe.swift` | loop → capture mode → In 1 check (restart if missing) → training → save; diagnostics |
| Listen & A/B | `Core/Listen/{ListenController,NAMPluginHost}.swift` | guitar → NAM (Gateway AU out of process, or built-in engine) vs the Nano |
| DSP | `Core/DSP/SignalMath.swift`, `Core/NAM/Engine/*` | Accelerate FFT/correlation/resampler; NAM core engine |
| BLE | `Core/Bluetooth/NanoBLE{Manager,Protocol}.swift` | GATT A002, C304 write, C305 notify, minimal protobuf |
| UI | `Views/…` | wizard, animated diagrams, meters, BLE/USB monitors (Debug menu) |

Developer automation: `open build/NAM2Nano.app --args -automation`, then write commands
(`ble`, `stimulus`, `output`, `nam <path>`, `name <text>`, `capture`, `status`, `reamp …`, `in1probe …`) to
`~/nam2nano-automation.txt`; progress is logged to `~/nam2nano-automation.log`. `Tools/reamp_compare`
compares reamp recordings of a capture with the model (1/3-octave shape per level, ESR).

## Hardware notes (firmware 2.3.0)

USB In 2 = CAPTURE IN (pre gain, always streamed); In 3/4 = processed OUT 1L/2R, digital zero while the
Nano plays its capture signal; USB Out 3 = reamp into INPUT; capture mode
mutes USB playback. In 1 = INPUT: with the OUT 2R → INPUT cable it carries the capture signal (OUTPUT LEVEL
set over BLE does not change it); on some starts it stays silent: the app checks and restarts.
BLE sanity (93): 0 = no/low signal, 1 = too hot, 2 = OK. The second half of the capture signal starts after
a random 0–86 ms gap: the real-time loop follows it by construction.

## Deviations from PLAN.md

See the "Implementation status" section of [PLAN.md](PLAN.md).

## Icon

`xcrun swift Tools/generate_icon.swift` (CoreGraphics, no dependencies) regenerates `AppIcon.appiconset`: a flat
white 1→3→1 neural network on a graphite squircle. The UI uses the macOS accent colour, no gradients.

## Licenses

NeuralAmpModelerCore © Steven Atkinson (MIT). BLE protocol based on the work of nano-cortex-editor
(MIT). Neural DSP and Nano Cortex are trademarks of their respective owners; this project is not
affiliated with them.
