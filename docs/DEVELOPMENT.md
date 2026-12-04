# Development notes

## Engine test

Offline test of the C++ engine (also runs on Linux):

```bash
Tools/engine_test/build.sh                      # uses the ThirdParty/ copy created by bootstrap
Tools/engine_test/build/engine_test path/to/*.nam
```

It checks: the 48k↔44.1k/96k resampler (0.00 dB gain, SNR > 84 dB, zero jitter), pink-noise
calibration, loading/processing of every `.nam` passed in (A1, A2, LSTM, Slimmable, condition DSP),
zero underruns, and model hot-swap while rendering (also clean under ThreadSanitizer).

## Checks

```bash
Scripts/check.sh               # syntax: Swift, shell, plists, JSON, project.yml
Scripts/lint.sh                # swift-format code rules (.swift-format); layout findings are ignored
npx markdownlint-cli2          # Markdown (.markdownlint-cli2.jsonc)
shellcheck release.sh Scripts/*.sh Tools/*/build.sh
```

GitHub Actions (`.github/workflows/ci.yml`) runs them, plus the engine test, on every push to `main` or
`staging` and on pull requests.

## Release

From `staging`, run `./release.sh`: it asks for the new version (X.Y.Z), writes it to `version.json` and
`project.yml`, commits, pushes and pushes the tag. The tag pipeline checks that the tag matches `version.json`,
builds `BringToNano.app` (ad-hoc signed, not notarized) and publishes it as a zip in a GitHub release.
Then merge `staging` into `main`.

## Architecture

| Area | File | Notes |
| --- | --- | --- |
| App / state machine | `App/AppState.swift`, `App/AppSettings.swift` | `@Observable`; a step unlocks only after its check passes |
| USB / CoreAudio | `Core/Audio/AudioDeviceMonitor.swift` | Nano + output device (built-in headphones by default) |
| Audio engines | `Core/Audio/NanoAudioEngine.swift` | Nano input AUHAL + `OutputPlayer` on the Mac output (calibration) |
| Link | `Core/Capture/Link/CaptureLink.{h,cpp}` | frame counters, In 2 + In 1 recorder, test playback |
| Calibration | `Core/Capture/CaptureCalibrator.swift` | capture-mode control, capture-signal recording from In 1, output path (wiring, polarity, level, response, drift) |
| Gain staging | `Core/Capture/PlaybackPreparer.swift`, `Core/NAM/NAMProcessorBridge.mm` | offline NAM render of the capture signal → output scale, CAPTURE IN gain, path-EQ FIR |
| Real-time loop | `Core/Capture/RealtimeCaptureLoop.swift`, `Core/Listen/LiveMonitor.mm` | private aggregate (Nano clock, output drift-compensated): In 1 → NAM → DC block → FIR → scale → L/−L |
| Capture | `Core/Capture/CaptureSession.swift`, `Core/Capture/In1Probe.swift` | loop → capture mode → In 1 check (restart if missing) → training → save; diagnostics |
| Listen & A/B | `Core/Listen/{ListenController,NAMPluginHost}.swift` | guitar → NAM (Gateway AU out of process, or built-in engine) vs the Nano |
| Tone Browser | `Core/Tone3000/*`, `Views/ToneBrowser/*` | TONE3000 API v1: OAuth PKCE via ASWebAuthenticationSession (`bringtonano://callback`, publishable key only, tokens in the Keychain), search / favorites / Select, model downloaded on click to Application Support/BringToNano/tone3000 → built-in engine live (+ cab IR on the NAM path, loudness −18 dB) → wizard step 4 |
| DSP | `Core/DSP/SignalMath.swift`, `Core/NAM/Engine/*` | Accelerate FFT/correlation/resampler; NAM core engine |
| BLE | `Core/Bluetooth/NanoBLE{Manager,Protocol}.swift` | GATT A002, C304 write, C305 notify, minimal protobuf |
| UI | `Views/…` | wizard, animated diagrams, meters, BLE/USB monitors (Debug menu) |

## Automation

`open build/BringToNano.app --args -automation`, then write commands
(`ble`, `stimulus`, `output`, `nam <path>`, `name <text>`, `capture`, `status`, `reamp …`, `in1probe …`) to
`~/bringtonano-automation.txt`; progress is logged to `~/bringtonano-automation.log`. `Tools/reamp_compare`
compares reamp recordings of a capture with the model (1/3-octave shape per level, ESR).

## Hardware notes (firmware 2.3.0)

- USB In 1 = INPUT: with the OUT 2R → INPUT cable it carries the capture signal (OUTPUT LEVEL set over BLE
  does not change it); on some starts it stays silent: the app checks and restarts.
- USB In 2 = CAPTURE IN (pre gain, always streamed).
- USB In 3/4 = processed OUT 1L/2R, digital zero while the Nano plays its capture signal.
- USB Out 3 = reamp into INPUT. Capture mode mutes USB playback.
- BLE sanity (93): 0 = no/low signal, 1 = too hot, 2 = OK.
- Locked pedal (EXIT held 3 s toggles the lock): it still answers the state request but ignores "enter capture
  mode", so the state stays play mode; the app reports it as locked.
- The second half of the capture signal starts after a random 0–86 ms gap: the real-time loop follows it by
  construction.

## Icon

`xcrun swift Tools/generate_icon.swift` (CoreGraphics, no dependencies) regenerates `AppIcon.appiconset`: a flat
white 1→3→1 neural network on a graphite squircle. The UI uses the macOS accent colour, no gradients.
