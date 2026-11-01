import Accelerate
import AVFoundation
import Foundation

// Music that isn't generated: free tracks found through Openverse (CC0 and public domain by default; CC BY only when
// attribution is allowed, and then the credit is kept with the project and written beside every export), and the
// user's own folders. Downloads go into one dedicated folder with a licence sidecar each, and are only ever decoded
// through AVFoundation.

/// One credit line for something used in a project (music under CC BY, say).
struct Credit: Codable, Hashable {
    var role = "music"
    var title: String
    var creator: String?
    var license: String
    var licenseURL: String?
    var url: String?
    /// The exact attribution text to show.
    var attribution: String

    static let documentKey = "credits"
}

extension Project {
    var credits: [Credit] {
        get { (try? documents?[Credit.documentKey]?.decode([Credit].self)) ?? [] }
        set {
            if newValue.isEmpty { documents?[Credit.documentKey] = nil } else { try? setDocument(Credit.documentKey, newValue) }
        }
    }
}

/// The licence sidecar written next to each downloaded file (`<file>.license.json`).
struct LicenseInfo: Codable, Hashable {
    var source: String
    var id: String
    var title: String
    var creator: String?
    var license: String
    var licenseVersion: String?
    var licenseURL: String?
    var url: String?
    var landingURL: String?
    var attribution: String
    var fetched: Date

    /// Music made in Booth and kept (source "booth") is the owner's own: no credit line.
    var needsCredit: Bool { source != "booth" && !["cc0", "pdm"].contains(license.lowercased()) }

    var credit: Credit {
        if source == "youtube" {
            return Credit(title: title, creator: creator, license: "YouTube (make sure you may use it)", licenseURL: nil, url: url, attribution: attribution)
        }
        return Credit(title: title, creator: creator, license: "CC \(license.uppercased())\(licenseVersion.map { " \($0)" } ?? "")",
               licenseURL: licenseURL, url: landingURL ?? url, attribution: attribution)
    }

    static func sidecar(for file: URL) -> URL { file.appendingPathExtension("license.json") }

    static func read(for file: URL) -> LicenseInfo? {
        guard let d = try? Data(contentsOf: sidecar(for: file)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(LicenseInfo.self, from: d)
    }
}

/// A search result.
struct MusicHit: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var creator: String?
    var license: String
    var licenseVersion: String?
    var licenseURL: String?
    var url: String
    var landingURL: String?
    var duration: Double?
    var source: String
    var filetype: String?
    var attribution: String?

    var licenseInfo: LicenseInfo {
        LicenseInfo(source: source, id: id, title: title, creator: creator, license: license, licenseVersion: licenseVersion,
                    licenseURL: licenseURL, url: url, landingURL: landingURL,
                    attribution: attribution ?? "\"\(title)\"\(creator.map { " by \($0)" } ?? "") is licensed under CC \(license.uppercased())\(licenseVersion.map { " \($0)" } ?? "")",
                    fetched: Date())
    }
}

enum MusicLibraryError: LocalizedError {
    case http(Int), notAllowed(String), unsupported(String), notFound(String)
    var errorDescription: String? {
        switch self {
        case let .http(c): "The music search answered \(c)"
        case let .notAllowed(l): "Licence \(l) isn't allowed (only CC0, public domain, and CC BY when attribution is on)"
        case let .unsupported(t): "Can't use a \(t) file"
        case let .notFound(i): "No track \(i)"
        }
    }
}

enum Openverse {
    static let base = URL(string: "https://api.openverse.org/v1/audio/")!
    /// Never NC/ND/SA: those don't fit a commercial video's soundtrack.
    static func allowed(_ license: String, attribution: Bool) -> Bool {
        let l = license.lowercased()
        return l == "cc0" || l == "pdm" || (attribution && l == "by")
    }
    static let decodable: Set<String> = ["mp3", "wav", "m4a", "aac", "aif", "aiff", "flac", "caf"]

    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 60)
        r.setValue("Booth/1.0 (macOS; local video tool)", forHTTPHeaderField: "User-Agent")
        return r
    }

    /// Search Openverse audio. `category` "music" first; results are filtered to allowed licences and to files
    /// AVFoundation can decode, and to the duration range when given.
    static func search(_ query: String, allowAttribution: Bool = false, minDuration: Double? = nil, maxDuration: Double? = nil,
                       count: Int = 10, category: String? = "music") async throws -> [MusicHit] {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "q", value: query),
                     URLQueryItem(name: "license", value: allowAttribution ? "cc0,pdm,by" : "cc0,pdm"),
                     URLQueryItem(name: "page_size", value: String(min(50, max(count * 2, 10)))),
                     URLQueryItem(name: "mature", value: "false")]
        if let category { items.append(URLQueryItem(name: "category", value: category)) }
        c.queryItems = items
        let (data, resp) = try await URLSession.shared.data(for: request(c.url!))
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 { throw MusicLibraryError.http(h.statusCode) }
        var hits = try parse(data).filter { h in
            allowed(h.license, attribution: allowAttribution)
                && decodable.contains((h.filetype ?? URL(string: h.url)?.pathExtension ?? "").lowercased())
                && (minDuration.map { (h.duration ?? 0) >= $0 } ?? true)
                && (maxDuration.map { (h.duration ?? .infinity) <= $0 } ?? true)
        }
        if hits.isEmpty, category != nil {
            hits = try await search(query, allowAttribution: allowAttribution, minDuration: minDuration, maxDuration: maxDuration,
                                    count: count, category: nil)
        }
        return Array(hits.prefix(count))
    }

    /// One track by its Openverse id.
    static func track(_ id: String) async throws -> MusicHit {
        let (data, resp) = try await URLSession.shared.data(for: request(base.appendingPathComponent(id).appendingPathComponent("")))
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 { throw h.statusCode == 404 ? MusicLibraryError.notFound(id) : MusicLibraryError.http(h.statusCode) }
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any], let hit = hit(o) else { throw MusicLibraryError.notFound(id) }
        return hit
    }

    static func parse(_ data: Data) throws -> [MusicHit] {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = o["results"] as? [[String: Any]] else { return [] }
        return results.compactMap(hit)
    }

    static func hit(_ r: [String: Any]) -> MusicHit? {
        guard let id = r["id"] as? String, let url = r["url"] as? String, let lic = r["license"] as? String else { return nil }
        let ms = (r["duration"] as? Double) ?? (r["duration"] as? Int).map(Double.init)
        return MusicHit(id: id, title: (r["title"] as? String) ?? "Untitled", creator: r["creator"] as? String, license: lic,
                        licenseVersion: r["license_version"] as? String, licenseURL: r["license_url"] as? String, url: url,
                        landingURL: r["foreign_landing_url"] as? String, duration: ms.map { $0 / 1000 },
                        source: (r["source"] as? String) ?? (r["provider"] as? String) ?? "openverse",
                        filetype: (r["filetype"] as? String)?.lowercased(), attribution: r["attribution"] as? String)
    }
}

/// An audio file in the user's music folders.
struct LibraryTrack: Codable, Hashable, Identifiable {
    var path: String
    var name: String
    var duration: Double
    var bpm: Double?
    var lufs: Double?
    var license: String?
    var needsCredit: Bool
    var modified: Date
    var id: String { path }
}

enum MusicLibrary {
    static let folderKey = "musicFolders"

    /// ~/Music/Booth/Library: downloads land here.
    static var downloads: URL {
        // BOOTH_MUSIC_LIBRARY points tests (or a shared library) elsewhere.
        let env = getenv("BOOTH_MUSIC_LIBRARY").map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        let dir = env.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("Booth/Library", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var folders: [URL] {
        get { [downloads, MusicKeep.folder] + (UserDefaults.standard.stringArray(forKey: folderKey) ?? []).map { URL(fileURLWithPath: $0) } }
        set {
            let extra = newValue.filter { ![downloads, MusicKeep.folder].map(\.standardizedFileURL).contains($0.standardizedFileURL) }.map(\.path)
            UserDefaults.standard.set(Array(Set(extra)).sorted(), forKey: folderKey)
        }
    }

    static func addFolder(_ url: URL) { folders = folders + [url] }

    /// The last search's hits from every provider, so `add <source>:<id>` can fetch one later.
    static func rememberHits(_ hits: [MusicHit]) {
        var all = rememberedHits()
        for h in hits { all["\(h.source):\(h.id)"] = h }
        try? JSONEncoder().encode(all).write(to: downloads.appendingPathComponent(".hits.json"))
    }
    static func rememberedHits() -> [String: MusicHit] {
        (try? JSONDecoder().decode([String: MusicHit].self, from: Data(contentsOf: downloads.appendingPathComponent(".hits.json")))) ?? [:]
    }
    static func rememberedHit(source: String, id: String) -> MusicHit? { rememberedHits()["\(source):\(id)"] }

    /// Download a hit (allowed licences only) into the library with its licence sidecar, and check it decodes.
    static func download(_ hit: MusicHit, allowAttribution: Bool) async throws -> URL {
        guard Openverse.allowed(hit.license, attribution: allowAttribution) else { throw MusicLibraryError.notAllowed(hit.license) }
        let ext = (hit.filetype ?? URL(string: hit.url)?.pathExtension ?? "mp3").lowercased()
        guard Openverse.decodable.contains(ext), let remote = URL(string: hit.url), remote.scheme == "https" else {
            throw MusicLibraryError.unsupported(ext)
        }
        let safeID = hit.id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let safeSource = hit.source.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        let dest = downloads.appendingPathComponent("\(safeSource)-\(safeID).\(ext)")
        if !FileManager.default.fileExists(atPath: dest.path) {
            let (tmp, resp) = try await URLSession.shared.download(for: Openverse.request(remote))
            if let h = resp as? HTTPURLResponse, h.statusCode != 200 { throw MusicLibraryError.http(h.statusCode) }
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            // Only files AVFoundation can actually decode stay.
            guard (try? AVAudioFile(forReading: dest)).map({ $0.length > 0 }) == true else {
                try? FileManager.default.removeItem(at: dest)
                throw MusicLibraryError.unsupported(ext)
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(hit.licenseInfo).write(to: LicenseInfo.sidecar(for: dest))
        return dest
    }

    static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "aif", "aiff", "flac", "caf"]

    /// Every audio file in the library folders (not recursive below one level), with duration, a BPM estimate and
    /// loudness. Results are cached per file (path, size, date) in the downloads folder.
    static func index(_ dirs: [URL]? = nil) -> [LibraryTrack] {
        let fm = FileManager.default
        let cacheURL = downloads.appendingPathComponent(".index.json")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var cache = (try? Data(contentsOf: cacheURL)).flatMap { try? dec.decode([String: LibraryTrack].self, from: $0) } ?? [:]
        var out: [LibraryTrack] = []
        var changed = false
        for dir in dirs ?? folders {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            for u in items where audioExtensions.contains(u.pathExtension.lowercased()) {
                let mod = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if let c = cache[u.path], abs(c.modified.timeIntervalSince(mod)) < 1 { out.append(c); continue }
                guard let t = describe(u, modified: mod) else { continue }
                cache[u.path] = t
                out.append(t)
                changed = true
            }
        }
        if changed {
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try? enc.encode(cache).write(to: cacheURL)
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func describe(_ u: URL, modified: Date) -> LibraryTrack? {
        guard let dur = MusicIO.duration(u), dur > 0.5 else { return nil }
        let lic = LicenseInfo.read(for: u)
        // Analyse up to 90 s at 22.05 kHz: enough for tempo and loudness.
        let b = try? MusicIO.loadStereo(u, rate: 22050, maxSeconds: 90)
        let lufs = b.map { MusicLevels.integrated($0.left, $0.right, fs: $0.sampleRate) }.flatMap { $0.isFinite ? $0 : nil }
        return LibraryTrack(path: u.path, name: lic?.title ?? u.deletingPathExtension().lastPathComponent, duration: dur,
                            bpm: b.flatMap { estimateBPM($0.mono, fs: $0.sampleRate) }, lufs: lufs, license: lic?.license,
                            needsCredit: lic?.needsCredit ?? false, modified: modified)
    }

    /// Tempo from the autocorrelation of an onset envelope, 70–180 BPM (folded toward 80–140).
    static func estimateBPM(_ x: [Float], fs: Double) -> Double? {
        let hop = Int(fs * 0.01)
        guard x.count > hop * 600 else { return nil }
        var env: [Double] = []
        var prev = 0.0
        var i = 0
        while i + hop <= x.count {
            var ms: Float = 0
            x.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + i, 1, &ms, vDSP_Length(hop)) }
            let db = 10 * log10(max(Double(ms), 1e-12))
            env.append(max(0, db - prev))
            prev = db
            i += hop
        }
        let mean = env.reduce(0, +) / Double(env.count)
        env = env.map { $0 - mean }
        var best = 0.0, bestLag = 0
        for lag in 33...86 {  // 180 … 70 BPM at 100 blocks/s
            var s = 0.0
            for k in lag..<env.count { s += env[k] * env[k - lag] }
            let bpm = 6000 / Double(lag)
            let w = bpm >= 80 && bpm <= 140 ? 1.0 : 0.85
            if s * w > best { best = s * w; bestLag = lag }
        }
        guard bestLag > 0, best > 0 else { return nil }
        return (6000 / Double(bestLag) * 10).rounded() / 10
    }
}
