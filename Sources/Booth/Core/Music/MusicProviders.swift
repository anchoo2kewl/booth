import Foundation

// More places to get music from, beside Openverse and the user's own files:
//   ccMixter          remixes and instrumentals under CC BY (credited); no account needed
//   Internet Archive  the netlabels collection, CC0 / public domain / CC BY only; no account needed
//   Jamendo           CC0 / CC BY tracks; needs a free client id (Settings, or ~/Library/Application Support/Booth/jamendo.json)
//   YouTube           a section of a video's sound, looped under the film (your call that you may use it)
// Every search keeps to licences that fit a commercial video (never NC, ND or SA), and every download gets a
// licence sidecar, so credits follow the music into exports.

enum MusicProvider: String, CaseIterable, Identifiable, Codable {
    case openverse, ccmixter, archive, jamendo
    var id: String { rawValue }
    var title: String {
        switch self {
        case .openverse: "Openverse"
        case .ccmixter: "ccMixter"
        case .archive: "Internet Archive"
        case .jamendo: "Jamendo"
        }
    }
    /// ccMixter is CC BY throughout: always credited.
    var creditedOnly: Bool { self == .ccmixter }

    static var jamendoClientID: String? {
        if let s = UserDefaults.standard.string(forKey: "jamendoClientID"), !s.isEmpty { return s }
        let f = Processor.supportDir.appendingPathComponent("jamendo.json")
        guard let d = try? Data(contentsOf: f), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["client_id"] as? String
    }

    func search(_ q: String, allowAttribution: Bool, count: Int = 12) async throws -> [MusicHit] {
        switch self {
        case .openverse: return try await Openverse.search(q, allowAttribution: allowAttribution, minDuration: 20, count: count)
        case .ccmixter: return allowAttribution ? try await CCMixter.search(q, count: count) : []
        case .archive: return try await ArchiveMusic.search(q, allowAttribution: allowAttribution, count: count)
        case .jamendo:
            guard let id = Self.jamendoClientID else { throw MusicLibraryError.http(401) }
            return try await Jamendo.search(q, clientID: id, allowAttribution: allowAttribution, count: count)
        }
    }
}

/// "cc0" / "pdm" / "by" from a Creative Commons URL (nil for anything else: NC, ND, SA, unknown).
func ccLicense(_ url: String) -> (String, String?)? {
    let u = url.lowercased()
    if u.contains("publicdomain/zero") { return ("cc0", "1.0") }
    if u.contains("publicdomain/mark") { return ("pdm", "1.0") }
    if let r = u.range(of: "/licenses/by/") {
        let v = u[r.upperBound...].split(separator: "/").first.map(String.init)
        return ("by", v)
    }
    return nil
}

private func seconds(_ s: String?) -> Double? {
    guard let s else { return nil }
    let p = s.split(separator: ":").compactMap { Double($0) }
    return p.isEmpty ? nil : p.reduce(0) { $0 * 60 + $1 }
}

enum CCMixter {
    static func search(_ q: String, count: Int) async throws -> [MusicHit] {
        var c = URLComponents(string: "https://ccmixter.org/api/query")!
        c.queryItems = [.init(name: "f", value: "json"), .init(name: "search", value: q), .init(name: "lic", value: "by"),
                        .init(name: "sort", value: "rank"), .init(name: "limit", value: String(count * 2))]
        let (data, _) = try await URLSession.shared.data(for: Openverse.request(c.url!))
        let rows = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
        return rows.compactMap { r -> MusicHit? in
            guard let lurl = r["license_url"] as? String, let (lic, ver) = ccLicense(lurl), lic == "by",
                  let f = (r["files"] as? [[String: Any]])?.first(where: { (($0["file_format_info"] as? [String: Any])?["mime_type"] as? String) == "audio/mpeg" }),
                  let dl = f["download_url"] as? String else { return nil }
            let title = r["upload_name"] as? String ?? "Untitled", who = (r["user_real_name"] as? String) ?? (r["user_name"] as? String)
            return MusicHit(id: "\(r["upload_id"] ?? "")", title: title, creator: who, license: lic, licenseVersion: ver, licenseURL: lurl,
                            url: dl.replacingOccurrences(of: "http://", with: "https://"), landingURL: r["file_page_url"] as? String,
                            duration: seconds((f["file_format_info"] as? [String: Any])?["ps"] as? String), source: "ccmixter", filetype: "mp3",
                            attribution: "\"\(title)\" by \(who ?? "unknown") (ccmixter.org), licensed under CC BY \(ver ?? "")")
        }.prefix(count).map { $0 }
    }
}

enum ArchiveMusic {
    static let licenseURLs = ["http://creativecommons.org/publicdomain/zero/1.0/", "http://creativecommons.org/publicdomain/mark/1.0/"]
    static let byURLs = ["http://creativecommons.org/licenses/by/2.0/", "http://creativecommons.org/licenses/by/2.5/",
                         "http://creativecommons.org/licenses/by/3.0/", "http://creativecommons.org/licenses/by/4.0/"]

    static func search(_ q: String, allowAttribution: Bool, count: Int) async throws -> [MusicHit] {
        let lics = (licenseURLs + (allowAttribution ? byURLs : [])).map { "licenseurl:\"\($0)\"" }.joined(separator: " OR ")
        var c = URLComponents(string: "https://archive.org/advancedsearch.php")!
        c.queryItems = [.init(name: "q", value: "(\(q)) AND mediatype:audio AND collection:netlabels AND (\(lics))"),
                        .init(name: "fl[]", value: "identifier"), .init(name: "fl[]", value: "title"), .init(name: "fl[]", value: "creator"),
                        .init(name: "fl[]", value: "licenseurl"), .init(name: "rows", value: String(count)), .init(name: "output", value: "json")]
        let (data, _) = try await URLSession.shared.data(for: Openverse.request(c.url!))
        let docs = ((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["response"] as? [String: Any])?["docs"] as? [[String: Any]] ?? []
        // each item is a release: take its first track (an MP3 between 20 s and 10 min)
        return await withTaskGroup(of: MusicHit?.self) { g in
            for d in docs { g.addTask { try? await hit(d) } }
            var out: [MusicHit] = []
            for await h in g { if let h { out.append(h) } }
            return out
        }
    }

    static func hit(_ d: [String: Any]) async throws -> MusicHit? {
        guard let id = d["identifier"] as? String, let lurl = d["licenseurl"] as? String, let (lic, ver) = ccLicense(lurl) else { return nil }
        let (data, _) = try await URLSession.shared.data(for: Openverse.request(URL(string: "https://archive.org/metadata/\(id)")!))
        let files = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["files"] as? [[String: Any]] ?? []
        guard let f = files.first(where: { ($0["format"] as? String)?.contains("MP3") == true && (seconds($0["length"] as? String) ?? 0) >= 20 && (seconds($0["length"] as? String) ?? 0) <= 600 }),
              let name = f["name"] as? String else { return nil }
        let title = (f["title"] as? String) ?? (d["title"] as? String) ?? name
        let creator = (d["creator"] as? String) ?? (d["creator"] as? [String])?.first
        let path = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return MusicHit(id: "\(id)~\(String(name.filter { $0.isLetter || $0.isNumber }.prefix(40)))", title: title, creator: creator, license: lic, licenseVersion: ver, licenseURL: lurl,
                        url: "https://archive.org/download/\(id)/\(path)", landingURL: "https://archive.org/details/\(id)",
                        duration: seconds(f["length"] as? String), source: "archive", filetype: "mp3",
                        attribution: "\"\(title)\"\(creator.map { " by \($0)" } ?? "") (archive.org), \(lic == "by" ? "licensed under CC BY \(ver ?? "")" : "public domain")")
    }
}

enum Jamendo {
    static func search(_ q: String, clientID: String, allowAttribution: Bool, count: Int) async throws -> [MusicHit] {
        var c = URLComponents(string: "https://api.jamendo.com/v3.0/tracks/")!
        c.queryItems = [.init(name: "client_id", value: clientID), .init(name: "format", value: "json"), .init(name: "limit", value: String(count * 2)),
                        .init(name: "search", value: q), .init(name: "include", value: "licenses"), .init(name: "audioformat", value: "mp32")]
        let (data, _) = try await URLSession.shared.data(for: Openverse.request(c.url!))
        let rows = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["results"] as? [[String: Any]] ?? []
        return rows.compactMap { r -> MusicHit? in
            guard let lurl = r["license_ccurl"] as? String, let (lic, ver) = ccLicense(lurl), allowAttribution || lic != "by",
                  let audio = r["audiodownload"] as? String ?? r["audio"] as? String, !audio.isEmpty else { return nil }
            let title = r["name"] as? String ?? "Untitled", who = r["artist_name"] as? String
            return MusicHit(id: "\(r["id"] ?? "")", title: title, creator: who, license: lic, licenseVersion: ver, licenseURL: lurl, url: audio,
                            landingURL: r["shareurl"] as? String, duration: (r["duration"] as? Double) ?? (r["duration"] as? Int).map(Double.init),
                            source: "jamendo", filetype: "mp3", attribution: "\"\(title)\" by \(who ?? "unknown") (jamendo.com), licensed under CC BY \(ver ?? "")")
        }.prefix(count).map { $0 }
    }
}

// MARK: - YouTube

enum YouTubeMusic {
    enum Failure: LocalizedError {
        case noTool, failed(String)
        var errorDescription: String? {
            switch self {
            case .noTool: "YouTube needs yt-dlp (brew install yt-dlp)"
            case let .failed(m): "YouTube: \(m)"
            }
        }
    }

    static var tool: String? {
        ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static var ffmpegDir: String? {
        ["/opt/homebrew/bin", "/usr/local/bin"].first { FileManager.default.isExecutableFile(atPath: $0 + "/ffmpeg") }
    }

    private static func run(_ args: [String]) throws -> String {
        guard let tool else { throw Failure.noTool }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args + (ffmpegDir.map { ["--ffmpeg-location", $0] } ?? [])
        // outputs go to files (a full pipe would stall it), and nothing to read on stdin
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("booth-ytdlp-\(UUID().uuidString)")
        let oURL = tmp.appendingPathExtension("out"), eURL = tmp.appendingPathExtension("err")
        FileManager.default.createFile(atPath: oURL.path, contents: nil)
        FileManager.default.createFile(atPath: eURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: oURL); try? FileManager.default.removeItem(at: eURL) }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = try FileHandle(forWritingTo: oURL)
        p.standardError = try FileHandle(forWritingTo: eURL)
        try p.run()
        p.waitUntilExit()
        let o = (try? Data(contentsOf: oURL)) ?? Data(), e = (try? Data(contentsOf: eURL)) ?? Data()
        guard p.terminationStatus == 0 else {
            throw Failure.failed(String(decoding: e, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? "yt-dlp failed")
        }
        return String(decoding: o, as: UTF8.self)
    }

    /// The video's id, title and length.
    static func info(_ url: String) throws -> (id: String, title: String, duration: Double?) {
        let line = try run(["--no-playlist", "--skip-download", "--print", "%(id)s\t%(title)s\t%(duration)s", url])
            .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").first.map(String.init) ?? ""
        let f = line.components(separatedBy: "\t")
        guard f.count >= 2, !f[0].isEmpty else { throw Failure.failed("not a video") }
        return (f[0], f[1], f.count > 2 ? Double(f[2]) : nil)
    }

    /// Download `length` seconds of a video's sound from `start` (audio only) into the music library, with a
    /// sidecar that says where it came from. Returns the file and the clip.
    static func snippet(_ url: String, start: Double, length: Double) throws -> (URL, YouTubeClip) {
        let i = try info(url)
        let s = max(0, start), len = max(2, i.duration.map { min(length, $0 - s) } ?? length)
        let dir = MusicLibrary.downloads.appendingPathComponent("YouTube", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = "yt-\(i.id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })-\(Int(s))-\(Int(len))"
        let dest = dir.appendingPathComponent(base + ".m4a")
        if !FileManager.default.fileExists(atPath: dest.path) {
            // the whole soundtrack once per video (YouTube refuses partial downloads), then the section cut here
            let idPart = i.id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            let full = dir.appendingPathComponent("yt-\(idPart)-full.m4a")
            if !FileManager.default.fileExists(atPath: full.path) {
                do {
                    _ = try run(["--no-playlist", "--no-progress", "-f", "bestaudio", "-x", "--audio-format", "m4a",
                                 "-o", dir.appendingPathComponent("yt-\(idPart)-full.%(ext)s").path, url])
                } catch let Failure.failed(m) where m.contains("403") || m.contains("Forbidden") {
                    throw Failure.failed("YouTube refused the download; updating yt-dlp usually fixes it (brew upgrade yt-dlp)")
                }
                guard FileManager.default.fileExists(atPath: full.path) else { throw Failure.failed("no audio came back") }
            }
            guard let ff = ffmpegDir.map({ $0 + "/ffmpeg" }) else { throw Failure.failed("needs ffmpeg (brew install ffmpeg)") }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ff)
            p.arguments = ["-v", "error", "-y", "-ss", String(s), "-t", String(len), "-i", full.path, "-vn", "-c:a", "aac", "-b:a", "256k", dest.path]
            p.standardInput = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: dest.path) else { throw Failure.failed("couldn't cut \(Int(s))–\(Int(s + len)) s") }
        }
        let clip = YouTubeClip(url: url, title: i.title, start: s, length: len)
        let info = LicenseInfo(source: "youtube", id: i.id, title: i.title, creator: nil, license: "youtube", licenseVersion: nil, licenseURL: nil,
                               url: url, landingURL: url, attribution: "\"\(i.title)\" (YouTube, \(url), \(clockTime(s))–\(clockTime(s + len)))", fetched: Date())
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(info).write(to: LicenseInfo.sidecar(for: dest))
        return (dest, clip)
    }

    static func clockTime(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

extension MusicMix {
    /// Use a section of a YouTube video's sound as the music, looped over the film with a long crossfade.
    static func useYouTube(_ url: String, start: Double, length: Double, in p: inout Project) async throws {
        let (file, clip) = try await Task.detached { try YouTubeMusic.snippet(url, start: start, length: length) }.value
        try await use(file, in: &p)
        var s = FinishSettings.of(p)
        s.music.youtube = clip
        s.music.loop = true
        s.music.startOffset = 0
        s.music.loopLength = nil
        s.music.loopCrossfade = min(1.5, max(0.3, clip.length / 20))
        FinishSettings.save(s, to: &p)
    }
}
