import Foundation

/// One entry point for music, shared by the CLI and the MCP `music` tool. Every result is a small JSON object:
/// rows instead of objects for lists, numbers rounded, no raw audio.
enum MusicAPI {
    enum APIError: LocalizedError {
        case missing(String), unknown(String)
        var errorDescription: String? {
            switch self {
            case let .missing(k): "Missing \(k)"
            case let .unknown(a): "Unknown music action \(a) (search, library, generate, add, mix, report, preview, credits, remove)"
            }
        }
    }

    /// At most two decimals, as a decimal number so JSON prints 254.7 rather than 254.69999999999999.
    static func r1(_ v: Double?) -> Any {
        guard let v, v.isFinite else { return NSNull() }
        return NSDecimalNumber(string: String(format: "%.2f", v))
    }

    static func double(_ a: [String: Any], _ k: String) -> Double? {
        if let d = a[k] as? Double { return d }
        if let i = a[k] as? Int { return Double(i) }
        if let s = a[k] as? String { return Double(s) }
        return nil
    }

    static func bool(_ a: [String: Any], _ k: String) -> Bool? {
        if let b = a[k] as? Bool { return b }
        if let s = a[k] as? String { return ["true", "1", "on", "yes"].contains(s.lowercased()) }
        if let i = a[k] as? Int { return i != 0 }
        return nil
    }

    /// A generator spec from loose arguments (mood, tempo, key, minor, seed, length, intensity, drums, sections).
    static func spec(_ a: [String: Any], base: MusicSpec = MusicSpec()) -> MusicSpec {
        var s = base
        if let m = (a["mood"] as? String).flatMap(MusicMood.init(rawValue:)) { s.mood = m }
        if let v = double(a, "tempo") { s.tempo = v }
        if let v = a["key"] {
            if let k = v as? Int { s.key = k }
            else if let str = v as? String { s.key = Int(str) ?? MusicSpec.keyNames.firstIndex { $0.lowercased() == str.lowercased() } }
        }
        if let v = bool(a, "minor") { s.minor = v }
        if let v = double(a, "seed") { s.seed = UInt64(max(0, v)) }
        if let v = double(a, "length") { s.length = v }
        if let v = double(a, "intensity") { s.intensity = v }
        if let v = bool(a, "drums") { s.drums = v }
        if let v = a["sections"] as? [Double] { s.sections = v }
        else if let v = a["sections"] as? String { s.sections = v.split(separator: ",").compactMap { Double($0) } }
        return s
    }

    static func load(_ ref: Any?) throws -> Project {
        guard let r = ref as? String else { throw APIError.missing("project") }
        return try ProjectStore.find(r)
    }

    static func settingsBrief(_ m: MusicSettings) -> [String: Any] {
        [
            "auto": m.autoBalance, "bed": r1(m.bedDb), "gain": r1(m.gainDb), "duck": m.duck.enabled ? r1(m.duck.depthDb) : 0, "pause": m.duck.enabled ? r1(m.duck.depthDb) : 0,
            "band": m.duck.enabled ? r1(m.duck.speechBandDb) : 0, "attack": r1(m.duck.attack), "release": r1(m.duck.release), "dip": r1(m.voiceDipDb), "fade_in": r1(m.fadeIn),
            "fade_out": r1(m.fadeOut), "offset": r1(m.startOffset), "loop": m.loop, "bpm": r1(m.bpm),
            "loop_length": r1(m.loopLength), "crossfade": r1(m.loopCrossfade), "start_at": r1(m.startAt), "end_at": r1(m.endAt),
            "tone": r1(m.toneDb), "width": r1(m.width), "youtube": m.youtube.map { "\($0.title) @\(Int($0.start)) s +\(Int($0.length)) s" } ?? NSNull(),
            "generated": m.generated.map { $0.summary } ?? NSNull(),
        ]
    }

    /// `action` with `args`; `project` is a project id or "latest" where the action needs one.
    static func call(_ action: String, _ a: [String: Any]) throws -> [String: Any] {
        switch action {
        case "search":
            guard let q = a["query"] as? String ?? a["q"] as? String else { throw APIError.missing("query") }
            let by = bool(a, "allow_attribution") ?? bool(a, "by") ?? false
            let n = Int(double(a, "n") ?? 8)
            // provider: openverse (default) | ccmixter | archive | jamendo | all
            let which = (a["provider"] as? String ?? "openverse").lowercased()
            let providers = which == "all" ? MusicProvider.allCases.filter { $0 != .jamendo || MusicProvider.jamendoClientID != nil }
                                           : [MusicProvider(rawValue: which) ?? .openverse]
            let hits = try Blocking.run { () async throws -> [MusicHit] in
                var out: [MusicHit] = []
                for pr in providers {
                    if pr == .openverse {
                        out += try await Openverse.search(q, allowAttribution: by, minDuration: double(a, "min") ?? 20, maxDuration: double(a, "max"), count: n)
                    } else if let h = try? await pr.search(q, allowAttribution: by, count: n) { out += h }
                }
                return out
            }
            MusicLibrary.rememberHits(hits)
            return ["cols": "id (add source <source>:<id>), licence, seconds, title, creator, source",
                    "rows": hits.map { [$0.id, $0.license, r1($0.duration), String($0.title.prefix(60)), $0.creator ?? "", $0.source] }]
        case "library":
            let dirs = (a["folders"] as? [String])?.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let t = MusicLibrary.index(dirs)
            return ["cols": "name, seconds, bpm, lufs, licence, path",
                    "rows": t.prefix(Int(double(a, "n") ?? 30)).map { [$0.name, r1($0.duration), r1($0.bpm), r1($0.lufs), $0.license ?? "", $0.path] },
                    "total": t.count]
        case "generate":
            if a["project"] != nil {
                var p = try load(a["project"])
                let base = FinishSettings.of(p).music.generated ?? MusicSpec()
                let s = MusicMix.spec(for: p, base: spec(a, base: base))
                try Blocking.run { try await MusicMix.useGenerated(s, in: &p) }
                try ProjectStore.save(p)
                return ["music": s.summary, "length": r1(s.length), "sections": s.sections.map { r1($0) }]
            }
            let s = spec(a)
            let dir = MusicLibrary.downloads.appendingPathComponent("Generated", isDirectory: true)
            let url = try MusicGenerator.file(s, in: dir)
            let an = MusicAnalysis.of(try MusicIO.loadStereo(url, rate: MusicGenerator.rate))
            return ["path": url.path, "music": s.summary, "lufs": r1(an.lufs), "true_peak": r1(an.truePeak), "problems": an.problems]
        case "add":
            var p = try load(a["project"])
            guard let src = a["source"] as? String else { throw APIError.missing("source (gen, a file path, or openverse:<id>)") }
            if src == "gen" || src == "generate" {
                return try call("generate", a)
            }
            if src.hasPrefix("youtube:") || src.contains("youtube.com/") || src.contains("youtu.be/") {
                // a section of a YouTube video, looped under the film: start, length (seconds)
                let link = src.hasPrefix("youtube:") ? String(src.dropFirst("youtube:".count)) : src
                let start = double(a, "start") ?? 0, length = double(a, "length") ?? max(45, p.videoDuration.rounded(.up))
                try Blocking.run { try await MusicMix.useYouTube(link, start: start, length: length, in: &p) }
                try ProjectStore.save(p)
                let m = FinishSettings.of(p).music
                return ["music": m.youtube?.title ?? "", "section": "\(r1(m.youtube?.start)) + \(r1(m.youtube?.length)) s, looped",
                        "credit": p.credits.first { $0.role == "music" }?.attribution ?? NSNull()]
            }
            var url: URL
            if let colon = src.firstIndex(of: ":"), let pr = MusicProvider(rawValue: String(src[..<colon])), pr != .openverse,
               let hit = MusicLibrary.rememberedHit(source: pr.rawValue, id: String(src[src.index(after: colon)...])) {
                let by = bool(a, "allow_attribution") ?? bool(a, "by") ?? (hit.license == "by")
                url = try Blocking.run { try await MusicLibrary.download(hit, allowAttribution: by) }
            } else if src.hasPrefix("openverse:") {
                let id = String(src.dropFirst("openverse:".count))
                let by = bool(a, "allow_attribution") ?? bool(a, "by") ?? false
                url = try Blocking.run { try await MusicLibrary.download(try await Openverse.track(id), allowAttribution: by) }
            } else {
                url = URL(fileURLWithPath: (src as NSString).expandingTildeInPath)
            }
            let bpm = double(a, "bpm")
            try Blocking.run { try await MusicMix.use(url, in: &p, bpm: bpm) }
            try ProjectStore.save(p)
            return ["music": url.lastPathComponent, "credit": p.credits.first { $0.role == "music" }?.attribution ?? NSNull()]
        case "mix":
            var p = try load(a["project"])
            var s = FinishSettings.of(p)
            var m = s.music
            if let v = bool(a, "auto") { m.autoBalance = v }
            if let v = double(a, "bed") { m.bedDb = max(-30, min(-2, v)) }
            if let v = double(a, "band") { m.duck.speechBandDb = max(0, min(12, v)) }
            if let v = double(a, "gain") { m.gainDb = v; if a["auto"] == nil { m.autoBalance = false } }
            if let v = double(a, "duck") { m.duck.enabled = v > 0; if v > 0 { m.duck.depthDb = min(24, v) } }
            // pause: dB the music rises when nobody speaks; 0 keeps it at its level under the voice (ducking stays on)
            if let v = double(a, "pause") { m.duck.enabled = true; m.duck.depthDb = max(0, min(24, v)) }
            if let v = double(a, "attack") { m.duck.attack = v }
            if let v = double(a, "release") { m.duck.release = v }
            if let v = double(a, "hold") { m.duck.hold = v }
            if let v = double(a, "dip") { m.voiceDipDb = min(0, v) }
            if let v = double(a, "fade_in") ?? double(a, "fadein") { m.fadeIn = v }
            if let v = double(a, "fade_out") ?? double(a, "fadeout") { m.fadeOut = v }
            if let v = double(a, "offset") { m.startOffset = max(0, v) }
            if let v = bool(a, "loop") { m.loop = v }
            if a["loop_length"] != nil { m.loopLength = double(a, "loop_length").flatMap { $0 > 0 ? $0 : nil } }
            if let v = double(a, "crossfade") { m.loopCrossfade = max(0.01, min(4, v)) }
            if let v = double(a, "start_at") { m.startAt = max(0, v) }
            if a["end_at"] != nil { m.endAt = double(a, "end_at").flatMap { $0 > 0 ? $0 : nil } }
            if let v = double(a, "tone") { m.toneDb = max(-9, min(4, v)) }
            if let v = double(a, "width") { m.width = max(0, min(1.5, v)) }
            s.music = m
            if let v = double(a, "master") { s.masterLUFS = min(max(v, FinishSettings.masterRange.lowerBound), FinishSettings.masterRange.upperBound) }
            FinishSettings.save(s, to: &p)
            try ProjectStore.save(p)
            var o = settingsBrief(m)
            o["master"] = r1(s.masterLUFS)
            return o
        case "report":
            let p = try load(a["project"])
            let r = try MusicMix.report(p)
            return ["voice": r1(r.voiceLUFS), "bed": r1(r.musicBedLUFS), "bed_vs_voice": r1(r.bedVsVoice),
                    "under_speech": r1(r.musicUnderSpeechLUFS), "gaps": r1(r.musicInGapsLUFS), "voice_over_music": r1(r.voiceOverMusic),
                    "mix": r1(r.mixLUFS), "true_peak": r1(r.truePeak), "masking_margin": r1(r.maskingMarginDb), "masking": r.masking,
                    "notes": r.notes, "settings": settingsBrief(FinishSettings.of(p).music)]
        case "preview":
            let p = try load(a["project"])
            let from = double(a, "from") ?? 0, to = double(a, "to") ?? (from + 15)
            return ["path": try MusicMix.preview(p, from: from, to: to).path, "seconds": r1(to - from)]
        case "keep":
            // keep the project's generated music in the library, owned by `owner` (default: the copyright setting)
            let p = try load(a["project"])
            if let o = a["owner"] as? String, !o.isEmpty, bool(a, "remember") ?? false { MusicKeep.owner = o }
            let url = try Blocking.run { try await MusicKeep.keep(p, name: a["name"] as? String, owner: a["owner"] as? String) }
            return ["path": url.path, "copyright": LicenseInfo.read(for: url)?.attribution ?? ""]
        case "owner":
            if let o = a["owner"] as? String { MusicKeep.owner = o }
            return ["owner": MusicKeep.owner]
        case "credits":
            let p = try load(a["project"])
            return ["credits": p.credits.map(\.attribution)]
        case "remove":
            var p = try load(a["project"])
            AudioFinishing.removeMusic(from: &p)
            try ProjectStore.save(p)
            return ["music": NSNull()]
        default:
            throw APIError.unknown(action)
        }
    }

    static func json(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}

enum MusicCommands {
    /// CLI shapes for the actions not handled in MusicCLI.
    static func run(_ sub: String, _ a: [String]) throws {
        var args: [String: Any] = MusicCLI.kv(a)
        // Positional words: not key=value, not a --flag, not the value after --n.
        var plain: [String] = []
        var skip = false
        for w in a {
            if skip { skip = false; continue }
            if w == "--n" { skip = true; continue }
            let link = w.hasPrefix("youtube:") || w.hasPrefix("http")
            if (w.contains("=") && !link) || w.hasPrefix("--") { continue }
            plain.append(w)
        }
        if a.contains("--by") { args["by"] = true }
        if let i = a.firstIndex(of: "--n"), i + 1 < a.count { args["n"] = a[i + 1] }
        var action = sub
        switch sub {
        case "search": args["query"] = plain.joined(separator: " ")
        case "get": action = "add"; args["source"] = "openverse:\(plain.first ?? "")"; args["project"] = plain.dropFirst().first
            if args["project"] == nil {
                let id = plain.first ?? ""
                let by = args["by"] as? Bool ?? false
                let url = try Blocking.run { try await MusicLibrary.download(try await Openverse.track(id), allowAttribution: by) }
                print(MusicAPI.json(["path": url.path, "license": LicenseInfo.read(for: url)?.license ?? ""]))
                return
            }
        case "library": if !plain.isEmpty { args["folders"] = plain }
        case "add":
            args["project"] = plain.first
            args["source"] = plain.dropFirst().first
        case "mix", "report", "credits", "remove", "keep":
            args["project"] = plain.first
        case "owner":
            if !plain.isEmpty { args["owner"] = plain.joined(separator: " ") }
        case "preview":
            args["project"] = plain.first
            if plain.count > 2 { args["from"] = plain[1]; args["to"] = plain[2] }
        default:
            print(MusicCLI.usage); exit(2)
        }
        print(MusicAPI.json(try MusicAPI.call(action, args)))
    }
}
