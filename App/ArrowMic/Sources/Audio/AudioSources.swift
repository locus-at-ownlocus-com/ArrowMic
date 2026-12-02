import AVFoundation
import ArrowMicKit

/// One block of mono audio from either source. Delivered on the source's own queue.
struct AudioBlock {
    let samples: [Float]
    let sampleRate: Double
    /// Current aim (radians, clockwise from the phone top) when the kit is running.
    let aim: Float?
}

protocol AudioSource: AnyObject {
    var onBlock: ((AudioBlock) -> Void)? { get set }
    /// True when the source aims (kit with FOA); false for the plain microphone.
    var canAim: Bool { get }
    func start() async throws
    func stop()
    func apply(_ settings: PickupSettings)
}

/// ArrowMicKit's directional microphone, used as is.
final class KitSource: AudioSource {
    private let mic = DirectionalMicrophone()
    var onBlock: ((AudioBlock) -> Void)?
    let canAim = true

    init() {
        mic.onFrame = { [weak self] f in
            self?.onBlock?(AudioBlock(samples: f.enhanced, sampleRate: f.sampleRate, aim: f.aim))
        }
    }
    func start() async throws { try await mic.start() }
    func stop() { mic.stop() }
    func apply(_ settings: PickupSettings) { mic.settings = settings }
}

/// Plain mono microphone for iPhones without FOA capture (and the Simulator).
final class PlainMicrophone: AudioSource {
    private let engine = AVAudioEngine()
    private var running = false
    var onBlock: ((AudioBlock) -> Void)?
    let canAim = false

    func start() async throws {
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { throw DirectionalMicError.permissionDenied }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DirectionalMicError.noMicrophone }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buf, _ in
            guard let ch = buf.floatChannelData?[0] else { return }
            let n = Int(buf.frameLength)
            self?.onBlock?(AudioBlock(samples: Array(UnsafeBufferPointer(start: ch, count: n)), sampleRate: format.sampleRate, aim: nil))
        }
        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
    }

    func apply(_ settings: PickupSettings) {}
}

/// Writes blocks to a 44.1 kHz 24-bit WAV. Thread safe: blocks may arrive on a capture queue.
final class RecordingSink {
    private let lock = NSLock()
    private var writer: Wav24Writer?
    private var resampler: Resampler44?
    private var _error: Error?
    private var _frameLimit: Int?
    /// Set when the free limit was reached. The file then ends at the limit even if the limit is
    /// lifted afterwards (unlock at the same moment): blocks were already dropped, so continuing
    /// would leave a gap in the audio.
    private var sealed = false
    var error: Error? { lock.lock(); defer { lock.unlock() }; return _error }
    var frames: Int { lock.lock(); defer { lock.unlock() }; return writer?.frames ?? 0 }
    /// True when the file holds the most it may: the free-version limit or the WAV size limit.
    var isFull: Bool { lock.lock(); defer { lock.unlock() }; return writer.map { $0.isFull || atLimit($0) } ?? false }
    /// True when the free-version limit (not the WAV size limit) is reached.
    var reachedFrameLimit: Bool { lock.lock(); defer { lock.unlock() }; return writer.map(atLimit) ?? false }
    /// Most frames (44.1 kHz) this recording may hold; nil = no limit. Can change during a recording.
    var frameLimit: Int? {
        get { lock.lock(); defer { lock.unlock() }; return _frameLimit }
        set { lock.lock(); _frameLimit = newValue; lock.unlock() }
    }

    private func atLimit(_ w: Wav24Writer) -> Bool { sealed || (_frameLimit.map { w.frames >= $0 } ?? false) }

    func begin(url: URL, frameLimit: Int? = nil) throws {
        let w = try Wav24Writer(url: url)
        lock.lock(); writer = w; resampler = nil; _error = nil; _frameLimit = frameLimit; sealed = false; lock.unlock()
    }

    /// Appends at most up to the frame limit. Call with the lock held.
    private func append(_ samples: [Float], to w: Wav24Writer) throws {
        guard !sealed else { return }                  // also covers the resampler tail at close
        guard let lim = _frameLimit else { try w.append(samples); return }
        let room = lim - w.frames
        guard room > 0 else { sealed = true; return }
        try w.append(samples.count > room ? Array(samples.prefix(room)) : samples)
        if w.frames >= lim { sealed = true }
    }

    func write(_ block: AudioBlock) {
        lock.lock(); defer { lock.unlock() }
        guard let writer, _error == nil, !atLimit(writer) else { return }
        do {
            if let r = resampler, r.inputRate != block.sampleRate {
                try append(r.flush(), to: writer)          // keep the old converter's tail
                resampler = nil
            }
            if resampler == nil { resampler = Resampler44(inputRate: block.sampleRate) }
            try append(resampler!.process(block.samples), to: writer)
        } catch { _error = error }
    }

    /// Closes the file. Returns the duration in seconds.
    func end() -> (duration: Double, error: Error?) {
        lock.lock(); defer { lock.unlock() }
        guard let w = writer else { return (0, _error) }
        if let r = resampler { try? append(r.flush(), to: w) }
        do { try w.close() } catch { if _error == nil { _error = error } }
        writer = nil; resampler = nil; _frameLimit = nil; sealed = false
        return (w.duration, _error)
    }

    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return writer != nil }
}
