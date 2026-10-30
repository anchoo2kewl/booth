import Foundation

/// One recording. Lives in its own folder: raw.wav, take.json, and one `<version>.wav` + `<version>.json` per cleanup.
struct Take: Codable, Identifiable, Hashable {
    var id: String                 // folder name, e.g. 2026-10-22_14-03-11
    var name: String
    var date: Date
    var device: String
    var channel: Int
    var duration: Double
    var sampleRate: Double
    var videoPath: String?
    var videoOffset: Double?

    var dir: URL { TakeStore.root.appendingPathComponent(id, isDirectory: true) }
    var rawURL: URL { dir.appendingPathComponent("raw.wav") }

    var jsonObject: [String: Any] {
        var o: [String: Any] = ["id": id, "name": name, "date": ISO8601DateFormatter().string(from: date),
                                "device": device, "channel": channel + 1, "duration": (duration * 100).rounded() / 100,
                                "sampleRate": sampleRate, "raw": rawURL.path,
                                "versions": TakeStore.versions(of: self).map(\.name)]
        if let videoPath { o["video"] = videoPath }
        if let videoOffset { o["videoOffset"] = videoOffset }
        return o
    }
}

/// A processed render of a take, plus the exact settings that produced it.
struct TakeVersion: Identifiable, Hashable {
    var name: String
    var url: URL
    var created: Date
    var id: String { url.path }
    var settingsURL: URL { url.deletingPathExtension().appendingPathExtension("json") }
    var settings: ChainSettings? {
        // Merge over the defaults so settings saved before a field existed still load.
        (try? Data(contentsOf: settingsURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { try? ChainSettings.merged($0) }
    }
}

enum TakeStoreError: LocalizedError {
    case notFound(String), badName(String)
    var errorDescription: String? {
        switch self {
        case let .notFound(id): return "No take or version named '\(id)'"
        case let .badName(n): return "'\(n)' is not a valid name"
        }
    }
}

enum TakeStore {
    static var root: URL {
        let dir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Booth/Takes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Newest first.
    static func list() -> [Take] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { load($0) }.sorted { $0.date > $1.date }
    }

    static func load(_ dir: URL) -> Take? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("take.json")),
              var t = try? decoder.decode(Take.self, from: data) else { return nil }
        t.id = dir.lastPathComponent
        return t
    }

    /// Accepts a take id, a take name, or "latest".
    static func find(_ ref: String) throws -> Take {
        let all = list()
        if ref == "latest", let t = all.first { return t }
        if let t = all.first(where: { $0.id == ref }) ?? all.first(where: { $0.name == ref }) { return t }
        throw TakeStoreError.notFound(ref)
    }

    static func create(device: String, channel: Int, sampleRate: Double) throws -> Take {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let now = Date()
        var id = f.string(from: now), n = 2
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(id).path) {
            id = f.string(from: now) + "-\(n)"; n += 1
        }
        let df = DateFormatter()
        df.dateStyle = .medium; df.timeStyle = .short
        let take = Take(id: id, name: "Take " + df.string(from: now), date: now, device: device,
                        channel: channel, duration: 0, sampleRate: sampleRate)
        try FileManager.default.createDirectory(at: take.dir, withIntermediateDirectories: true)
        try save(take)
        return take
    }

    /// Wrap an existing audio file as a take (used by drag-and-drop import and the MCP server).
    static func importAudio(_ url: URL) throws -> Take {
        let buf = try AudioIO.load(url)
        var take = try create(device: "Imported: \(url.lastPathComponent)", channel: 0, sampleRate: buf.sampleRate)
        take.name = url.deletingPathExtension().lastPathComponent
        try AudioIO.save(buf, to: take.rawURL, format: .float32)
        take.duration = buf.duration
        try save(take)
        return take
    }

    static func save(_ take: Take) throws {
        try encoder.encode(take).write(to: take.dir.appendingPathComponent("take.json"), options: .atomic)
    }

    static func delete(_ take: Take) throws {
        try FileManager.default.trashItem(at: take.dir, resultingItemURL: nil)
    }

    static func versions(of take: Take) -> [TakeVersion] {
        let files = (try? FileManager.default.contentsOfDirectory(at: take.dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "wav" && $0.lastPathComponent != "raw.wav" }
            .map { url in
                let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return TakeVersion(name: url.deletingPathExtension().lastPathComponent, url: url, created: date)
            }
            .sorted { $0.created > $1.created }
    }

    /// "raw" or a version name.
    static func audioURL(_ take: Take, version: String?) throws -> URL {
        guard let version, version != "raw", !version.isEmpty else { return take.rawURL }
        let url = take.dir.appendingPathComponent(safe(version) + ".wav")
        guard FileManager.default.fileExists(atPath: url.path) else { throw TakeStoreError.notFound(version) }
        return url
    }

    @discardableResult
    static func saveVersion(_ take: Take, name: String, audio: AudioBuffer, settings: ChainSettings?) throws -> TakeVersion {
        let n = safe(name)
        guard !n.isEmpty, n != "raw" else { throw TakeStoreError.badName(name) }
        let url = take.dir.appendingPathComponent(n + ".wav")
        try AudioIO.save(audio, to: url, format: .pcm24)
        let v = TakeVersion(name: n, url: url, created: Date())
        if let settings { try encoder.encode(settings).write(to: v.settingsURL, options: .atomic) }
        else { try? FileManager.default.removeItem(at: v.settingsURL) }
        return v
    }

    static func deleteVersion(_ v: TakeVersion) {
        try? FileManager.default.removeItem(at: v.url)
        try? FileManager.default.removeItem(at: v.settingsURL)
    }

    /// Next free "Clean N" style name.
    static func nextVersionName(_ take: Take, base: String) -> String {
        let existing = Set(versions(of: take).map(\.name))
        let b = safe(base)
        if !existing.contains(b) { return b }
        var i = 2
        while existing.contains("\(b) \(i)") { i += 1 }
        return "\(b) \(i)"
    }

    static func safe(_ s: String) -> String {
        String(s.map { "/:\\".contains($0) ? "-" : $0 }).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Deleted takes go to passes/.deleted rather than the Trash, so undo can bring them back.
/// Files there for more than a week are moved to the Trash when the project is next opened.
enum TakeFiles {
    static func setAside(_ file: String, in p: Project) {
        let fm = FileManager.default
        let dir = p.passesDir.appendingPathComponent(".deleted", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(file)
        try? fm.removeItem(at: dest)
        try? fm.moveItem(at: p.passesDir.appendingPathComponent(file), to: dest)
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
    }

    static func restore(_ file: String, in p: Project) {
        let fm = FileManager.default
        let live = p.passesDir.appendingPathComponent(file)
        let aside = p.passesDir.appendingPathComponent(".deleted").appendingPathComponent(file)
        if !fm.fileExists(atPath: live.path), fm.fileExists(atPath: aside.path) { try? fm.moveItem(at: aside, to: live) }
    }

    static func purge(in p: Project, olderThan days: Double = 7) {
        let fm = FileManager.default
        let dir = p.passesDir.appendingPathComponent(".deleted", isDirectory: true)
        let cutoff = Date().addingTimeInterval(-days * 86400)
        for u in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if m < cutoff { try? fm.trashItem(at: u, resultingItemURL: nil) }
        }
    }
}
