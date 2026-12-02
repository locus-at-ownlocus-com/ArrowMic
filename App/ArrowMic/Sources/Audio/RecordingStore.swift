import Foundation

struct Recording: Identifiable, Equatable, Codable {
    var id: String
    var name: String
    var created: Date
    var duration: Double
    var mode: String

    var fileName: String { id + ".wav" }
}

/// Recordings live in Documents/Recordings as `<id>.wav` + `<id>.json`.
/// The folder is visible in the Files app.
final class RecordingStore {
    let folder: URL

    init(folder: URL? = nil) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.folder = folder ?? docs.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
    }

    func url(for r: Recording) -> URL { folder.appendingPathComponent(r.fileName) }

    /// Only files this app named (ArrowMic-yyyyMMdd-HHmmss[-n].wav) are ever repaired or listed.
    /// Anything else the user puts in the folder is left alone.
    static func isOurs(_ wav: URL) -> Bool {
        wav.lastPathComponent.range(of: #"^ArrowMic-\d{8}-\d{6}(-\d+)?\.wav$"#, options: .regularExpression) != nil
    }
    private func hasSidecar(_ id: String) -> Bool { FileManager.default.fileExists(atPath: metaURL(id).path) }
    private func metaURL(_ id: String) -> URL { folder.appendingPathComponent(id + ".json") }

    func newID(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        var id = "ArrowMic-" + f.string(from: now)
        var n = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(id + ".wav").path) {
            id = "ArrowMic-" + f.string(from: now) + "-\(n)"; n += 1
        }
        return id
    }

    func save(_ r: Recording) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(r).write(to: metaURL(r.id), options: .atomic)
    }

    /// Newest first. A WAV without its JSON (crash before stop) gets one, after header repair.
    func list(excluding active: String? = nil) -> [Recording] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var out: [Recording] = []
        for wav in files where wav.pathExtension.lowercased() == "wav" {
            let id = wav.deletingPathExtension().lastPathComponent
            if id == active { continue }
            guard Self.isOurs(wav) || hasSidecar(id) else { continue }
            if let d = try? Data(contentsOf: metaURL(id)), let r = try? dec.decode(Recording.self, from: d) {
                out.append(r)
            } else {
                guard Self.isOurs(wav) else { continue }
                Wav24Writer.repair(url: wav)
                let info = Wav24Writer.info(url: wav)
                let created = (try? wav.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                var dur = 0.0
                if let i = info {
                    let bytesPerSecond = max(1, i.sampleRate * i.channels * i.bits / 8)
                    dur = Double(i.dataBytes) / Double(bytesPerSecond)
                }
                let r = Recording(id: id, name: id, created: created, duration: dur, mode: "")
                try? save(r)
                out.append(r)
            }
        }
        return out.sorted { $0.created > $1.created }
    }

    func rename(_ r: Recording, to name: String) throws {
        var r = r
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        r.name = t
        try save(r)
    }

    func delete(_ r: Recording) throws {
        try FileManager.default.removeItem(at: url(for: r))      // audio first; a failure keeps both
        try? FileManager.default.removeItem(at: metaURL(r.id))
    }

    /// Fixes WAV headers left open by a crash. Call at launch.
    func repairAll(excluding active: String? = nil) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for wav in files where wav.pathExtension.lowercased() == "wav" {
            let id = wav.deletingPathExtension().lastPathComponent
            // Repair only our own files that never got their JSON (a crash before stop).
            guard id != active, Self.isOurs(wav), !hasSidecar(id) else { continue }
            Wav24Writer.repair(url: wav)
        }
    }
}
