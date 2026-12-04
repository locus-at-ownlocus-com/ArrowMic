# ArrowMicKit

Directional voice pickup for iPhone, built on Apple's first-order Ambisonics (FOA) capture. The phone lies flat on a table. ArrowMicKit:

- finds where the talker is;
- picks up one of three patterns, like a USB podcast microphone;
- turns down voices from other directions.

| Mode | Pattern | For |
|---|---|---|
| `.solo` | narrow beam toward the arrow, plus an adaptive null and a voice gate | one person |
| `.duo` | figure-8 along the arrow axis | two people facing each other |
| `.group` | all directions, with noise and reverb reduction | a meeting around the phone |

## Requirements

- **iOS 26 or later.**
- **An iPhone that records Spatial Audio** (iPhone 16 or later; see Apple's "Models that record Spatial Audio"). Check `DirectionalMicrophone.isSupported` at run time.
- **`NSMicrophoneUsageDescription`** in your Info.plist.
- **The phone flat, screen up.** Angles are radians, clockwise from the phone's top edge.

## Install (Swift Package Manager)

The VAD model is included (`Sources/ArrowMicKit/Resources/silero_vad.mlmodelc`, 640 KB). `sh scripts/fetch-vad-model.sh` downloads it again from the source and checks SHA-256, if you want to verify it.

In Xcode, choose File › Add Package Dependencies and enter `https://github.com/locus-at-ownlocus-com/ArrowMic`. Or add it in Package.swift:

```swift
.package(url: "https://github.com/locus-at-ownlocus-com/ArrowMic", from: "1.0.0")
```

The public repo has a root `Package.swift` for this package. This folder's `Package.swift` describes the same package for local work (`.package(path:)`).

Then add the product to your target: `.product(name: "ArrowMicKit", package: "ArrowMic")`.

The Silero VAD model (MIT) ships inside your app, so include its notice (`ThirdPartyLicenses/silero-vad-LICENSE.txt`) in your app's acknowledgements.

`DOAEstimator`, `DOAFrame`, `TableFrame` and `Enhancer` are public for the test bench. They are not a stable API yet; integrate through `DirectionalMicrophone` or `FOAProcessor`.

## Use

```swift
import ArrowMicKit

let mic = DirectionalMicrophone()
mic.settings = PickupSettings(mode: .solo, focus: 0.75, azimuth: 0, voiceOnly: true)
mic.onFrame = { frame in
    // On the capture queue:
    //   frame.enhanced      enhanced mono audio
    //   frame.original      omni audio, for A/B
    //   frame.voiceAzimuth  talker direction, or nil
    //   frame.isSpeech      speech detected
}
try await mic.start()
try mic.startRecording(to: enhancedURL, originalURL: originalURL)   // 16-bit WAV
// ...
mic.stopRecording()
mic.stop()
```

Change settings at any time; this is thread safe:

```swift
mic.settings.mode = .duo
mic.settings.focus = 1.0        // 0 = natural (plain beam) … 1 = strongest
mic.settings.autoFollow = true  // solo: aim follows the talker
```

Already capturing audio, or processing a file? Use the DSP alone:

```swift
let p = FOAProcessor(sampleRate: 48_000)   // ACN/SN3D input: W, Y, Z, X
let block = p.process(w: w, y: y, z: z, x: x)
// block.enhanced, block.voiceAzimuth, block.isSpeech
```

## Calibration

`DeviceCalibration.current` looks up the phone model. Only these models are measured:

| Model | Identifier | zGain |
|---|---|---|
| iPhone 16 Pro | iPhone17,1 | 0.875 |

Any other model gets a neutral value with `isCalibrated == false`. It still works, but direction is less accurate toward the sides. To add a model, run one rotation with a fixed speaker and gyro truth, then fit Z/Y over 300–1150 Hz.

## Measured on an iPhone 16 Pro

One room. Truth comes from the gyro or from positions confirmed by the tester.

| Measure | Result |
|---|---|
| Talker direction | median about 3–12° error; reads about 6–7° off across positions in rotation runs |
| Voice from behind, cut relative to the target (`.solo`, default focus 0.75) | about −23 dB |
| Same, focus 1 | about −35 dB |
| Target talking alone, level change | about −2 dB |
| Usable beam width | about ±45° |
| Latency | 1024 samples (21 ms at 48 kHz) |
| Compute | under 1 % of one core (Mac measurement) |

## Limits

- Above about 1.2 kHz the iPhone's mic spacing gives no per-band direction. With two people talking at the same time, the off-beam talker's "s" sounds are not separated.
- A hand or arm close to the phone can flip front and back.
- The adaptive null needs about 0.2 s to re-aim at a side talker who moves.
- A target who starts talking right after a side talker can lose about 50 ms at onset.
- Only the iPhone 16 Pro is calibrated.

## License notes

The included `silero_vad.mlmodelc` (also downloadable with `scripts/fetch-vad-model.sh`) is Silero VAD v6.2.1 (MIT), CoreML export by aufklarer (Hugging Face `aufklarer/Silero-VAD-v6.2.1-CoreML`).
