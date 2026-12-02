import AVFoundation
import Combine
import SwiftUI
import UIKit
import ArrowMicKit

/// Owns the audio source, the pickup settings, the level meter and recording state.
@MainActor
final class AppModel: ObservableObject {
    // Pickup settings (drive the kit and the drawing).
    @Published var mode: PickupMode = .solo { didSet { push() } }
    @Published var focus: Double = 0.75 { didSet { push() } }
    /// Aim in degrees, clockwise from the phone top, 0..<360.
    @Published var aimDeg: Double = 0 { didSet { push() } }
    @Published var voiceOnly = true { didSet { push() } }
    @Published var autoAim = false { didSet { push() } }

    // State.
    @Published private(set) var level: Double = 0          // 0…1 for the 24-segment meter
    @Published private(set) var isRunning = false
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var justSaved = false
    @Published private(set) var canAim = false
    @Published var errorText: String?
    @Published var recordings: [Recording] = []
    @Published var warning: SupportGroup?
    @Published var playingID: String?
    /// Why the upgrade sheet is open (nil = closed).
    @Published var upgrade: UpgradeReason?
    /// True after the one-time unlock. Set by the app from `Purchases`. Unlocking during a
    /// recording lifts the free limit at once, so that recording continues past 10:00.
    @Published var unlocked = false {
        didSet { if unlocked { sink.frameLimit = nil } }
    }

    @Published private(set) var supportGroup: SupportGroup
    let store: RecordingStore
    /// The one-time unlock. AppModel follows it directly (not through a view), so an unlock that
    /// arrives while the screen is off still lifts the limit of the running recording.
    let purchases: Purchases
    private var unlockWatch: AnyCancellable?
    private var source: AudioSource?
    private let sink = RecordingSink()
    private var activeID: String?
    private var recordStart: Date?
    private var timer: Timer?
    private var player: AVAudioPlayer?
    private let levelBox = LevelBox()
    private var observers: [NSObjectProtocol] = []
    private var lastFrames = 0
    private var lastGrowth = Date()

    /// Makes the two audio sources (injectable for tests).
    let makeKit: () -> AudioSource
    let makePlain: () -> AudioSource
    /// Set when the last error needs the Settings button (microphone permission).
    @Published private(set) var errorNeedsSettings = false

    init(store: RecordingStore = RecordingStore(),
         purchases: Purchases? = nil,
         makeKit: @escaping () -> AudioSource = { KitSource() },
         makePlain: @escaping () -> AudioSource = { PlainMicrophone() }) {
        self.store = store
        // Unit tests never touch StoreKit through the model; the app uses the real store.
        self.purchases = purchases ?? Purchases(fixedUnlock: ArrowMicApp.isUnitTestHost ? false : ArrowMicApp.debugUnlock)
        self.makeKit = makeKit
        self.makePlain = makePlain
        // The group is decided in start(), after microphone permission, from what actually runs.
        supportGroup = .tested
        store.repairAll()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ArrowMicDemoRecordings") { Self.seedDemo(store) }
        #endif
        recordings = store.list()
        unlockWatch = self.purchases.$isUnlocked.sink { [weak self] u in self?.unlocked = u }
        #if DEBUG
        // Device checks without UI automation: -ArrowMicAim <deg> -ArrowMicFocus <0…1> -ArrowMicMode solo|duo|group
        let args = ProcessInfo.processInfo.arguments
        func arg(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        if let a = arg("-ArrowMicAim").flatMap(Double.init) { aimDeg = a }
        if let f = arg("-ArrowMicFocus").flatMap(Double.init) { focus = f }
        if let m = arg("-ArrowMicMode") { mode = ["solo": .solo, "duo": .duo, "group": .group][m] ?? mode }
        #endif
    }

    private func showWarningIfNeeded() {
        if supportGroup.warns && !UserDefaults.standard.bool(forKey: Self.warnKey(supportGroup)) {
            warning = supportGroup
        }
    }

    static func warnKey(_ g: SupportGroup) -> String { "warningShown." + g.rawValue }

    /// Calls, Siri or another app taking the microphone: save what was recorded, say why,
    /// and restart the microphone when the interruption ends.
    private func observeInterruptions() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    let wasRecording = self.isRecording
                    if wasRecording { self.stopRecording() }
                    // Always tear the source down: iOS does not promise an .ended event,
                    // and the next foreground start must open the microphone again.
                    self.teardownSource()
                    if wasRecording {
                        let m = String(localized: "Recording stopped because a call or another app used the microphone. What was recorded is saved.")
                        self.errorText = m
                        self.autoStopMessage = m
                    }
                case .ended:
                    self.restartAudio()
                @unknown default: break
                }
            }
        })
    }

    /// True while the app is on screen. The microphone runs in the background only while recording.
    var isForeground = true
    /// Last automatic-stop message; a later start error is added to it, not put in its place.
    private var autoStopMessage: String?
    private var kitRetried = false

    private func teardownSource() {
        source?.stop(); source = nil; isRunning = false; level = 0
    }

    private func restartAudio() {
        guard !isRecording else { return }
        teardownSource()
        guard isForeground, !errorNeedsSettings else { return }   // the next .active starts it
        Task { await start() }
    }

    /// A recording ended without the user (interruption, watchdog, write error, size limit):
    /// in the background, also release the microphone.
    private func autoStopped(_ message: String) {
        stopRecording()
        errorText = message
        autoStopMessage = message
        if !isForeground { stopAudio() }
    }

    /// Frames a free recording may hold (exactly the free limit at 44.1 kHz); nil when unlocked.
    var freeFrameLimit: Int? { unlocked ? nil : Purchases.freeLimitSeconds * 44_100 }

    /// The free limit ended a recording: save it, offer the unlock, and in the background
    /// release the microphone as for any automatic stop.
    private func freeLimitStopped() {
        stopRecording()
        elapsed = Double(Purchases.freeLimitSeconds)          // the file is exactly 10:00
        // Offer the unlock only if still locked, and not over a write-error alert.
        if !unlocked, errorText == nil { upgrade = .limitReached }
        if !isForeground { stopAudio() }
    }

    /// Called when the app comes to the screen.
    func becameActive() async {
        isForeground = true
        // Files app changes (delete, rename) while ArrowMic was away show up at once.
        recordings = store.list(excluding: activeID)
        // After a kit error that was not "no FOA", try the kit again once per launch, never during a recording.
        if source != nil, !isRecording, !kitRetried, !canAim, supportGroup != .cannotAim, !Self.debugShowsAim {
            kitRetried = true
            teardownSource()
        }
        await start()
    }

    /// Called when the app leaves the screen.
    func enteredBackground() {
        isForeground = false
        stopPlayback()                 // product rule: playback does not continue in the background
        if !isRecording { stopAudio() }
    }

    /// Debug builds only: `-ArrowMicShowAim` draws the aiming UI on the plain microphone
    /// (for Simulator screenshots). Audio is still the plain mic; nothing is aimed.
    static var debugShowsAim: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-ArrowMicShowAim")
        #else
        return false
        #endif
    }

    func dismissWarning() {
        if let w = warning { UserDefaults.standard.set(true, forKey: Self.warnKey(w)) }
        warning = nil
    }

    // MARK: Audio

    private var starting = false

    private var wantsAudio = false

    func start() async {
        observeInterruptions()
        wantsAudio = true
        guard source == nil, !starting else { return }
        starting = true
        defer { starting = false }
        let model = DeviceSupport.modelIdentifier()
        let kit = makeKit()
        do {
            try await kit.start()
            guard wantsAudio else { kit.stop(); return }       // went to the background meanwhile
            install(kit)
            canAim = true
            setGroup(DeviceSupport.group(foaSupported: true, model: model))
        } catch DirectionalMicError.permissionDenied {
            showPermissionError()
        } catch {
            // Only "no FOA on this iPhone" means it cannot aim. Any other kit error is reported,
            // and the plain microphone is used for now without changing the group or the warning.
            let noFOA: Bool
            if case DirectionalMicError.notSupported = error { noFOA = true } else { noFOA = false }
            if noFOA { setGroup(.cannotAim) } else { report(error.localizedDescription) }
            let plain = makePlain()
            do {
                try await plain.start()
                guard wantsAudio else { plain.stop(); return }
                install(plain)
                canAim = Self.debugShowsAim
            } catch DirectionalMicError.permissionDenied {
                showPermissionError()
            } catch {
                report(error.localizedDescription)
            }
        }
    }

    private func report(_ text: String) {
        // Keep the "what was recorded is saved" message; add start errors after it.
        if let prior = autoStopMessage, let cur = errorText, cur.hasPrefix(prior) { errorText = cur + "\n" + text } else { errorText = text }
    }

    private func setGroup(_ g: SupportGroup) {
        supportGroup = g
        showWarningIfNeeded()
    }

    private func showPermissionError() {
        report(String(localized: "Microphone access is off. Turn it on in Settings › ArrowMic."))
        errorNeedsSettings = true
    }

    func clearError() { errorText = nil; errorNeedsSettings = false; autoStopMessage = nil }

    /// Debug builds only: `-ArrowMicAutoRecord <seconds>` records once after audio starts
    /// (device checks without UI automation).
    private func debugAutoRecord() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-ArrowMicAutoRecord"), i + 1 < args.count, let secs = Double(args[i + 1]) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            startRecording()
            try? await Task.sleep(for: .seconds(secs))
            stopRecording()
        }
        #endif
    }

    private func install(_ s: AudioSource) {
        let sink = self.sink, box = levelBox
        s.onBlock = { [weak self] block in
            sink.write(block)
            if box.update(block.samples) {
                let lv = box.value, aim = block.aim
                Task { @MainActor in
                    guard let self else { return }
                    self.level = lv
                    if self.autoAim, self.mode == .solo, let a = aim {
                        let d = (Double(a) * 180 / .pi).truncatingRemainder(dividingBy: 360)
                        self.setAimSilently((d + 360).truncatingRemainder(dividingBy: 360))
                    }
                }
            }
        }
        source = s
        isRunning = true
        if errorNeedsSettings { clearError() }
        push()
        debugAutoRecord()
    }

    private var pushing = true
    private func setAimSilently(_ d: Double) { pushing = false; aimDeg = d; pushing = true }

    private func push() {
        guard pushing, let source else { return }
        source.apply(PickupSettings(mode: mode, focus: Float(focus), azimuth: Float(aimDeg * .pi / 180),
                                    voiceOnly: voiceOnly, autoFollow: autoAim && mode == .solo))
    }

    func stopAudio() {
        wantsAudio = false
        if isRecording { stopRecording() }
        source?.stop()
        source = nil
        isRunning = false
        level = 0
        // Tell other apps they may resume their audio once ArrowMic has let the microphone go.
        // The kit stops its capture session asynchronously, so deactivate a moment later.
        if !isForeground {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.isForeground, self.source == nil else { return }
                do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
                catch { print("ArrowMic: audio session deactivation failed: \(error)") }
            }
        }
    }

    // MARK: Recording

    func toggleRecord() { isRecording ? stopRecording() : startRecording() }

    func startRecording() {
        guard isRunning, !isRecording else { return }
        stopPlayback()
        let id = store.newID()
        do {
            try sink.begin(url: store.folder.appendingPathComponent(id + ".wav"), frameLimit: freeFrameLimit)
        } catch {
            errorText = error.localizedDescription; return
        }
        activeID = id
        recordStart = Date()
        elapsed = 0
        justSaved = false
        isRecording = true
        UIApplication.shared.isIdleTimerDisabled = true
        lastFrames = 0; lastGrowth = Date()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let s = self.recordStart else { return }
                self.elapsed = Date().timeIntervalSince(s)
                if let e = self.sink.error { self.autoStopped(e.localizedDescription); return }
                if self.sink.reachedFrameLimit { self.freeLimitStopped(); return }
                if self.sink.isFull { self.autoStopped(String(localized: "Recording stopped at the maximum length (about 9 hours). What was recorded is saved.")); return }
                // Watchdog: the file stopped growing (capture ended without a notification).
                let f = self.sink.frames
                if f != self.lastFrames { self.lastFrames = f; self.lastGrowth = Date() }
                if self.elapsed > 3, Date().timeIntervalSince(self.lastGrowth) > 3 {
                    self.autoStopped(String(localized: "Recording stopped because the microphone stopped. What was recorded is saved."))
                    if self.isForeground { self.restartAudio() }      // the stalled source is not reused
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)      // keeps running while a list scrolls
        timer = t
    }

    func stopRecording() {
        guard isRecording, let id = activeID else { return }
        timer?.invalidate(); timer = nil
        let result = sink.end()
        if result.error != nil { Wav24Writer.repair(url: store.folder.appendingPathComponent(id + ".wav")) }
        isRecording = false
        UIApplication.shared.isIdleTimerDisabled = false
        let r = Recording(id: id, name: defaultName(), created: recordStart ?? Date(), duration: result.duration, mode: canAim ? modeKey(mode) : "plain")
        try? store.save(r)
        activeID = nil
        recordings = store.list()
        justSaved = true
        if let e = result.error { errorText = e.localizedDescription }
    }

    private func defaultName() -> String {
        let f = DateFormatter()
        f.dateStyle = .medium; f.timeStyle = .short
        return String(localized: "Recording") + " " + f.string(from: recordStart ?? Date())
    }

    func modeKey(_ m: PickupMode) -> String { ["solo", "duo", "group"][m.rawValue] }

    // MARK: Library

    func url(for r: Recording) -> URL { store.url(for: r) }

    func rename(_ r: Recording, to name: String) {
        try? store.rename(r, to: name)
        recordings = store.list(excluding: activeID)
    }

    func delete(_ r: Recording) {
        if playingID == r.id { stopPlayback() }
        try? store.delete(r)
        recordings = store.list(excluding: activeID)
    }

    func togglePlay(_ r: Recording) {
        if playingID == r.id { stopPlayback(); return }
        stopPlayback()
        do {
            player = try AVAudioPlayer(contentsOf: url(for: r))
            player?.play()
            playingID = r.id
        } catch {
            errorText = error.localizedDescription
        }
    }

    func stopPlayback() { player?.stop(); player = nil; playingID = nil }
}

enum UpgradeReason: Identifiable {
    case limitReached, info
    var id: Self { self }
}

/// Peak meter shared with the audio queue. Publishes about 20 times a second.
final class LevelBox {
    private let lock = NSLock()
    private var acc: Double = 0
    private var n = 0
    private(set) var value: Double = 0

    /// Returns true when a new value is ready.
    func update(_ s: [Float]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        for x in s { let a = Double(abs(x)); if a > acc { acc = a } }   // peak, so clipping shows red
        n += s.count
        guard n >= 2400 else { return false }
        let peak = acc
        acc = 0; n = 0
        let db = 20 * log10(max(peak, 1e-6))         // −60 dBFS … 0 dBFS (peak) → 0 … 1
        value = max(0, min(1, (db + 60) / 60))
        return true
    }
}


#if DEBUG
extension AppModel {
    /// Screenshot data only (debug builds): three short recordings with names.
    static func seedDemo(_ store: RecordingStore) {
        guard store.list().isEmpty else { return }
        let items: [(String, String, Double, String)] = [
            ("Interview · Anna", "solo", 754, "ArrowMic-demo-1"),
            ("Team standup", "group", 1265, "ArrowMic-demo-2"),
            ("Two of us, café", "duo", 2140, "ArrowMic-demo-3")]
        for (i, it) in items.enumerated() {
            let url = store.folder.appendingPathComponent(it.3 + ".wav")
            if let w = try? Wav24Writer(url: url) {
                try? w.append((0..<44_100).map { Float(0.2 * sin(Double($0) * 0.05)) })
                try? w.close()
            }
            try? store.save(Recording(id: it.3, name: it.0, created: Date().addingTimeInterval(-Double(i) * 86_400 - 3_600),
                                      duration: it.2, mode: it.1))
        }
    }
}
#endif
