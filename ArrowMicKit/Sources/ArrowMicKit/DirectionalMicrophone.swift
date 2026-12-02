#if os(iOS)
import AVFoundation
import Foundation

/// One block delivered to the app (on the capture queue).
public struct DirectionalMicFrame: Sendable {
    public let enhanced: [Float]
    /// Omni (W) at the same time, for A/B or level meters.
    public let original: [Float]
    public let sampleRate: Double
    public let voiceAzimuth: Float?
    public let isSpeech: Bool
    public let aim: Float
}

public enum DirectionalMicError: Error, LocalizedError {
    case permissionDenied, noMicrophone, notSupported, cannotAddInput, cannotAddOutput

    public var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Microphone permission denied"
        case .noMicrophone: return "No microphone"
        case .notSupported: return "This iPhone does not support first-order Ambisonics capture (iPhone 16 or later)"
        case .cannotAddInput: return "Cannot add microphone input"
        case .cannotAddOutput: return "Cannot add audio output"
        }
    }
}

/// Directional microphone for iPhone: captures Apple's FOA, finds the talker,
/// and delivers enhanced mono audio in one of three pickup modes.
///
/// Keep the phone flat, screen up. Requires iOS 26 and an iPhone with Spatial
/// Audio capture (iPhone 16 or later); check `isSupported`. The app needs
/// `NSMicrophoneUsageDescription`.
///
/// ```swift
/// let mic = DirectionalMicrophone()
/// mic.settings = PickupSettings(mode: .solo, focus: 0.75)
/// mic.onFrame = { frame in /* frame.enhanced, frame.voiceAzimuth */ }
/// try await mic.start()
/// try mic.startRecording(to: url)
/// ```
public final class DirectionalMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// Called on the capture queue for every captured block. Set it before
    /// `start()`; keep the handler short (copy the data, hop to your own queue).
    public var onFrame: ((DirectionalMicFrame) -> Void)?
    public let calibration: DeviceCalibration
    public private(set) var isRunning = false

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "ArrowMicKit.capture")
    private let lock = NSLock()
    private var settingsQ = PickupSettings()
    private var processor: FOAProcessor?
    private var writer: WavWriter?
    private var originalWriter: WavWriter?
    private var configured = false
    private var sampleRateQ: Double = 48_000
    private static let queueKey = DispatchSpecificKey<Bool>()

    public init(calibration: DeviceCalibration = .current) {
        self.calibration = calibration
        super.init()
        queue.setSpecific(key: Self.queueKey, value: true)
    }

    /// Runs `work` on the capture queue; inline if already on it (so calls from
    /// inside `onFrame` do not deadlock).
    private func onQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueKey) == true { work() } else { queue.sync(execute: work) }
    }

    /// Thread safe. Takes effect from the next captured block.
    public var settings: PickupSettings {
        get { lock.lock(); defer { lock.unlock() }; return settingsQ }
        set { lock.lock(); settingsQ = newValue; lock.unlock() }
    }

    /// True if this device can deliver 4-channel FOA through the public API.
    public static var isSupported: Bool {
        guard let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic) else { return false }
        return input.isMultichannelAudioModeSupported(.firstOrderAmbisonics)
    }

    /// Asks for microphone permission if needed, then starts capture.
    public func start() async throws {
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { throw DirectionalMicError.permissionDenied }
        try configure()
        let s = session
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { if !s.isRunning { s.startRunning() }; c.resume() }
        }
        isRunning = true
    }

    public func stop() {
        stopRecording()
        let s = session
        queue.async { if s.isRunning { s.stopRunning() } }
        isRunning = false
    }

    /// Records enhanced audio (16-bit mono WAV) to `url`; optionally the omni
    /// original to `originalURL` with the same gain, for A/B.
    public func startRecording(to url: URL, originalURL: URL? = nil) throws {
        lock.lock(); let sr = sampleRateQ; lock.unlock()
        let w = try WavWriter(url: url, sampleRate: sr)
        let o = try originalURL.map { try WavWriter(url: $0, sampleRate: sr) }
        onQueue { writer = w; originalWriter = o }
    }

    public func stopRecording() {
        onQueue {
            writer?.close(); writer = nil
            originalWriter?.close(); originalWriter = nil
        }
    }

    private func configure() throws {
        guard !configured else { return }
        guard let mic = AVCaptureDevice.default(for: .audio) else { throw DirectionalMicError.noMicrophone }
        let input = try AVCaptureDeviceInput(device: mic)
        guard input.isMultichannelAudioModeSupported(.firstOrderAmbisonics) else { throw DirectionalMicError.notSupported }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresApplicationAudioSession = true
        guard session.canAddInput(input) else { throw DirectionalMicError.cannotAddInput }
        session.addInput(input)
        input.multichannelAudioMode = .firstOrderAmbisonics
        guard session.canAddOutput(output) else { throw DirectionalMicError.cannotAddOutput }
        session.addOutput(output)
        output.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_HOA_ACN_SN3D | 4
        output.setSampleBufferDelegate(self, queue: queue)
        configured = true
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let p = FOABuffer(sampleBuffer) else { return }
        if processor == nil || processor?.sampleRate != p.sampleRate {
            processor = FOAProcessor(sampleRate: p.sampleRate, calibration: calibration)
            lock.lock(); sampleRateQ = p.sampleRate; lock.unlock()
        }
        let proc = processor!
        proc.settings = settings
        let r = proc.process(w: p.w, y: p.y, z: p.z, x: p.x)
        try? writer?.append(r.enhanced)
        try? originalWriter?.append(p.w)
        onFrame?(DirectionalMicFrame(enhanced: r.enhanced, original: p.w, sampleRate: p.sampleRate,
                                     voiceAzimuth: r.voiceAzimuth, isSpeech: r.isSpeech, aim: r.aim))
    }
}

/// Planar ACN (W, Y, Z, X) samples from a 4-channel capture buffer.
struct FOABuffer {
    var w: [Float], y: [Float], z: [Float], x: [Float]
    var sampleRate: Double

    init?(_ sb: CMSampleBuffer) {
        guard let fmt = sb.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mChannelsPerFrame == 4 else { return nil }
        let frames = sb.numSamples
        guard frames > 0 else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var ch = [[Float]](repeating: [Float](repeating: 0, count: frames), count: 4)
        var ok = false
        try? sb.withAudioBufferList { abl, _ in
            if planar {
                guard abl.count >= 4 else { return }
                for c in 0..<4 {
                    guard let d = abl[c].mData else { return }
                    if isFloat && asbd.mBitsPerChannel == 32 {
                        let p = d.assumingMemoryBound(to: Float.self)
                        for f in 0..<frames { ch[c][f] = p[f] }
                    } else if asbd.mBitsPerChannel == 16 {
                        let p = d.assumingMemoryBound(to: Int16.self)
                        for f in 0..<frames { ch[c][f] = Float(p[f]) / 32768 }
                    } else { return }
                }
                ok = true
            } else {
                guard let d = abl[0].mData else { return }
                if isFloat && asbd.mBitsPerChannel == 32 {
                    let p = d.assumingMemoryBound(to: Float.self)
                    for f in 0..<frames { for c in 0..<4 { ch[c][f] = p[4 * f + c] } }
                    ok = true
                } else if asbd.mBitsPerChannel == 16 {
                    let p = d.assumingMemoryBound(to: Int16.self)
                    for f in 0..<frames { for c in 0..<4 { ch[c][f] = Float(p[4 * f + c]) / 32768 } }
                    ok = true
                }
            }
        }
        guard ok else { return nil }
        w = ch[0]; y = ch[1]; z = ch[2]; x = ch[3]
        sampleRate = asbd.mSampleRate
    }
}
#endif
