import Foundation

/// What the processor should do. Angles are radians, clockwise from the phone's
/// top edge (phone flat, screen up).
public struct PickupSettings: Sendable, Equatable {
    public var mode: PickupMode
    /// 0 = natural (plain beam) … 1 = strongest.
    public var focus: Float
    /// Arrow direction.
    public var azimuth: Float
    /// Turn non-speech down (Silero VAD).
    public var voiceOnly: Bool
    /// One-person mode: aim follows the detected talker.
    public var autoFollow: Bool

    public init(mode: PickupMode = .solo, focus: Float = 0.75, azimuth: Float = 0, voiceOnly: Bool = true, autoFollow: Bool = false) {
        self.mode = mode
        self.focus = focus
        self.azimuth = azimuth
        self.voiceOnly = voiceOnly
        self.autoFollow = autoFollow
    }
}

/// Result of one processed block.
public struct ProcessedBlock: Sendable {
    /// Enhanced mono audio, same length as the input block (latency: 1024 samples at 48 kHz).
    public let enhanced: [Float]
    /// Talker direction (radians), nil while no voice is located.
    public let voiceAzimuth: Float?
    /// Speech detected (Silero VAD) in this block.
    public let isSpeech: Bool
    /// Aim actually used (differs from settings while auto-follow moves it).
    public let aim: Float
}

/// Pure DSP: FOA (ACN/SN3D W, Y, Z, X) in, enhanced mono + talker direction out.
/// Use this when you already capture audio, or to process files. Not thread
/// safe: call from one queue.
public final class FOAProcessor {
    public let sampleRate: Double
    public let calibration: DeviceCalibration
    public var settings: PickupSettings
    private let doa: DOAEstimator
    private let enhancer: Enhancer
    private let vad: SpeechGate?
    private var followAz: Float?

    /// - Parameter useVAD: load the bundled Silero VAD (needed for voiceOnly and
    ///   for the direction marker to follow voices only).
    public init(sampleRate: Double, calibration: DeviceCalibration = .current, settings: PickupSettings = PickupSettings(), useVAD: Bool = true) {
        self.sampleRate = sampleRate
        self.calibration = calibration
        self.settings = settings
        doa = DOAEstimator(sampleRate: sampleRate, calibration: calibration)
        enhancer = Enhancer(sampleRate: sampleRate, calibration: calibration)
        vad = useVAD ? (try? SpeechGate()) : nil
        doa.gate = vad
    }

    /// Process one block of planar FOA samples (any length).
    public func process(w: [Float], y: [Float], z: [Float], x: [Float]) -> ProcessedBlock {
        _ = doa.push(w: w, y: y, z: z, x: x)   // also feeds the VAD
        let voice = doa.last.shown
        let speech = vad?.isSpeech ?? true
        var aim = settings.azimuth
        if settings.autoFollow && settings.mode == .solo {
            if let v = voice { followAz = v }
            if let f = followAz { aim = f }
        } else {
            followAz = nil
        }
        enhancer.mode = settings.mode
        enhancer.focus = settings.focus
        enhancer.voiceOnly = settings.voiceOnly && vad != nil
        enhancer.speech = speech
        enhancer.azimuth = aim
        let out = enhancer.process(w: w, y: y, z: z)
        return ProcessedBlock(enhanced: out, voiceAzimuth: voice, isSpeech: speech, aim: aim)
    }
}
