# NAM2Nano — pending work

> **State (2026-11-28):** captures **sound like the `.nam`** at every input level (reamp analysis and A/B
> listening). The capture runs as a **real-time loop**, like a DAW with the NAM plugin, and needs a patch
> cable **OUT 2R → INPUT** during the capture. All work is **uncommitted** on `main`.

## How it works

* **Cables during a capture:** Mac headphone jack → CAPTURE IN, and **OUT 2R → INPUT** (guitar unplugged).
  Remove OUT 2R → INPUT afterwards: in play mode the Nano's output feeds back into its input.
* **Capture (real-time loop):** OUT 2R carries the Nano's capture signal; through the cable it reaches INPUT
  and **USB In 1** (level unaffected by OUTPUT LEVEL set over BLE; 64 samples later than the In 2 recording,
  residual vs `stimulus.f32` ≈ −50 dB). `RealtimeCaptureLoop` runs it live: private aggregate device
  (Nano = clock, Mac output drift-compensated) → NAM engine (input trim, output −24 dB) → DC blocker →
  1024-tap linear-phase FIR (inverse of the measured headphone → CAPTURE IN response) → `outputScale` →
  drive mode (balanced L/−L) → **Mac headphone jack → CAPTURE IN**. The Nano's random gap before the second
  half of its signal (0–86 ms) is followed by construction.
* **Start check:** with the cable in, In 1 lacked the capture signal on some starts (seen strictly
  alternating over 7 cancelled starts; those starts also show In 1 + In 2 at exact zero for ~0.25–4 s around
  the start). `CaptureSession` looks for the start of the capture signal on In 1 (correlation > 0.9 within
  5 s); if missing it sends EXIT and starts again (max 3 attempts; EXIT works before training). Without the
  cable all attempts fail with a message asking for it.
* **Gain staging:** the stored capture signal (`stimulus.f32`) is rendered offline per model
  (`PlaybackPreparer`): its peak fixes `outputScale` and the CAPTURE IN gain; the render is also the reference
  for the loop-latency measurement.
* **Capture signal structure:** 100 Hz tone + sweep (0–1 s), silence to 2 s, DI-like material + sweeps to
  ≈29 s, two noise **level ramps** ≈29–39 s and 39–49 s, then digital mute.
* **USB:** In 1 = INPUT, In 2 = CAPTURE IN pre-gain, In 3/4 = Nano output (digital zero once the capture
  signal starts: In 3 edge = start marker), In 5–8 silent. USB Out 3 → INPUT (reamp, play mode).
* **Listen & A/B window** (⌘L): guitar → Nano → USB In 1 → NAM (Gateway AU out of process, or built-in
  engine) → Mac output, switchable against the Nano output (In 3/4).

## Results (Peavey Invective MH Lead Ch Boosted Metal Baritone)

Reamp `reamp 2 15 0,-6,-12,-18,-24` + `Tools/reamp_compare` (1/3-octave shape Nano − NAM, each normalised
at 1 kHz; ESR after alignment and best gain):

| capture | level | 63 Hz | 125 | 4k | 8k | 12.8k | ESR | rms drop 0 → −24 dB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| "Peavey Test Claude" (old open loop) | −24 dB | +6.4 | +6.9 | −6.5 | −13.6 | −19.5 | 0.94 | 6.5 dB (NAM 1.4) |
| **"Peavey RT" (real-time loop)** | −24 dB | −1.0 | +1.2 | −0.3 | −0.5 | −0.9 | 0.18 | 1.5 dB (NAM 1.4) |

Within ±1.8 dB at every level. Loop latency 1068 ± 1 samples (22.3 ms: FIR 512 + USB/buffers), constant over
the whole signal (no drift), 0 xruns, CPU ≤ 46 %. Verified again after the code cleanup ("Peavey RT check":
first attempt, latency 1067, Nano gap +21 ms followed, 0 xruns). The old open-loop playback failed because the level ramps
(second half) were misaligned by the Nano's random gap; that code has been removed.

## Pending

### 1. One cable instead of two for the capture signal

`stimulus.f32` is recorded once via a cable OUT 2R → CAPTURE IN (step 3A), starting on the In 3 marker. With
the OUT 2R → INPUT cable already needed for captures, the recording could come from In 1 instead (same signal,
level checked equal), dropping step 3A's cable swap and the In 3 marker. The wizard diagrams (step 6) do not
draw the OUT 2R → INPUT cable yet; only the texts mention it.

### 2. Input level reference (unverified)

`stimulusReferenceDBu` (+10 dBu = CAPTURE IN max) maps the capture signal to dBu for models with
`input_level_dbu`; the Listen window feeds NAM with In 1 × trim, assuming the Nano DI scale ≈ capture-signal
scale. Check with a model that has `input_level_dbu` (best-match render gain should equal the reamp level).

### 3. Marker needs a non-silent In 3 (stimulus recording only)

Captures no longer use the In 3 marker. The stimulus recording (step 3A) still does: a preset with a noise
gate makes In 3 digital zero → it aborts with a message. Solved by §1.

### 4. Minor / unverified

* Why some starts lack the capture signal on In 1 (with long zeros on In 1 + In 2) is unknown; the restart
  handles it. An earlier analysis wrongly read In 1 as an internal digital copy: the OUT 2R → INPUT cable had
  been plugged in unnoticed (without it In 1 never carries the signal, verified after a power cycle).
* Capture name max length (32) is a guess; slot assignment (80/81) never exercised.
* Headphone-path tilt (+3 dB LF / −6.6 dB HF vs 1 kHz) is compensated; origin unknown. The TRS→XLR plug
  was not fully inserted (one leg only): recalibrate step 3 with the plug fully in (expect L−R, +6 dB).
* Gateway reads only plain WAV IRs (PCM/float, no WAVE_FORMAT_EXTENSIBLE, no AIFF renamed to .wav).
* Signing: ad-hoc build; a real identity is needed for distribution (TCC grants, plugin hosting).
* Commit (ask the user first; no AI attribution in commits), then README screenshots.

## Handoff

* **Build:** `Scripts/build_cli.sh` → `build/NAM2Nano.app` (Command Line Tools only, 26.x SDK).
* **Automation:** quit the app, `open build/NAM2Nano.app --args -automation`, commands one per line in
  `~/nam2nano-automation.txt`, log `~/nam2nano-automation.log`: `status`, `ble`, `stimulus`, `output`,
  `nam <abs path>`, `name <text>`, `capture` (logs In 1 analysis + loop latency), `goto <0-5>`, `drivetest`,
  `listen`, `listenstat [s]`, `plugin`, `source nam|nano|dry`, `reamp <startSec> <durSec> <gainDB,…>`
  (capture-signal segment → USB Out 3, records In 1–4 to `diagnostics/reamp_<gain>_in<N>.wav`; Nano in play
  mode, capture preset, no gate/IR, **OUT 2R → INPUT unplugged**: it feeds back), `in1probe <dB|keep> [ch]` (capture mode,
  12 s of capture signal, logs levels of In 2 + channel `ch`, EXIT before training), `quit`.
* **Reamp analysis:** `xcrun swiftc -O Tools/reamp_compare/main.swift -o Tools/reamp_compare/reamp_compare`,
  then `reamp_compare <model.nam> <dir with reamp_*.wav> 0,-6,-12,-18,-24` (uses `Tools/nam_render`; NAM input
  = `reamp_input.wav` × level, In 1 is silent during a reamp).
* **Diagnostics per capture** (`Application Support/NAM2Nano/diagnostics/`): `last-capture-in1.wav/.json`
  (In 1 + per-second offsets), `last-capture-in2.wav` (CAPTURE IN), `last-capture.json` (attempt, In 1 onset,
  loop latency, CPU, xruns, scale, gain).
* BLE pairing (hold both footswitches) is needed after every app launch. Audio tools must be launched
  with `open` (plain SSH/terminal processes get no microphone permission → silence).
* **Plugin:** Gateway 1.0.1 in `~/Library/Audio/Plug-Ins/Components` (notarized; `aufx/72RG/AAMa`).
  The AU hosting service is sandboxed: models are copied to `Application Support/NAM2Nano/models/`.
* **Data:** `~/Library/Application Support/NAM2Nano/` (stimulus, output calibration, `diagnostics/` incl.
  `reamp_PeaveyRT/`, `reamp_PeaveyTestClaude/`). Test model:
  `~/Downloads/Peavey Invective MH Lead Ch Boosted Metal Baritone.nam`.
* **Hardware state:** headphone jack → CAPTURE IN, OUT 2R → INPUT. Captures on the pedal: "Peavey RT" and
  "Peavey RT check" (real-time, good; keep "Peavey RT"); older open-loop ones: "Invective MH Boosted", "Invective MH v2", "Invective MH v3",
  "Peavey Test Claude", "In1 Test", plus one with an empty name (test leftover, delete).
