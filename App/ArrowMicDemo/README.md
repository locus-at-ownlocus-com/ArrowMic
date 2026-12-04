# Arrow Mic demo app (engine test bench)

This is the iPhone test app the ArrowMicKit engine was developed with. It covers:
- the three pickup modes, Focus, voice only and auto aim;
- record, then play back the original or the enhanced version.

It also has engine test modes, chosen with a launch argument:

| Argument | What it does |
|---|---|
| `--probe` | Rotation run. A red arrow shows where to turn; the gyro angle is logged. |
| `--voice-test` | Mac speaks at 12 o'clock, then the tester at 6 o'clock. |
| `--voice-cal` | Guided talking positions. |
| `--quiet-test` | 30 s of silence. |
| `--rec-test <mode> <deg> <s> <focus>` | Scripted recording. |

Each recording also writes the raw 4-channel FOA and a per-hop CSV to `Documents/raw/`. The CSV holds the direction, the truth angle, the gyro yaw, the settings and the VAD state.

Build steps:
1. (Optional) `sh ../../ArrowMicKit/scripts/fetch-vad-model.sh` re-downloads the included VAD model and checks SHA-256.
2. `xcodegen generate`
3. Open `ArrowMic.xcodeproj` and run it on an iPhone 16 or later. Set your own team and bundle ID in `project.yml` first.

The test bench interface is in Chinese; it is a development tool, not the product.

The product app is `App/ArrowMic`. This test bench is not the product.
