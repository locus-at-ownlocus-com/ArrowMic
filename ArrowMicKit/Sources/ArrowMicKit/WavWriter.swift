import Foundation

/// 16-bit little-endian mono WAV writer. The header is patched on close.
public final class WavWriter {
    private let handle: FileHandle
    private let sampleRate: Int
    private var frames = 0

    public init(url: URL, sampleRate: Double) throws {
        self.sampleRate = Int(sampleRate.rounded())
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(repeating: 0, count: 44))
    }

    public func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                dst[i] = Int16((max(-1, min(1, samples[i])) * 32767).rounded()).littleEndian
            }
        }
        try handle.write(contentsOf: data)
        frames += samples.count
    }

    public func close() {
        let bytes = UInt32(frames * 2)
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: s.utf8) }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        ascii("RIFF"); u32(36 + bytes); ascii("WAVE")
        ascii("fmt "); u32(16); u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        ascii("data"); u32(bytes)
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: d)
        try? handle.close()
    }
}
