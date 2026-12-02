import AVFoundation

/// Streaming sample-rate converter for mono Float32 audio, any input rate → 44,100 Hz.
/// Not thread safe: call from one queue.
final class Resampler44 {
    static let outputRate: Double = 44_100

    let inputRate: Double
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init(inputRate: Double) {
        self.inputRate = inputRate
        inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false)!
        outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.outputRate, channels: 1, interleaved: false)!
        if inputRate == Self.outputRate {
            converter = nil
        } else {
            let c = AVAudioConverter(from: inFormat, to: outFormat)
            c?.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter = c
        }
    }

    /// Converts one block. Output length is about `samples.count * 44100 / inputRate`
    /// (the converter keeps a short internal delay).
    func process(_ samples: [Float]) -> [Float] {
        guard let converter else { return samples }
        guard !samples.isEmpty,
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        return run(converter, input: inBuf, endOfStream: false)
    }

    /// Returns the samples still inside the converter. Call once at the end.
    func flush() -> [Float] {
        guard let converter else { return [] }
        return run(converter, input: nil, endOfStream: true)
    }

    private func run(_ converter: AVAudioConverter, input: AVAudioPCMBuffer?, endOfStream: Bool) -> [Float] {
        let inCount = Double(input?.frameLength ?? 0)
        let cap = AVAudioFrameCount((inCount * Self.outputRate / inputRate).rounded(.up)) + 1024
        var out: [Float] = []
        var given = false
        while true {
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { break }
            var err: NSError?
            let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
                if let input, !given {
                    given = true
                    outStatus.pointee = .haveData
                    return input
                }
                outStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            let n = Int(outBuf.frameLength)
            if n > 0 { out.append(contentsOf: UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n)) }
            if status == .error || status == .endOfStream || status == .inputRanDry || n == 0 { break }
        }
        return out
    }
}
