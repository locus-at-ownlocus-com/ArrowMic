import AVFoundation
import CoreMotion
import Foundation
import ArrowMicKit
import simd
import UIKit

final class FOAEngine: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var status = "未启动"
    @Published var foaSupported = false
    @Published var channels = 0
    @Published var sampleRate = 0
    @Published var beamDb: Float = -80
    @Published var omniDb: Float = -80
    @Published var rejectionDb: Float = 0
    @Published var gate: Float = 0
    @Published var soundAzimuth: Float?
    @Published var isRunning = false
    @Published var isRecording = false
    @Published var isPlaying = false
    @Published var lastFileName: String?
    @Published var recordings: [URL] = []
    @Published var errorMessage: String?
    @Published var playbackTime: Double = 0
    @Published var playbackDuration: Double = 0
    @Published var chW: Float = -80
    @Published var chY: Float = -80
    @Published var chZ: Float = -80
    @Published var chX: Float = -80

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "com.ownlocus.arrowmic.capture")
    private let lock = NSLock()
    private var beam = Beamformer()
    private var lookAzimuth: Float = 0
    private var lookVector = SIMD3<Float>(0, 0, 1)
    private var sharpnessValue: Float = 4
    private var recordingFlag = false
    private var configured = false
    private var recordWriter: MonoWavWriter?
    private var origWriter: MonoWavWriter?
    // Directional pickup (Enhancer) state, set from the UI under `lock`.
    private var enhancer: Enhancer?
    private var speechGate: SpeechGate?
    private var modeQ: PickupMode = .solo
    private var focusQ: Float = 0.6
    private var voiceOnlyQ = true
    private var autoFollowQ = false
    private var pickupAzimuthQ: Float = 0
    /// The arrow the user set; auto-follow never overwrites it.
    private var userAzimuthQ: Float = 0
    @Published var outputDb: Float = -80
    @Published var speechNow = false
    /// Arrow direction while auto-follow moves it (nil = user controls it).
    @Published var followAzimuth: Float?
    /// Same gain on the enhanced and the original file, so A/B is fair.
    static let outputGainDb: Float = 6
    private var recordURL: URL?
    private var player: AVAudioPlayer?
    private var progressTimer: Timer?
    private var watchdog: Timer?
    private var selfTest = false
    private var lastBufferAt = Date()
    private var lastRestartAt = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    private var doaEst: DOAEstimator?
    private var rawWriter: FloatWavWriter?
    private var doaLog: FileHandle?
    private var recordFrames = 0
    private var probeStart: Date?
    private var probeTargetQ: Float?
    private var activeSteps: [(Double, Float?, String)] = []
    /// Gyro heading during recording, so direction truth does not depend on
    /// how exactly the phone was turned by hand.
    private let motion = CMMotionManager()
    private var yawQ: Double?
    @Published var probeTarget: Float?
    @Published var probeText: String?
    /// Calibration run: prep, then the phone turns 45° clockwise every step.
    static let probePrep: Double = 5
    static let probeStep: Double = 8
    static let probeSteps = 8

    func setPickup(mode: PickupMode, focus: Float, voiceOnly: Bool, autoFollow: Bool) {
        lock.lock()
        modeQ = mode
        focusQ = focus
        voiceOnlyQ = voiceOnly
        autoFollowQ = autoFollow
        // Leaving auto-follow (or one-person mode): aim back at the user's arrow.
        if !(autoFollow && mode == .solo) { pickupAzimuthQ = userAzimuthQ }
        lock.unlock()
        if !(autoFollow && mode == .solo) { followAzimuth = nil }
    }

    /// Original (omni) file recorded beside an enhanced file, for A/B.
    func originalURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("orig").appendingPathComponent(url.lastPathComponent)
    }

    func setAzimuth(_ value: Float) {
        lock.lock()
        pickupAzimuthQ = value
        userAzimuthQ = value
        lookAzimuth = value
        lookVector = Beamformer.tableLook(value)
        lock.unlock()
    }

    func setLookVector(_ value: SIMD3<Float>) {
        lock.lock()
        lookVector = simd_normalize(value)
        lock.unlock()
    }

    func setSharpness(_ value: Float) {
        lock.lock()
        sharpnessValue = value
        beam.sharpness = value
        lock.unlock()
    }

    func start() {
        errorMessage = nil
        loadRecordings()
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                guard granted else {
                    self.errorMessage = "没有麦克风权限"
                    self.status = "无权限"
                    return
                }
                self.startAfterPermission()
            }
        }
    }

    private func startAfterPermission() {
        do {
            try configureSession()
        } catch {
            errorMessage = error.localizedDescription
            status = "启动失败"
            return
        }
        if speechGate == nil {
            speechGate = try? SpeechGate()   // model bundled in ArrowMicKit
        }
        isRunning = true
        status = "正在启动…"
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1.0 / 50
            motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] m, _ in
                guard let self, let m else { return }
                self.lock.lock(); self.yawQ = m.attitude.yaw; self.lock.unlock()
            }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        listenForAudioEvents()
        startWatchdog()
        restartCapture()
        // Scripted A/B test: --rec-test <mode 0|1|2> <azimuth deg> <seconds> <focus>
        let args = ProcessInfo.processInfo.arguments
        if let k = args.firstIndex(of: "--rec-test"), args.count > k + 4,
           let m = Int(args[k + 1]).flatMap(PickupMode.init(rawValue:)),
           let az = Float(args[k + 2]), let secs = Double(args[k + 3]), let fc = Float(args[k + 4]) {
            setAzimuth(az * .pi / 180)
            setPickup(mode: m, focus: fc, voiceOnly: true, autoFollow: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.toggleRecord()
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
                    if self.isRecording { self.toggleRecord() }
                }
            }
        }
        // Guided voice test: the user talks from the top (12 o'clock), then from the
        // bottom (6 o'clock). The asked-for position is logged as target_deg.
        if ProcessInfo.processInfo.arguments.contains("--voice-cal") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.runVoiceTest(calibration: true) }
        }
        if ProcessInfo.processInfo.arguments.contains("--voice-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.runVoiceTest() }
        }
        if ProcessInfo.processInfo.arguments.contains("--quiet-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.probeText = "安静测试 30 秒：请不要说话"
                self.toggleRecord()
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                    if self.isRecording { self.toggleRecord() }
                    self.probeText = "安静测试完成"
                }
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--probe") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runProbe()
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--self-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runSelfTest()
            }
        }
    }

    func handleBecameActive() {
        if isRecording && chW < -90 {
            lock.lock()
            recordingFlag = false
            lock.unlock()
            isRecording = false
            finishRecordingOnQueue()
        }
        if isPlaying { return }
        restartCapture()
    }

    private func listenForAudioEvents() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = [
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let ended = raw.flatMap { AVAudioSession.InterruptionType(rawValue: $0) } == .ended
                if ended { self?.handleBecameActive() }
            },
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleBecameActive()
            }
        ]
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        lastBufferAt = Date()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, !self.isPlaying else { return }
            let silent = self.chW < -100
            let stalled = Date().timeIntervalSince(self.lastBufferAt) > 2
            if silent || stalled {
                self.restartCapture()
            }
        }
    }

    private func restartCapture() {
        guard Date().timeIntervalSince(lastRestartAt) > 2 else { return }
        lastRestartAt = Date()
        let sess = session
        queue.async {
            if sess.isRunning { sess.stopRunning() }
            sess.startRunning()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if sess.isRunning {
                    if !self.isRecording && !self.isPlaying {
                        self.status = self.foaSupported ? "FOA 4 声道" : "未拿到 FOA"
                    }
                } else {
                    self.status = "session 未运行"
                }
            }
        }
    }

    func stop() {
        stopPlayback()
        lock.lock()
        recordingFlag = false
        lock.unlock()
        isRecording = false
        finishRecordingOnQueue()
        let sess = session
        queue.async {
            if sess.isRunning { sess.stopRunning() }
        }
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = "已停止"
    }

    func toggleRecord() {
        if isPlaying { stopPlayback() }
        if isRecording {
            lock.lock()
            recordingFlag = false
            lock.unlock()
            isRecording = false
            finishRecordingOnQueue()
            status = foaSupported ? "FOA 4 声道" : status
        } else {
            lock.lock()
            recordingFlag = true
            lock.unlock()
            isRecording = true
            status = "录音中"
        }
    }

    func togglePlayback() {
        if isPlaying {
            stopPlayback()
            return
        }
        let url = recordings.first
        guard let url else {
            errorMessage = "还没有录音"
            return
        }
        play(url)
    }

    func play(_ url: URL) {
        errorMessage = nil
        if isRecording {
            lock.lock()
            recordingFlag = false
            lock.unlock()
            isRecording = false
        }
        tearDownPlayer()
        let sess = session
        queue.async { [weak self] in
            self?.closeWriterOnThisQueue()
            if sess.isRunning { sess.stopRunning() }
            var sessionError: String?
            do {
                try Self.activatePlaybackSession()
            } catch {
                sessionError = error.localizedDescription
            }
            DispatchQueue.main.async {
                if let sessionError {
                    self?.errorMessage = "回放会话: \(sessionError)"
                    self?.resumeCaptureAfterPlayback()
                    return
                }
                self?.startPlayer(url)
            }
        }
    }

    private static func activatePlaybackSession() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setActive(false, options: .notifyOthersOnDeactivation)
        // defaultToSpeaker is only legal with playAndRecord. Using it with
        // .playback returns OSStatus -50 (paramErr) and playback never starts.
        try audio.setCategory(.playback, mode: .default, options: [])
        try audio.setActive(true)
    }

    private func startPlayer(_ url: URL) {
        guard Self.isPlayableWAV(url) else {
            errorMessage = "录音文件不能播放（空或损坏）"
            resumeCaptureAfterPlayback()
            return
        }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.volume = 1
            p.prepareToPlay()
            player = p
            playbackDuration = p.duration
            playbackTime = 0
            guard p.play() else {
                errorMessage = "无法开始回放"
                tearDownPlayer()
                resumeCaptureAfterPlayback()
                return
            }
            isPlaying = true
            lastFileName = url.lastPathComponent
            status = String(format: "回放 %.1fs", p.duration)
            startProgressTimer()
            NSLog("ArrowMic play ok duration=%.3f file=%@", p.duration, url.lastPathComponent)
        } catch {
            errorMessage = "回放失败: \(error.localizedDescription)"
            NSLog("ArrowMic play fail %@", error.localizedDescription)
            resumeCaptureAfterPlayback()
        }
    }

    func stopPlayback() {
        let was = isPlaying
        tearDownPlayer()
        if was {
            resumeCaptureAfterPlayback()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSLog("ArrowMic play finished ok=%d", flag ? 1 : 0)
            self.tearDownPlayer()
            if self.selfTest {
                self.writeQA(["phase": "play-finished", "playOK": flag])
            }
            self.resumeCaptureAfterPlayback()
        }
    }

    func loadRecordings() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: docs,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        )) ?? []
        recordings = files
            .filter { url in
                Self.isPlayableWAV(url) && !url.lastPathComponent.hasPrefix("qa")
            }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return da > db
            }
        if lastFileName == nil || !(recordings.contains { $0.lastPathComponent == lastFileName }) {
            lastFileName = recordings.first?.lastPathComponent
        }
    }

    static func isPlayableWAV(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "wav",
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count > 44
        else { return false }
        guard String(bytes: data[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: data[8..<12], encoding: .ascii) == "WAVE"
        else { return false }
        var off = 12
        var pcm16 = false
        while off + 8 <= data.count {
            let cid = String(bytes: data[off..<off+4], encoding: .ascii) ?? ""
            let sz = Int(data.subdata(in: (off+4)..<(off+8)).withUnsafeBytes { $0.load(as: UInt32.self) })
            if cid == "fmt ", sz >= 16, off + 8 + 16 <= data.count {
                let fmt = data.subdata(in: (off+8)..<(off+10)).withUnsafeBytes { $0.load(as: UInt16.self) }
                let bits = data.subdata(in: (off+22)..<(off+24)).withUnsafeBytes { $0.load(as: UInt16.self) }
                pcm16 = fmt == 1 && bits == 16
            }
            if cid == "data" {
                let start = off + 8
                let n = min(sz, data.count - start) / 2
                guard n > 0, pcm16 else { break }
                var peak = 0
                let step = max(1, n / 8000)
                data.withUnsafeBytes { raw in
                    let s = raw.bindMemory(to: Int16.self)
                    let base = start / 2
                    var i = 0
                    while i < n {
                        peak = max(peak, abs(Int(s[base + i].littleEndian)))
                        i += step
                    }
                }
                return peak >= 100
            }
            off += 8 + sz
            if sz % 2 == 1 { off += 1 }
        }
        return false
    }

    private func resumeCaptureAfterPlayback() {
        do {
            try configureCaptureAudioSession()
        } catch {
            errorMessage = error.localizedDescription
            status = "回放后无法恢复录音"
            return
        }
        let sess = session
        queue.async { sess.startRunning() }
        status = foaSupported ? "FOA 4 声道" : status
    }

    private func configureCaptureAudioSession() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try audio.setPreferredSampleRate(48_000)
        try audio.setActive(true)
    }

    private func tearDownPlayer() {
        progressTimer?.invalidate()
        progressTimer = nil
        player?.stop()
        player = nil
        isPlaying = false
        playbackTime = 0
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, let p = self.player else { return }
            self.playbackTime = p.currentTime
            self.playbackDuration = p.duration
            if !p.isPlaying && self.isPlaying {
                self.tearDownPlayer()
                self.resumeCaptureAfterPlayback()
            }
        }
    }

    private func runSelfTest() {
        selfTest = true
        writeQA(["phase": "start", "foa": foaSupported, "running": isRunning])
        let looks: [SIMD3<Float>] = [
            SIMD3(0, 0, 1),
            SIMD3(0, -1, 0),
            SIMD3(1, 0, 0),
            SIMD3(-1, 0, 0)
        ]
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.setLookVector(looks[0])
            self.toggleRecord()
            self.writeQA(["phase": "recording-0", "look": "+Z"])
            self.stepPolar(looks: looks, index: 1)
        }
    }

    private func stepPolar(looks: [SIMD3<Float>], index: Int) {
        let names = ["+Z", "-Y", "+X", "-X"]
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self else { return }
            if index >= looks.count {
                self.toggleRecord()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard let rec = self.recordings.first else {
                        self.writeQA(["phase": "no-recording"])
                        return
                    }
                    let info = Self.wavStats(rec)
                    self.writeQA([
                        "phase": "play-polar",
                        "file": rec.lastPathComponent,
                        "peak": info.peak,
                        "rms": info.rms,
                        "seconds": info.seconds,
                        "W": self.chW, "Y": self.chY, "Z": self.chZ, "X": self.chX
                    ])
                    self.play(rec)
                }
                return
            }
            self.setLookVector(looks[index])
            self.writeQA(["phase": "recording-\(index)", "look": names[index]])
            self.stepPolar(looks: looks, index: index + 1)
        }
    }

    private func writeQA(_ extra: [String: Any]) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("qa.json")
        var body: [String: Any] = [
            "ts": Date().timeIntervalSince1970,
            "status": status,
            "error": errorMessage ?? "",
            "isPlaying": isPlaying,
            "isRecording": isRecording,
            "foa": foaSupported
        ]
        extra.forEach { body[$0.key] = $0.value }
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted]) {
            try? data.write(to: url)
        }
        NSLog("ArrowMic QA %@", extra["phase"] as? String ?? "")
    }

    static func writeTone(url: URL, seconds: Double, hz: Double, amplitude: Float) throws {
        let sr = 48_000.0
        let n = Int(seconds * sr)
        var samples = [Float](repeating: 0, count: n)
        for i in 0..<n {
            samples[i] = amplitude * sinf(Float(2 * Double.pi * hz * Double(i) / sr))
        }
        let w = try MonoWavWriter(url: url, sampleRate: sr)
        try w.append(samples)
        w.close()
    }

    static func wavStats(_ url: URL) -> (peak: Int, rms: Double, seconds: Double) {
        guard let data = try? Data(contentsOf: url), data.count > 44 else { return (0, 0, 0) }
        var off = 12
        var sr = 48000
        var payload = Data()
        while off + 8 <= data.count {
            let cid = String(bytes: data[off..<off+4], encoding: .ascii) ?? ""
            let sz = Int(data.subdata(in: (off+4)..<(off+8)).withUnsafeBytes { $0.load(as: UInt32.self) })
            if cid == "fmt ", sz >= 16 {
                sr = Int(data.subdata(in: (off+12)..<(off+16)).withUnsafeBytes { $0.load(as: UInt32.self) })
            }
            if cid == "data" {
                let end = min(data.count, off + 8 + sz)
                payload = data.subdata(in: (off+8)..<end)
                break
            }
            off += 8 + sz
            if sz % 2 == 1 { off += 1 }
        }
        let n = payload.count / 2
        guard n > 0 else { return (0, 0, 0) }
        var peak = 0
        var acc = 0.0
        payload.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<n {
                let v = Int(s[i].littleEndian)
                peak = max(peak, abs(v))
                acc += Double(v) * Double(v)
            }
        }
        return (peak, sqrt(acc / Double(n)), Double(n) / Double(max(sr, 1)))
    }

    private func configureSession() throws {
        guard !configured else { return }
        guard let mic = AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "ArrowMic", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有麦克风"])
        }
        let input = try AVCaptureDeviceInput(device: mic)
        let supported = input.isMultichannelAudioModeSupported(.firstOrderAmbisonics)
        foaSupported = supported
        guard supported else {
            throw NSError(domain: "ArrowMic", code: 2, userInfo: [NSLocalizedDescriptionKey: "这台 iPhone 不支持 FOA 捕获"])
        }
        session.beginConfiguration()
        session.automaticallyConfiguresApplicationAudioSession = true
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw NSError(domain: "ArrowMic", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法加入麦克风输入"])
        }
        session.addInput(input)
        input.multichannelAudioMode = .firstOrderAmbisonics
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw NSError(domain: "ArrowMic", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法加入音频输出"])
        }
        session.addOutput(output)
        output.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_HOA_ACN_SN3D | 4
        output.setSampleBufferDelegate(self, queue: queue)
        session.commitConfiguration()
        configured = true
    }

    private func finishRecordingOnQueue() {
        queue.async { [weak self] in
            self?.closeWriterOnThisQueue()
        }
    }

    private func closeWriterOnThisQueue() {
        let url = recordURL
        recordWriter?.close()
        recordWriter = nil
        origWriter?.close()
        origWriter = nil
        recordURL = nil
        rawWriter?.close()
        rawWriter = nil
        try? doaLog?.close()
        doaLog = nil
        recordFrames = 0
        DispatchQueue.main.async { [weak self] in
            guard let self, let url else { return }
            self.lastFileName = url.lastPathComponent
            self.loadRecordings()
        }
    }

    private func db(_ rms: Float) -> Float {
        20 * log10(max(rms, 1e-6))
    }
}

extension FOAEngine: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let planar = Self.acnPlanar(sampleBuffer) else { return }
        if enhancer == nil || enhancer?.sampleRate != planar.sampleRate {
            enhancer = Enhancer(sampleRate: planar.sampleRate)
        }
        if speechGate == nil {
            speechGate = try? SpeechGate()   // model bundled in ArrowMicKit
        }
        lock.lock()
        let mode = modeQ, focus = focusQ, voiceOnly = voiceOnlyQ, autoFollow = autoFollowQ
        var pickupAz = pickupAzimuthQ
        beam.sharpness = sharpnessValue
        let look = lookVector
        let frames = planar.frames
        var mono = [Float](repeating: 0, count: frames)
        let stats = planar.w.withUnsafeBufferPointer { wBuf in
            planar.y.withUnsafeBufferPointer { yBuf in
                planar.z.withUnsafeBufferPointer { zBuf in
                    planar.x.withUnsafeBufferPointer { xBuf in
                        mono.withUnsafeMutableBufferPointer { outBuf in
                            beam.process(
                                w: wBuf.baseAddress!,
                                y: yBuf.baseAddress!,
                                z: zBuf.baseAddress!,
                                x: xBuf.baseAddress!,
                                frames: frames,
                                look: look,
                                output: outBuf.baseAddress!
                            )
                        }
                    }
                }
            }
        }
        let rec = recordingFlag
        lock.unlock()

        if doaEst == nil || doaEst?.sampleRate != planar.sampleRate {
            doaEst = DOAEstimator(sampleRate: planar.sampleRate)
            doaEst?.gate = speechGate
        }
        let hops = doaEst!.push(w: planar.w, y: planar.y, z: planar.z, x: planar.x)
        let soundAz = doaEst!.last.shown
        let speech = speechGate?.isSpeech ?? true
        // Auto-follow (one person): the arrow goes to the talker the ball shows.
        let following = autoFollow && mode == .solo && soundAz != nil
        if following, let a = soundAz {
            pickupAz = a
            // Re-check under the lock: setPickup may have just turned follow off
            // and restored the user's arrow.
            lock.lock()
            if autoFollowQ && modeQ == .solo { pickupAzimuthQ = a } else { pickupAz = pickupAzimuthQ }
            lock.unlock()
        }
        let enh = enhancer!
        enh.mode = mode
        enh.focus = focus
        enh.voiceOnly = voiceOnly
        enh.speech = speech
        enh.azimuth = pickupAz
        let g = powf(10, Self.outputGainDb / 20)
        // Soft limiter (tanh) after a fixed gain; same on both files.
        let enhanced = enh.process(w: planar.w, y: planar.y, z: planar.z).map { tanhf(g * $0) }
        let original = planar.w.map { tanhf(g * $0) }
        var oAcc: Float = 0
        for v in enhanced { oAcc += v * v }
        let outLevel = db(sqrt(oAcc / Float(max(enhanced.count, 1))))
        lastBufferAt = Date()
        let bDb = db(stats.beamRms)
        let oDb = db(stats.omniRms)
        func rms(_ a: [Float]) -> Float {
            var s: Float = 0
            for v in a { s += v * v }
            return sqrt(s / max(Float(a.count), 1))
        }
        let wDb = db(rms(planar.w))
        let yDb = db(rms(planar.y))
        let zDb = db(rms(planar.z))
        let xDb = db(rms(planar.x))
        _ = mono
        if rec {
            write(mono: enhanced, sampleRate: planar.sampleRate)
            try? origWriter?.append(original)
            writeRaw(planar, hops: hops)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.channels = 4
            self.sampleRate = Int(planar.sampleRate)
            self.beamDb = bDb
            self.omniDb = oDb
            self.rejectionDb = oDb - bDb
            self.gate = stats.gate
            self.soundAzimuth = soundAz
            self.outputDb = outLevel
            self.speechNow = speech
            // Post only if auto-follow is still on (the user may have turned it off
            // while this buffer was being processed).
            self.lock.lock()
            let stillFollowing = self.autoFollowQ && self.modeQ == .solo
            self.lock.unlock()
            if following && stillFollowing { self.followAzimuth = pickupAz }
            self.chW = wDb
            self.chY = yDb
            self.chZ = zDb
            self.chX = xDb
            if self.status == "正在启动…" {
                self.status = "FOA 4 声道 · \(Int(planar.sampleRate)) Hz"
            }
        }
    }

    private func write(mono: [Float], sampleRate: Double) {
        if recordWriter == nil {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let stamp = Int(Date().timeIntervalSince1970)
            let name = "arrow-\(stamp).wav"
            let url = docs.appendingPathComponent(name)
            do {
                recordWriter = try MonoWavWriter(url: url, sampleRate: sampleRate)
                recordURL = url
                let o = originalURL(for: url)
                try FileManager.default.createDirectory(at: o.deletingLastPathComponent(), withIntermediateDirectories: true)
                origWriter = try MonoWavWriter(url: o, sampleRate: sampleRate)
                // Raw 4-channel FOA and the per-hop direction log sit beside
                // the beam file, so direction accuracy can be checked offline.
                let rawURL = docs.appendingPathComponent("raw").appendingPathComponent("foa-\(stamp).wav")
                try FileManager.default.createDirectory(at: rawURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                rawWriter = try FloatWavWriter(url: rawURL, sampleRate: sampleRate, channels: 4)
                let logURL = rawURL.deletingPathExtension().appendingPathExtension("csv")
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
                doaLog = try FileHandle(forWritingTo: logURL)
                doaLog?.write("t,raw_deg,conf,thr,shown_deg,target_deg,yaw_deg,mode,focus,aim_deg,voice_only,auto_follow,speech\n".data(using: .utf8)!)
                recordFrames = 0
            } catch {
                DispatchQueue.main.async { self.errorMessage = error.localizedDescription }
                return
            }
        }
        do {
            try recordWriter?.append(mono)
        } catch {
            DispatchQueue.main.async { self.errorMessage = error.localizedDescription }
        }
    }

    private func writeRaw(_ p: Planar, hops: [DOAFrame]) {
        guard let raw = rawWriter else { return }
        var inter = [Float](repeating: 0, count: p.frames * 4)
        for f in 0..<p.frames {
            inter[f * 4] = p.w[f]
            inter[f * 4 + 1] = p.y[f]
            inter[f * 4 + 2] = p.z[f]
            inter[f * 4 + 3] = p.x[f]
        }
        try? raw.append(interleaved: inter)
        let start = Double(recordFrames) / p.sampleRate
        recordFrames += p.frames
        let target = probeTargetOnQueue()
        lock.lock()
        let yaw = yawQ
        let settings = String(format: "%d,%.2f,%.1f,%d,%d", modeQ.rawValue, focusQ, pickupAzimuthQ * 180 / .pi, voiceOnlyQ ? 1 : 0, autoFollowQ ? 1 : 0)
        lock.unlock()
        let speechNowQ = speechGate?.isSpeech ?? true
        let yawText = yaw.map { String(format: "%.2f", $0 * 180 / .pi) } ?? ""
        var lines = ""
        for (i, h) in hops.enumerated() {
            // Hops finish inside this buffer; stamp them at its end, spaced by hop.
            let t = start + Double(p.frames) / p.sampleRate - Double(hops.count - 1 - i) * Double(doaEst?.hop ?? 512) / p.sampleRate
            func d(_ v: Float?) -> String { v.map { String(format: "%.1f", $0 * 180 / .pi) } ?? "" }
            lines += String(format: "%.4f,%@,%.4f,%.4f,%@,%@,%@,%@,%d\n", t, d(h.raw), h.confidence, h.threshold, d(h.shown), d(target), yawText, settings, speechNowQ ? 1 : 0)
        }
        doaLog?.write(lines.data(using: .utf8)!)
    }

    private func probeTargetOnQueue() -> Float? {
        lock.lock(); defer { lock.unlock() }
        return probeTargetQ
    }

    /// Steps: (seconds, target screen angle or nil, text).
    private static let voiceSteps: [(Double, Float?, String)] = [
        (3, nil, "准备：请安静，Mac 马上在顶部（12 点）说话"),
        (10, 0, "Mac 在顶部（12 点）说话，请安静"),
        (3, nil, "准备：轮到你，在底部（6 点）"),
        (10, .pi, "现在请你说话：在底部（6 点）"),
    ]

    /// Voice calibration: the user talks from 12, 3, 6 and 9 o'clock.
    private static let calSteps: [(Double, Float?, String)] = [
        (3, nil, "准备：请安静，Mac 马上在 12 点说话"),
        (10, 0, "Mac 在 12 点说话，请安静"),
        (6, nil, "准备：坐到 3 点（手机右边）"),
        (10, .pi / 2, "说话：3 点"),
        (6, nil, "停：移到 6 点（手机底部那边）"),
        (10, .pi, "说话：6 点"),
        (6, nil, "停：移到 9 点（手机左边）"),
        (10, -.pi / 2, "说话：9 点"),
    ]
    func runVoiceTest(calibration: Bool = false) {
        guard !isRecording else { return }
        activeSteps = calibration ? Self.calSteps : Self.voiceSteps
        toggleRecord()
        stepVoice(0)
    }

    private func stepVoice(_ i: Int) {
        guard i < activeSteps.count, isRecording else {
            probeTarget = nil
            probeText = "测试完成，谢谢"
            lock.lock(); probeTargetQ = nil; lock.unlock()
            if isRecording { toggleRecord() }
            return
        }
        let (secs, target, text) = activeSteps[i]
        probeTarget = target
        probeText = text
        lock.lock(); probeTargetQ = target; lock.unlock()
        let start = Date()
        func tick() {
            let left = secs - Date().timeIntervalSince(start)
            if left <= 0 { stepVoice(i + 1); return }
            probeText = text + String(format: "  %.0fs", left.rounded(.up))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { tick() }
        }
        tick()
    }

    /// `--probe`: record raw FOA while the screen asks the user to turn the
    /// phone so a red arrow points at the sound source. Truth goes to the CSV.
    func runProbe() {
        guard !isRecording else { return }
        toggleRecord()
        probeStart = Date()
        tickProbe()
    }

    private func tickProbe() {
        guard let start = probeStart else { return }
        let t = Date().timeIntervalSince(start)
        let total = Self.probePrep + Self.probeStep * Double(Self.probeSteps)
        if t >= total || !isRecording {
            probeStart = nil
            probeTarget = nil
            probeText = "校准完成"
            lock.lock(); probeTargetQ = nil; lock.unlock()
            if isRecording { toggleRecord() }
            return
        }
        let step = t < Self.probePrep ? 0 : min(Self.probeSteps - 1, Int((t - Self.probePrep) / Self.probeStep))
        // Phone turns clockwise by 45° per step, so the source moves counter-clockwise on screen.
        let target = TableFrame.wrap(-Float(step) * .pi / 4)
        let left = t < Self.probePrep ? Self.probePrep - t : Self.probeStep - (t - Self.probePrep).truncatingRemainder(dividingBy: Self.probeStep)
        probeTarget = target
        probeText = String(format: "第 %d/%d 步：转手机，让红箭头指向音箱  %.0fs", step + 1, Self.probeSteps, left)
        lock.lock(); probeTargetQ = target; lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.tickProbe() }
    }

    struct Planar {
        var w, y, z, x: [Float]
        var frames: Int
        var sampleRate: Double
    }

    static func acnPlanar(_ sb: CMSampleBuffer) -> Planar? {
        guard let fmt = sb.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee
        else { return nil }
        let ch = Int(asbd.mChannelsPerFrame)
        let frames = sb.numSamples
        guard ch == 4, frames > 0 else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var w = [Float](repeating: 0, count: frames)
        var y = [Float](repeating: 0, count: frames)
        var z = [Float](repeating: 0, count: frames)
        var x = [Float](repeating: 0, count: frames)
        var ok = false
        do {
            try sb.withAudioBufferList { abl, _ in
                if !didDumpFOA {
                    Self.dumpFOA(asbd: asbd, abl: abl, frames: frames, isFloat: isFloat, nonInterleaved: nonInterleaved)
                }
                if nonInterleaved {
                    let bufs = Array(abl)
                    guard bufs.count >= 4 else { return }
                    func copy(_ i: Int, into dst: inout [Float]) {
                        guard let data = bufs[i].mData else { return }
                        if isFloat && asbd.mBitsPerChannel == 32 {
                            let p = data.assumingMemoryBound(to: Float.self)
                            dst = Array(UnsafeBufferPointer(start: p, count: frames))
                        } else if asbd.mBitsPerChannel == 16 {
                            let p = data.assumingMemoryBound(to: Int16.self)
                            for f in 0..<frames { dst[f] = Float(p[f]) / 32768 }
                        }
                    }
                    copy(0, into: &w)
                    copy(1, into: &y)
                    copy(2, into: &z)
                    copy(3, into: &x)
                    ok = true
                } else {
                    guard let data = abl[0].mData else { return }
                    if isFloat && asbd.mBitsPerChannel == 32 {
                        let p = data.assumingMemoryBound(to: Float.self)
                        for f in 0..<frames {
                            let o = f * 4
                            w[f] = p[o]
                            y[f] = p[o + 1]
                            z[f] = p[o + 2]
                            x[f] = p[o + 3]
                        }
                        ok = true
                    } else if asbd.mBitsPerChannel == 16 {
                        let p = data.assumingMemoryBound(to: Int16.self)
                        for f in 0..<frames {
                            let o = f * 4
                            w[f] = Float(p[o]) / 32768
                            y[f] = Float(p[o + 1]) / 32768
                            z[f] = Float(p[o + 2]) / 32768
                            x[f] = Float(p[o + 3]) / 32768
                        }
                        ok = true
                    }
                }
            }
        } catch {
            return nil
        }
        guard ok else { return nil }
        return Planar(w: w, y: y, z: z, x: x, frames: frames, sampleRate: asbd.mSampleRate)
    }

    private static var didDumpFOA = false
    private static var dumpCount = 0
    private static var dumpMax: [Float] = [0, 0, 0, 0]

    static func dumpFOA(
        asbd: AudioStreamBasicDescription,
        abl: UnsafeMutableAudioBufferListPointer,
        frames: Int,
        isFloat: Bool,
        nonInterleaved: Bool
    ) {
        guard let data = abl[0].mData, isFloat, !nonInterleaved else { return }
        let p = data.assumingMemoryBound(to: Float.self)
        for f in 0..<frames {
            let o = f * 4
            for c in 0..<4 { dumpMax[c] = max(dumpMax[c], abs(p[o + c])) }
        }
        dumpCount += 1
        guard dumpCount == 40 else { return }
        didDumpFOA = true
        var lines: [String] = []
        lines.append("ch=\(asbd.mChannelsPerFrame) sr=\(asbd.mSampleRate) bits=\(asbd.mBitsPerChannel)")
        lines.append(String(format: "flags=0x%X bpf=%u frames=%d nbuf=%d", asbd.mFormatFlags, asbd.mBytesPerFrame, frames, dumpCount))
        lines.append(String(format: "max W=%.6f Y=%.6f Z=%.6f X=%.6f", dumpMax[0], dumpMax[1], dumpMax[2], dumpMax[3]))
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? lines.joined(separator: "\n").write(to: docs.appendingPathComponent("foa-debug.txt"), atomically: true, encoding: .utf8)
        NSLog("ArrowMic FOA dump %@", lines.joined(separator: " | "))
    }
}

/// 16-bit little-endian mono WAV. Avoids AVAudioFile/ExtAudioFile, which aborts
/// when the buffer format does not match the file processing format.
final class MonoWavWriter {
    private let url: URL
    private let handle: FileHandle
    private let sampleRate: Int
    private var frames = 0

    init(url: URL, sampleRate: Double) throws {
        self.url = url
        self.sampleRate = Int(sampleRate.rounded())
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(repeating: 0, count: 44))
    }

    func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                let c = max(Float(-1), min(Float(1), samples[i]))
                dst[i] = Int16((c * 32767).rounded())
            }
        }
        try handle.write(contentsOf: data)
        frames += samples.count
    }

    func close() {
        let dataBytes = UInt32(frames * 2)
        let header = Self.header(sampleRate: sampleRate, dataBytes: dataBytes)
        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: header)
            try handle.close()
        } catch {
            try? handle.close()
        }
    }

    static func header(sampleRate: Int, dataBytes: UInt32) -> Data {
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: s.utf8) }
        func u16(_ v: UInt16) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        func u32(_ v: UInt32) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        ascii("RIFF")
        u32(36 + dataBytes)
        ascii("WAVE")
        ascii("fmt ")
        u32(16)
        u16(1)
        u16(1)
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))
        u16(2)
        u16(16)
        ascii("data")
        u32(dataBytes)
        return d
    }
}

/// Interleaved 32-bit float WAV (format 3). Header is patched on close.
final class FloatWavWriter {
    private let handle: FileHandle
    private let sampleRate: Int
    private let channels: Int
    private var frames = 0

    init(url: URL, sampleRate: Double, channels: Int) throws {
        self.sampleRate = Int(sampleRate.rounded())
        self.channels = channels
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(repeating: 0, count: 44))
    }

    func append(interleaved: [Float]) throws {
        let data = interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
        try handle.write(contentsOf: data)
        frames += interleaved.count / channels
    }

    func close() {
        let bytes = UInt32(frames * channels * 4)
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: s.utf8) }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        ascii("RIFF"); u32(36 + bytes); ascii("WAVE")
        ascii("fmt "); u32(16); u16(3); u16(UInt16(channels))
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * channels * 4))
        u16(UInt16(channels * 4)); u16(32)
        ascii("data"); u32(bytes)
        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: d)
            try handle.close()
        } catch {
            try? handle.close()
        }
    }
}
