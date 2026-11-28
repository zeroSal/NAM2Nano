# hw_probe — hardware probe daemon (development tool)

Small headless app used on 2026-11-26 to reverse-engineer the Nano Cortex USB/BLE behaviour in
capture mode, before the logic moved into NAM2Nano. It stays connected over BLE and executes
commands written to `~/n2n_cmd`, logging to `~/n2n_probe.log` and recording USB In 1–4 to
`~/n2nprobe/rec/<tag>_inN.wav`.

Build (on the Mac, from a copy in `~/n2nprobe`):

```bash
mkdir -p ~/n2nprobe && cp Tools/hw_probe/* NAM2Nano/Core/Bluetooth/NanoBLEProtocol.swift ~/n2nprobe/
cd ~/n2nprobe && mkdir -p N2NProbe.app/Contents/MacOS && cp Info.plist N2NProbe.app/Contents/
swiftc -swift-version 5 -O main.swift NanoBLEProtocol.swift -o N2NProbe.app/Contents/MacOS/N2NProbe
codesign -f -s - --entitlements ent.plist -o runtime N2NProbe.app
open N2NProbe.app        # Nano in BLE pairing first; allow mic/Bluetooth prompts
```

It must be launched with `open` (GUI session): processes started from SSH get no microphone
permission and CoreAudio returns silence.

Commands (one per line in `~/n2n_cmd`):

| Command | Effect |
|---|---|
| `devices`, `lat`, `state` | list CoreAudio devices / latencies, BLE state |
| `enter outlvl=N gain=N` / `exit` | fresh capture mode with levels / back to play mode |
| `levels secs=N` | per-channel USB input RMS |
| `rec secs=N tag=T` | record In 1–4 |
| `train secs=N tag=T outlvl=N gain=N [keep=1]` | start training and record (stimulus capture with OUT 2R → CAPTURE IN) |
| `hp tag=T dev=Cuffie vol=V outlvl gain` | play test signal (sines, ESS, long sine) on a Mac output, record In 2 |
| `playcap tag=T file=/abs.wav dev=… vol=… gain=N delay_ms=… latfr=… target=… othr=… gap=… secs=… keep=1` | start training and play a WAV locked to the In 3 marker, with one closed-loop correction in the gap |
| `wait secs=N` | wait for training done (msg 41) |
| `quit` | exit |

`hpplay.swift` is a standalone CLI that plays L / R / L+R / L−R tones on an output (used to
discover that a TRS→XLR cable is balanced).
