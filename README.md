# Bring to Nano

![icon](BringToNano/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png)

A macOS app that turns **Neural Amp Modeler (`.nam`)** models into captures on the **Neural DSP Nano Cortex**,
with no DAW and no audio interface. The Mac plays the Nano's capture signal through the model in real time,
so the capture matches the `.nam` at every level.

A guided wizard takes you through it: USB → Bluetooth → calibration → `.nam` file → metadata → capture.

The **Tone Browser** (⌘T) plays TONE3000 tones live: sign in, pick a tone, click a model and play the guitar
into the Nano; **Bring to Nano** sends the model to the wizard. Powered by [TONE3000](https://www.tone3000.com).

## Requirements

- macOS 14 Sonoma or later
- Nano Cortex (firmware 2.3.0) connected over USB, Bluetooth on
- Two cables:
  - **Mac headphone jack → CAPTURE IN** (3.5 mm to 6.35 mm jack, or to XLR)
  - **OUT 2R → INPUT**, a short jack cable for captures only. Remove it afterwards: in play mode it feeds back.

On first launch, allow microphone access: macOS treats the Nano's USB audio as a microphone. Nothing is recorded.

## Build

```bash
brew install xcodegen
./Scripts/bootstrap.sh       # fetches NeuralAmpModelerCore + Eigen, generates the Xcode project
open BringToNano.xcodeproj
```

Without Xcode (Command Line Tools only):

```bash
./Scripts/bootstrap.sh
./Scripts/build_cli.sh       # → build/BringToNano.app
```

Architecture, tests and hardware notes: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## License

NeuralAmpModelerCore © Steven Atkinson (MIT). BLE protocol based on the work of nano-cortex-editor (MIT).

Neural DSP and Nano Cortex are trademarks of their respective owners. This project is not affiliated with them.
