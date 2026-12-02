import Foundation

/// Mono 24-bit PCM WAV writer. The header sizes are rewritten about once a second,
/// so a file left open by a crash is at most one second out of date; `repair(url:)`
/// fixes such a file. Not thread safe: call from one queue.
final class Wav24Writer {
    static let headerSize = 44

    let url: URL
    let sampleRate: Int
    private let handle: FileHandle
    private(set) var frames: Int = 0
    private var framesAtLastHeader = 0
    private var closed = false

    init(url: URL, sampleRate: Int = 44_100) throws {
        self.url = url
        self.sampleRate = sampleRate
        FileManager.default.createFile(atPath: url.path, contents: Self.header(sampleRate: sampleRate, dataBytes: 0))
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    var duration: Double { Double(frames) / Double(sampleRate) }

    func append(_ samples: [Float]) throws {
        guard !closed, !samples.isEmpty, !isFull else { return }
        var bytes = [UInt8](repeating: 0, count: samples.count * 3)
        for (i, s) in samples.enumerated() {
            let c = max(-1, min(1, s.isFinite ? s : 0))
            let v = Int32((c * 8_388_607).rounded())
            bytes[i * 3] = UInt8(truncatingIfNeeded: v)
            bytes[i * 3 + 1] = UInt8(truncatingIfNeeded: v >> 8)
            bytes[i * 3 + 2] = UInt8(truncatingIfNeeded: v >> 16)
        }
        try handle.write(contentsOf: Data(bytes))
        frames += samples.count
        if frames - framesAtLastHeader >= sampleRate { try writeHeader() }
    }

    /// About 9 hours at 44.1 kHz 24-bit; keeps the 32-bit RIFF sizes valid.
    static let maxFrames = (Int(UInt32.max) - 64) / 3
    var isFull: Bool { frames >= Self.maxFrames }

    func close() throws {
        guard !closed else { return }
        closed = true
        try writeHeader()
        if (frames * 3) % 2 == 1 {                     // RIFF chunks are word aligned: one pad byte
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0]))
            try handle.seek(toOffset: 4)
            var riff = UInt32(36 + frames * 3 + 1).littleEndian
            try handle.write(contentsOf: Data(bytes: &riff, count: 4))
        }
        try handle.close()
    }

    private func writeHeader() throws {
        framesAtLastHeader = frames
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.header(sampleRate: sampleRate, dataBytes: frames * 3))
        try handle.seekToEnd()
    }

    static func header(sampleRate: Int, dataBytes: Int) -> Data {
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)              // PCM
        u16(1)              // mono
        u32(sampleRate)
        u32(sampleRate * 3) // byte rate
        u16(3)              // block align
        u16(24)             // bits per sample
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }

    struct Info: Equatable { let sampleRate: Int; let channels: Int; let bits: Int; let dataBytes: Int }

    /// Reads the header fields of a WAV file written by this class.
    static func info(url: URL) -> Info? {
        guard let h = try? FileHandle(forReadingFrom: url), let d = try? h.read(upToCount: headerSize), d.count == headerSize else { return nil }
        try? h.close()
        func u32(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24 }
        func u16(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 }
        func tag(_ o: Int) -> String { String(decoding: d[o..<o + 4], as: UTF8.self) }
        // Only the exact layout this class writes (mono 24-bit PCM, 16-byte fmt, data at 36).
        // Any other WAV (for example one the user put in the folder) is not ours: return nil, never touch it.
        guard tag(0) == "RIFF", tag(8) == "WAVE", tag(12) == "fmt ", u32(16) == 16, u16(20) == 1,
              u16(22) == 1, u16(34) == 24, u16(32) == 3, tag(36) == "data" else { return nil }
        return Info(sampleRate: u32(24), channels: u16(22), bits: u16(34), dataBytes: u32(40))
    }

    static func riffSize(url: URL) -> Int {
        guard let h = try? FileHandle(forReadingFrom: url), let d = try? h.read(upToCount: 8), d.count == 8 else { return -1 }
        try? h.close()
        return Int(d[4]) | Int(d[5]) << 8 | Int(d[6]) << 16 | Int(d[7]) << 24
    }

    /// True when one or more well-formed chunks (4 ASCII letters + size) follow the declared data
    /// and end exactly at the end of the file.
    static func hasTrailingChunk(url: URL, size: Int, declaredData: Int) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        // Walk the chunk chain after the declared data; accept writers that do or do not pad odd chunks.
        func walk(_ start: Int, depth: Int) -> Bool {
            if start == size { return depth > 0 }
            guard depth < 16, start + 8 <= size, (try? h.seek(toOffset: UInt64(start))) != nil,
                  let d = try? h.read(upToCount: 8), d.count == 8,
                  d[0..<4].allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return false }
            let len = Int(d[4]) | Int(d[5]) << 8 | Int(d[6]) << 16 | Int(d[7]) << 24
            let next = start + 8 + len
            if next > size { return false }
            if walk(next, depth: depth + 1) { return true }
            return len % 2 == 1 && walk(next + 1, depth: depth + 1)
        }
        let afterData = headerSize + declaredData
        return walk(afterData, depth: 0) || (declaredData % 2 == 1 && walk(afterData + 1, depth: 0))
    }

    /// Makes the header sizes match the file length (whole 3-byte frames only).
    /// Returns true if the file was changed.
    @discardableResult
    static func repair(url: URL) -> Bool {
        guard let info = info(url: url),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue else { return false }
        let dataBytes = max(0, (size - headerSize) / 3 * 3)
        let riff = riffSize(url: url)
        let padded = dataBytes % 2 == 1 && size == headerSize + dataBytes + 1 && riff == size - 8   // closed file with pad byte
        let consistent = dataBytes == info.dataBytes && (padded || (size == headerSize + dataBytes && riff == size - 8))
        guard !consistent else { return false }
        // Never touch a complete file that has another chunk after the declared data (e.g. LIST
        // metadata from an editor): that is not a crash leftover.
        if hasTrailingChunk(url: url, size: size, declaredData: info.dataBytes) { return false }
        guard let h = try? FileHandle(forUpdating: url) else { return false }
        defer { try? h.close() }
        try? h.truncate(atOffset: UInt64(headerSize + dataBytes))
        try? h.seek(toOffset: 0)
        try? h.write(contentsOf: header(sampleRate: info.sampleRate, dataBytes: dataBytes))
        if dataBytes % 2 == 1 {                        // word alignment, as close() does
            _ = try? h.seekToEnd()
            _ = try? h.write(contentsOf: Data([0]))
            try? h.seek(toOffset: 4)
            var riff = UInt32(36 + dataBytes + 1).littleEndian
            try? h.write(contentsOf: Data(bytes: &riff, count: 4))
        }
        return true
    }
}
