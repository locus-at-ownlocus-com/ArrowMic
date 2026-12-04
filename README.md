<p align="center">
  <img src="design/app-icons/app-icon-1024.png" width="128" height="128" alt="ArrowMic app icon">
</p>

<h1 align="center">ArrowMic</h1>

<p align="center"><b>Your iPhone is the desk mic.</b><br>
Point the arrow at the person who talks. ArrowMic records that voice and turns down the rest.</p>

<p align="center">
  <a href="https://www.ownlocus.com/arrowmic"><b>Website</b></a> ·
  <a href="https://testflight.apple.com/join/QpCmfPmS"><b>Try the free beta (TestFlight)</b></a> ·
  <a href="https://www.ownlocus.com/arrowmic/faq">FAQ</a> ·
  <a href="https://x.com/ownlocus">@ownlocus on X</a>
</p>

<p align="center">
  Engine: <a href="ArrowMicKit"><b>ArrowMicKit</b></a> (Swift package) · App: <a href="App/ArrowMic">App/ArrowMic</a> (SwiftUI) · <a href="LICENSE.md">PolyForm Noncommercial</a> (source-available)
</p>

---

## Hear it (sound on)

| One person vs. two people (0:47) | The arrow follows the voice (1:23) |
|:---:|:---:|
| [<img src="docs/demo/demo-2-poster.jpg" width="420" alt="Demo: iPhone between two laptops, voice on the left, music on the right">](docs/demo/ArrowMic-demo-2-one-vs-two.mp4) | [<img src="docs/demo/demo-1-poster.jpg" width="200" alt="Demo: ArrowMic on an iPhone in front of a laptop playing a video">](docs/demo/ArrowMic-demo-1-arrow-follows.mp4) |
| Voice on the left, music on the right. First the room sound, then **One person** (voice kept, music turned down), then **Two people** (both kept). The ArrowMic audio was recorded in the same setup, just after filming. | A video plays on the laptop. The arrow keeps pointing at the sound while the phone is turned. |

The voice in both demos is a YouTube video playing on a laptop; in the one-person-vs-two-people demo the music plays from a second laptop. Tested on iPhone 16 Pro.

## What it is

ArrowMic turns an iPhone into a directional desk microphone. Lay the phone flat on the table, point the on-screen arrow at the talker, and record. The voice in front of the arrow stays clear; voices and noise from other directions are turned down.

No mic to buy, carry, plug in or charge. The phone you already have does it.

| Pattern | Picks up | For |
|---|---|---|
| **One person** | a narrow beam toward the arrow | interviews, lectures, voice notes |
| **Two people** | front and back (figure-8) | two people facing each other |
| **Group** | all around | a meeting at one table |

- **Focus:** from "More natural" to "More focused". More focus turns other voices down more.
- **Voice only:** turns down sounds that are not speech, such as typing and clatter.
- **Auto aim:** in One person, the arrow follows the talker.
- **Good files:** WAV, 44.1 kHz, 24-bit. Share with AirDrop, Messages, Mail or the Files app.
- **Screen off:** recording continues in the background and with the screen locked.
- **Private:** works offline. No account. No data collected. Recordings stay on your iPhone until you share them.

## Which iPhones can aim

Aiming uses Apple's 4-channel spatial audio (first-order Ambisonics). It is tested on **iPhone 16 Pro**. Apple lists the same four-microphone array on iPhone 16 Pro Max, 17 Pro, 17 Pro Max, 18 Pro and 18 Pro Max. Other iPhone 16 and later models also aim, but are not tested yet; the app says so at first launch. iPhone 15 and older record as a normal microphone.

## Get the app

- **Public beta:** [TestFlight](https://testflight.apple.com/join/QpCmfPmS), free.
- **App Store:** coming soon.
- **Price:** version 1.0 is free with no limits. From version 1.1, every recording up to 10 minutes is free, as many as you like; a one-time purchase removes the 10-minute limit. No subscription.

## How it works

The iPhone records 4-channel first-order Ambisonics (FOA) through AVFoundation. [`ArrowMicKit`](ArrowMicKit) turns those four channels into one steerable virtual microphone:

1. **Direction:** estimates where the talker is, from the FOA intensity in each short frame.
2. **Pattern:** forms a beam toward the arrow (One person), a figure-8 on the arrow axis (Two people) or an all-around pickup (Group). Focus sets how hard the other directions are turned down.
3. **Voice only:** a small voice-activity model ([Silero VAD](https://github.com/snakers4/silero-vad), MIT) gates sounds that are not speech.

The app (`App/ArrowMic`, SwiftUI) adds the recorder, the 44.1 kHz 24-bit WAV writer with crash repair, the recordings list and the pickup drawing.

## Repository layout

| Path | What |
|---|---|
| `App/ArrowMic` | the iPhone app (SwiftUI, XcodeGen project) |
| `ArrowMicKit` | the directional pickup engine (Swift package) |
| `App/ArrowMicDemo` | the engine test bench used during development |
| `docs/engine` | iPhone 16 Pro microphone layout, from Apple's drawings |

## Use the engine in your app

ArrowMicKit is a Swift package. In Xcode, choose File › Add Package Dependencies and enter this repository's URL, or in Package.swift:

```swift
.package(url: "https://github.com/locus-at-ownlocus-com/ArrowMic", from: "1.0.0")
```

Then add `.product(name: "ArrowMicKit", package: "ArrowMic")` to your target. The package version (1.0.0) is separate from the app version. The included Silero VAD model is MIT: include its notice in your app.

## Build from source

Needs Xcode 26 or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and an iPhone 16 Pro or newer Pro model for aiming (the Simulator runs the plain-microphone path).

```sh
cd App/ArrowMic
xcodegen generate
open ArrowMicApp.xcodeproj
```

Set your own team and bundle ID in `project.yml` before running on a device.

## License

ArrowMic is **source-available** under the [PolyForm Noncommercial License 1.0.0](LICENSE.md): free for personal use, study, research, and use by non-profits, schools and public bodies, as the license allows. It is not an OSI open source license, because it does not allow commercial use.

**Commercial use** needs a commercial license: [license@ownlocus.com](mailto:license@ownlocus.com).

The Jost font is under the SIL Open Font License 1.1 (`App/ArrowMic/Resources/Fonts/OFL.txt`). See [NOTICE](NOTICE) for third-party parts.

## Feedback

Bug reports and questions are welcome in [Issues](../../issues) or by email at [hello@ownlocus.com](mailto:hello@ownlocus.com). We are not taking pull requests yet.

## Follow

- Website: [ownlocus.com/arrowmic](https://www.ownlocus.com/arrowmic)
- X: [@ownlocus](https://x.com/ownlocus)

ArrowMic is made by Communication Geometry LLC, the team behind [Locus](https://www.ownlocus.com).
