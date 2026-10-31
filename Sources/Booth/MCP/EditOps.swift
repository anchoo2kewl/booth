import CoreGraphics
import Foundation

// `edit`: many changes to a project in one call, all or nothing, through the same edit model the app uses
// (TimelineEdit, transcript cuts, captions, finishing, Stage's look). Each call is one step in the project's undo
// history, kept on disk next to the project (.mcp/history), so `undo` restores the exact previous project.json and
// works across MCP restarts. The app picks up the new project.json within a second.

enum EditOps {
    typealias Op = [String: Any]

    /// Apply `ops` to the project. Returns one short line per op. Throws (and changes nothing) if any op fails.
    static func apply(_ ops: [Op], to p: inout Project) throws -> [String] {
        var log: [String] = []
        for (i, op) in ops.enumerated() {
            let name = op["op"] as? String ?? ""
            do {
                log.append(try one(name, op, &p))
            } catch {
                throw MCPError("op \(i + 1) (\(name)): \(error.localizedDescription) — nothing was changed")
            }
        }
        TimelineEdit.finish(&p.timeline)
        return log
    }

    static func num(_ op: Op, _ k: String) -> Double? { MCPArgs.num(op[k]) }
    static func req(_ op: Op, _ k: String) throws -> Double {
        guard let v = num(op, k) else { throw MCPError("\(k) is required") }
        return v
    }
    static func f(_ v: Double) -> String { String(format: "%.2f", v) }

    /// The picture track: Booth's, else Stage's screen.
    static func pictureTrack(_ tl: Timeline) -> Int? {
        tl.tracks.firstIndex { $0.role == TrackRole.picture } ?? tl.tracks.firstIndex { $0.role == StageTrack.screen }
            ?? tl.tracks.firstIndex { $0.kind == .video }
    }

    static func pictureClip(_ tl: Timeline, at t: Double) throws -> String {
        guard let i = pictureTrack(tl), let c = tl.tracks[i].clips.first(where: { $0.contains(t) }) ?? tl.tracks[i].clips.last(where: { $0.start <= t }) else {
            throw MCPError("No picture clip at \(f(t)) s")
        }
        return c.id
    }

    static func one(_ name: String, _ op: Op, _ p: inout Project) throws -> String {
        switch name {
        // MARK: Cutting
        case "cut":
            let a = try req(op, "from"), b = try req(op, "to")
            guard b > a else { throw MCPError("to must be after from") }
            let before = p.timeline.duration
            if op["ripple"] as? Bool ?? true {
                p.timeline.rippleDelete([a...b])
            } else {
                let tracks = Set(p.timeline.tracks.indices.filter { !p.timeline.tracks[$0].isLocked && !p.timeline.tracks[$0].onSourceClock })
                TimelineEdit.removeRange(&p.timeline, a, b, tracks: tracks, ripple: false)
            }
            return "cut \(f(a))–\(f(b)) (\(f(p.timeline.duration - before)) s)"

        case "cut_source":
            guard let rs = op["ranges"] as? [[Any]] else { throw MCPError("ranges [[from, to], …] is required (source seconds)") }
            let cuts = rs.compactMap { r -> CutRange? in
                guard r.count == 2, let a = MCPArgs.num(r[0]), let b = MCPArgs.num(r[1]), b > a else { return nil }
                return CutRange(start: a, end: b, reason: "cut")
            }
            return try cutWords(cuts, &p, what: "\(cuts.count) source range(s)")

        case "cut_text":
            guard let text = op["text"] as? String, !text.isEmpty else { throw MCPError("text is required") }
            let words = try transcriptWords(p)
            let hits = phrase(text, in: words.words, all: op["all"] as? Bool ?? false)
            guard !hits.isEmpty else { throw MCPError("\"\(text)\" isn't in the transcript") }
            let cuts = TranscriptEdit.remove(Set(hits.flatMap { Array($0) }), from: words.words)
            return try cutWords(cuts, &p, what: "\"\(text)\" ×\(hits.count)", clock: words.clock)

        case "fillers":
            let words = try transcriptWords(p)
            let cuts = TranscriptEdit.removeFillers(words.words)
            guard !cuts.isEmpty else { return "no fillers found" }
            return try cutWords(cuts, &p, what: "\(cuts.count) filler(s)", clock: words.clock)

        case "pauses":
            let words = try transcriptWords(p)
            let longer = num(op, "longer_than") ?? 1.0, keep = num(op, "to") ?? 0.4
            let cuts = TranscriptEdit.tightenPauses(words.words, longerThan: longer, to: keep, ends: op["ends"] as? Bool ?? false,
                                                   duration: p.timeline.duration)
            guard !cuts.isEmpty else { return "no pauses over \(f(longer)) s" }
            return try cutWords(cuts, &p, what: "\(cuts.count) pause(s) > \(f(longer)) s → \(f(keep)) s", clock: words.clock)

        case "split":
            let t = try req(op, "at")
            let only = (op["clip"] as? String).map { [$0] }
            let made = TimelineEdit.split(&p.timeline, at: t, only: only)
            return "split at \(f(t)) (\(made.count) new)"

        case "delete":
            guard let ids = op["clips"] as? [String] ?? (op["clip"] as? String).map({ [$0] }) else { throw MCPError("clips is required") }
            let before = p.timeline.duration
            TimelineEdit.delete(&p.timeline, ids, ripple: op["ripple"] as? Bool ?? false)
            return "deleted \(ids.count) clip(s) (\(f(p.timeline.duration - before)) s)"

        case "speed":
            let s = try req(op, "speed")
            let before = p.timeline.duration
            var id = op["clip"] as? String
            if id == nil {
                let a = try req(op, "from"), b = try req(op, "to")
                guard b > a else { throw MCPError("to must be after from") }
                let c = try pictureClip(p.timeline, at: a)
                TimelineEdit.split(&p.timeline, at: b, only: [c])
                TimelineEdit.split(&p.timeline, at: a, only: [c])
                // The picture piece that now starts at `from` (its linked camera and sound follow it).
                id = try pictureClip(p.timeline, at: a + 0.001)
            }
            TimelineEdit.setSpeed(&p.timeline, id!, s)
            return "speed \(f(s))× (\(f(p.timeline.duration - before)) s)"

        case "freeze":
            let t = try req(op, "at"), d = num(op, "duration") ?? 2
            let id = try (op["clip"] as? String) ?? pictureClip(p.timeline, at: t)
            guard TimelineEdit.freeze(&p.timeline, id, at: t, duration: d) != nil else { throw MCPError("Can't freeze there") }
            return "froze \(f(d)) s at \(f(t))"

        case "move":
            guard let id = op["clip"] as? String, let r = TimelineEdit.find(p.timeline, id) else { throw MCPError("clip is required") }
            let c = p.timeline.tracks[r.track].clips[r.clip]
            let d = try num(op, "by") ?? (req(op, "to") - c.start)
            TimelineEdit.move(&p.timeline, [id], by: d, toTrack: op["track"] as? String)
            return "moved \(id) by \(f(d))"

        case "trim":
            guard let id = op["clip"] as? String else { throw MCPError("clip is required") }
            let t = try req(op, "to")
            let edge: TimelineEdit.Edge = (op["edge"] as? String) == "start" ? .start : .end
            TimelineEdit.trim(&p.timeline, id, edge: edge, to: t, ripple: op["ripple"] as? Bool ?? false)
            return "trimmed \(id) \(edge == .start ? "start" : "end") to \(f(t))"

        case "enable":
            guard let ids = op["clips"] as? [String] ?? (op["clip"] as? String).map({ [$0] }) else { throw MCPError("clips is required") }
            let on = op["on"] as? Bool ?? true
            TimelineEdit.setEnabled(&p.timeline, ids, on)
            return "\(on ? "enabled" : "disabled") \(ids.count) clip(s)"

        case "transition":
            guard let id = op["clip"] as? String, let r = TimelineEdit.find(p.timeline, id) else { throw MCPError("clip is required") }
            if op["remove"] as? Bool == true {
                Transition.set(nil, on: &p.timeline.tracks[r.track].clips[r.clip])
                return "removed transition on \(id)"
            }
            let kind = Transition.Kind(rawValue: op["kind"] as? String ?? "dissolve") ?? .dissolve
            Transition.set(Transition(kind: kind, duration: num(op, "duration") ?? 0.5), on: &p.timeline.tracks[r.track].clips[r.clip])
            return "\(kind.rawValue) into \(id)"

        case "marker":
            if let id = op["remove"] as? String { TimelineEdit.removeMarker(&p.timeline, id); return "removed marker \(id)" }
            let t = try req(op, "at")
            let id = TimelineEdit.addMarker(&p.timeline, at: t, label: op["label"] as? String ?? "")
            return "marker \(id) at \(f(t))"

        // MARK: Stage segments
        case "zoom":
            guard StageProject.isStage(p) else { throw MCPError("Zooms need a Stage recording") }
            let map = TimeMap(p.timeline)
            let action = op["action"] as? String ?? (op["id"] == nil ? "add" : "update")
            if action == "auto" { StageProject.regenerateZooms(&p); return "auto zooms: \(StageProject.zooms(p).count)" }
            if action == "remove" {
                guard let id = op["id"] as? String else { throw MCPError("id is required") }
                p.timeline.withTrack(role: ZoomSegment.trackRole, kind: .effect, name: "Zoom") { $0.clips.removeAll { $0.id == id } }
                return "removed zoom \(id)"
            }
            var z: ZoomSegment
            if action == "add" {
                let a = try req(op, "from"), b = try req(op, "to")
                z = ZoomSegment(id: "manual-\(UUID().uuidString.prefix(6))", start: map.nearestSource(at: a), end: map.nearestSource(at: b),
                                level: StageProject.look(p).zoom.level, mode: .manual)
            } else {
                guard let id = op["id"] as? String, let c = StageProject.zooms(p).first(where: { $0.id == id }) else { throw MCPError("No zoom with that id") }
                z = c
                if let a = num(op, "from") { z.start = map.nearestSource(at: a) }
                if let b = num(op, "to") { z.end = map.nearestSource(at: b) }
            }
            if let l = num(op, "level") { z.level = max(1, min(6, l)) }
            if let x = num(op, "x"), let y = num(op, "y") { z.target = CGPoint(x: x, y: y); z.mode = .manual }
            if let b = op["instant"] as? Bool { z.instant = b }
            if let b = op["enabled"] as? Bool { z.enabled = b }
            guard z.end - z.start >= ZoomSegment.minimumLength else { throw MCPError("Zoom is too short (or outside the edit)") }
            p.timeline.withTrack(role: ZoomSegment.trackRole, kind: .effect, name: "Zoom") { t in
                t.clock = Track.sourceClock
                t.clips.removeAll { $0.id == z.id }
                t.clips.append(z.clip)
                t.clips.sort { $0.start < $1.start }
            }
            return "zoom \(z.id) \(f(z.level))× rec \(f(z.start))–\(f(z.end))"

        case "layout":
            guard StageProject.isStage(p) else { throw MCPError("Layouts need a Stage recording") }
            let map = TimeMap(p.timeline)
            if op["action"] as? String == "remove" {
                guard let id = op["id"] as? String else { throw MCPError("id is required") }
                p.timeline.withTrack(role: LayoutSegment.trackRole, kind: .effect, name: "Layout") { $0.clips.removeAll { $0.id == id } }
                return "removed layout \(id)"
            }
            let a = try req(op, "from"), b = try req(op, "to")
            guard let l = LayoutSegment.Layout(rawValue: op["layout"] as? String ?? "") else {
                throw MCPError("layout is overlay, cameraOnly, screenOnly or sideBySide")
            }
            let seg = LayoutSegment(id: "layout-\(UUID().uuidString.prefix(6))", start: map.nearestSource(at: a), end: map.nearestSource(at: b), layout: l)
            p.timeline.withTrack(role: LayoutSegment.trackRole, kind: .effect, name: "Layout") { t in
                t.clock = Track.sourceClock
                t.clips.append(seg.clip)
                t.clips.sort { $0.start < $1.start }
            }
            return "layout \(seg.id) \(l.rawValue) \(f(a))–\(f(b))"

        // MARK: Annotations
        case "annotate":
            return try annotate(op, &p)

        // MARK: Captions, music, finishing, look
        case "captions":
            var s = FinishSettings.of(p)
            if op["remove"] as? Bool == true {
                p.timeline.tracks.removeAll { $0.role == TrackRole.captions }
                s.export.burnCaptions = false
                FinishSettings.save(s, to: &p)
                return "captions removed"
            }
            if let st = op["style"] as? String {
                guard let preset = CaptionStyle.presets.first(where: { $0.name.lowercased() == st.lowercased() }) else {
                    throw MCPError("Caption styles: \(CaptionStyle.presets.map(\.name).joined(separator: ", "))")
                }
                s.captionStyle = preset
            } else if let st = op["style"] as? [String: Any] {
                s.captionStyle = try merged(s.captionStyle, st)
            }
            let src = op["source"] as? String ?? (Transcript.of(p) != nil || p.words != nil ? "transcript" : "script")
            let caps: [Caption]
            if src == "script" {
                caps = Captions.fromLines(p.lines, rules: s.captionStyle.rules)
                s.captionSource = .script
            } else {
                let w = Transcript.of(p)?.timelineWords(p.timeline) ?? p.words ?? []
                guard !w.isEmpty else { throw MCPError("No transcript: use transcript(make: true) first, or source: script") }
                caps = Captions.segment(w, rules: s.captionStyle.rules)
                s.captionSource = .transcript
            }
            Captions.write(caps, to: &p.timeline)
            if let b = op["burn"] as? Bool { s.export.burnCaptions = b }
            FinishSettings.save(s, to: &p)
            return "\(caps.count) captions from \(src)\(s.export.burnCaptions ? ", burned in" : "") (\(s.captionStyle.name))"

        case "music":
            if op["remove"] as? Bool == true { AudioFinishing.removeMusic(from: &p); return "music removed" }
            if let gen = op["generate"] as? [String: Any] {
                // A bed made here, fitted to the project (length, sections from the lines, speech).
                var q = p
                let spec = MusicMix.spec(for: q, base: MusicAPI.spec(gen, base: FinishSettings.of(q).music.generated ?? MusicSpec()))
                try Blocking.run { try await MusicMix.useGenerated(spec, in: &q) }
                p = q
            } else if let file = op["file"] as? String {
                let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
                guard FileManager.default.fileExists(atPath: url.path) else { throw MCPError("No file \(file)") }
                var q = p
                // Keeps the track's credit when its licence needs one, and its tempo for bar-aligned loops.
                try Blocking.run { try await MusicMix.use(url, in: &q) }
                p = q
            }
            var s = FinishSettings.of(p)
            guard s.music.sourceID != nil else { throw MCPError("file or generate{mood,…} is required (music action:search finds free tracks)") }
            if let v = num(op, "bed_db") { s.music.bedDb = v; s.music.autoBalance = true }
            if let v = num(op, "volume_db") { s.music.gainDb = v; s.music.autoBalance = false }
            if let v = num(op, "dip_db") { s.music.voiceDipDb = min(0, v) }
            if let v = op["loop"] as? Bool { s.music.loop = v }
            if let v = num(op, "fade_in") { s.music.fadeIn = v }
            if let v = num(op, "fade_out") { s.music.fadeOut = v }
            if let v = num(op, "offset") { s.music.startOffset = max(0, v) }
            if let v = op["duck"] as? Bool { s.music.duck.enabled = v }
            if let v = num(op, "duck_db") { s.music.duck.depthDb = v; s.music.duck.enabled = true }
            FinishSettings.save(s, to: &p)
            let level = s.music.autoBalance ? "\(f(s.music.bedDb)) LU under the voice" : "\(f(s.music.gainDb)) dB"
            return "music\(s.music.generated.map { " (\($0.summary))" } ?? "") \(level)\(s.music.duck.enabled ? ", ducks \(f(s.music.duck.depthDb)) dB" : "")\(s.music.loop ? ", loops" : "")"

        case "leveler":
            var s = FinishSettings.of(p)
            s.leveler.enabled = op["enabled"] as? Bool ?? true
            if let v = num(op, "target_db") { s.leveler.targetDb = v }
            if let v = num(op, "max_gain_db") { s.leveler.maxGainDb = v }
            FinishSettings.save(s, to: &p)
            return "leveler \(s.leveler.enabled ? "on" : "off")"

        case "fade":
            var s = FinishSettings.of(p)
            if let v = num(op, "in") { s.fadeIn = v }
            if let v = num(op, "out") { s.fadeOut = v }
            FinishSettings.save(s, to: &p)
            return "fade in \(f(s.fadeIn)) s, out \(f(s.fadeOut)) s"

        case "loudness":
            let v = try req(op, "lufs")
            p.outputLUFS = v
            if StageProject.isStage(p) {
                var l = StageProject.look(p)
                l.audio.micLUFS = v
                try p.setDocument(StageProject.modeID, l)
            }
            return "output loudness \(f(v)) LUFS"

        case "look":
            guard StageProject.isStage(p) else { throw MCPError("Looks are for Stage recordings") }
            var look = StageProject.look(p)
            if let name = op["preset"] as? String {
                guard let pre = StageLook.preset(name) else {
                    throw MCPError("Looks: \(StageLook.presets.map(\.name).joined(separator: ", "))")
                }
                look = pre
            }
            var over = op
            for k in ["op", "preset"] { over.removeValue(forKey: k) }
            if !over.isEmpty { look = try merged(look, over) }
            let zoomChanged = look.zoom != StageProject.look(p).zoom
            try p.setDocument(StageProject.modeID, look)
            if zoomChanged { StageProject.regenerateZooms(&p) }
            return "look \(look.name)\(over.isEmpty ? "" : " (+\(over.keys.sorted().joined(separator: ",")))")"

        case "title":
            guard let t = op["title"] as? String, !t.isEmpty else { throw MCPError("title is required") }
            p.title = t
            return "title \"\(t)\""

        default:
            throw MCPError("Unknown op. Ops: cut, cut_source, cut_text, fillers, pauses, split, delete, speed, freeze, move, trim, enable, transition, marker, zoom, layout, annotate, captions, music, leveler, fade, loudness, look, title")
        }
    }

    // MARK: Helpers

    /// A Codable value with some fields replaced from a JSON object (unknown fields are an error, not ignored).
    static func merged<T: Codable>(_ base: T, _ over: [String: Any]) throws -> T {
        let b = try JSONValue(encoding: base)
        let o = try JSONValue(decodingJSONObject: over)
        if case let .object(bo) = b, case let .object(oo) = o {
            let unknown = oo.keys.filter { bo[$0] == nil }
            if !unknown.isEmpty { throw MCPError("Unknown field(s) \(unknown.sorted().joined(separator: ", ")). Fields: \(bo.keys.sorted().joined(separator: ", "))") }
        }
        return try Lenient.merge(b, o).decode(T.self)
    }

    struct Words { var words: [TimedWord]; var clock: String }

    /// The transcript to cut by: the project's transcript (on the picture's clock), else Booth's take words.
    static func transcriptWords(_ p: Project) throws -> Words {
        if let t = Transcript.of(p), !t.words.isEmpty { return Words(words: t.words, clock: t.clock) }
        if let w = p.words, !w.isEmpty { return Words(words: w, clock: "timeline") }
        throw MCPError("No transcript yet: call transcript with make: true")
    }

    static func cutWords(_ cuts: [CutRange], _ p: inout Project, what: String, clock: String = "recording") throws -> String {
        let merged = TranscriptEdit.merge(cuts)
        guard !merged.isEmpty else { throw MCPError("Nothing to cut") }
        let before = p.timeline.duration
        if clock == "timeline" {
            p.timeline.rippleDelete(merged.map { $0.start...$0.end })
        } else {
            CuttingRoomModel.cutTranscript(&p.timeline, merged)
        }
        return "cut \(what) (\(f(p.timeline.duration - before)) s)"
    }

    /// Word index ranges where `text` (normalised) appears in `words`.
    static func phrase(_ text: String, in words: [TimedWord], all: Bool) -> [ClosedRange<Int>] {
        let q = text.split(whereSeparator: \.isWhitespace).map { TranscriptEdit.norm(String($0)) }.filter { !$0.isEmpty }
        guard !q.isEmpty, words.count >= q.count else { return [] }
        let w = words.map { TranscriptEdit.norm($0.w) }
        var out: [ClosedRange<Int>] = []
        var i = 0
        while i <= w.count - q.count {
            if Array(w[i..<(i + q.count)]) == q {
                out.append(i...(i + q.count - 1))
                if !all { break }
                i += q.count
            } else {
                i += 1
            }
        }
        return out
    }

    static func annotate(_ op: Op, _ p: inout Project) throws -> String {
        let action = op["action"] as? String ?? (op["id"] == nil ? "add" : "update")
        if action == "remove" {
            guard let id = op["id"] as? String, let r = TimelineEdit.find(p.timeline, id) else { throw MCPError("No annotation with that id") }
            p.timeline.tracks[r.track].clips.remove(at: r.clip)
            p.timeline.tracks.removeAll { $0.kind == .overlay && $0.clips.isEmpty && $0.role != Overlays.trackRole }
            return "removed \(id)"
        }
        var fields = op
        for k in ["op", "action", "id", "kind", "from", "to", "frame", "opacity", "text"] { fields.removeValue(forKey: k) }
        func frame(_ a: inout Annotation) throws {
            if let fr = op["frame"] as? [Any] {
                let v = fr.compactMap(MCPArgs.num)
                guard v.count == 4 else { throw MCPError("frame is [x, y, w, h] in 0…1 of the frame (top-left origin)") }
                a.frame = Param(Rect(x: v[0], y: v[1], w: v[2], h: v[3]))
            }
            if let o = num(op, "opacity") { a.opacity = Param(o) }
            if let t = op["text"] as? String { a.text = t }
            if !fields.isEmpty { a = try merged(a, fields) }
        }
        if action == "add" {
            guard let k = Annotation.Kind(rawValue: op["kind"] as? String ?? "") else {
                throw MCPError("kind: \(Annotation.Kind.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            let a0 = try req(op, "from"), b0 = try req(op, "to")
            let def: Rect
            switch k {
            case .text: def = Rect(x: 0.3, y: 0.08, w: 0.4, h: 0.1)
            case .arrow: def = Rect(x: 0.35, y: 0.35, w: 0.15, h: 0.15)
            case .keystrokes: def = Rect(x: 0.5, y: 0.88, w: 0, h: 0)
            case .spotlight, .magnifier: def = Rect(x: 0, y: 0, w: 0, h: 0)
            default: def = Rect(x: 0.35, y: 0.35, w: 0.3, h: 0.2)
            }
            var a = Annotation(kind: k, frame: def, text: k == .text ? "Text" : nil)
            try frame(&a)
            let c = a.clip(start: a0, end: max(b0, a0 + 0.1))
            let role = Overlays.freeTrackRole(p.timeline, start: c.start, end: c.end)
            let n = role == Overlays.trackRole ? "Annotations" : "Annotations \(role.split(separator: "-").last ?? "")"
            p.timeline.withTrack(role: role, kind: .overlay, name: n) { $0.clips.append(c); $0.clips.sort { $0.start < $1.start } }
            return "\(k.rawValue) \(c.id) \(f(c.start))–\(f(c.end))"
        }
        guard let id = op["id"] as? String, let r = TimelineEdit.find(p.timeline, id),
              var a = Annotation(clip: p.timeline.tracks[r.track].clips[r.clip]) else { throw MCPError("No annotation with that id") }
        try frame(&a)
        var c = p.timeline.tracks[r.track].clips[r.clip]
        Annotation.set(a, on: &c)
        if let s = num(op, "from") { c.start = s }
        if let e = num(op, "to") { c.end = max(e, c.start + 0.1) }
        p.timeline.tracks[r.track].clips[r.clip] = c
        return "updated \(id)"
    }
}

/// Undo history for MCP edits: the exact project.json before each `edit` call, on disk.
enum EditHistory {
    static let limit = 50

    static func dir(_ p: Project, _ which: String) -> URL {
        let d = MCPCache.dir(p).appendingPathComponent("history/\(which)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Snapshots, oldest first: `000012.json` is a project.json, `000013.scene.json` a Board scene.json.
    static func stack(_ p: Project, _ which: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir(p, which), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func number(_ u: URL) -> Int { Int(u.lastPathComponent.prefix { $0.isNumber }) ?? 0 }
    private static func isScene(_ u: URL) -> Bool { u.lastPathComponent.hasSuffix(".scene.json") }

    static func push(_ data: Data, _ p: Project, _ which: String, scene: Bool = false) throws {
        let n = (stack(p, which).last.map(number) ?? 0) + 1
        try data.write(to: dir(p, which).appendingPathComponent(String(format: scene ? "%06d.scene.json" : "%06d.json", n)))
        let s = stack(p, which)
        if s.count > limit { for u in s.prefix(s.count - limit) { try? FileManager.default.removeItem(at: u) } }
    }

    /// Record the project (or, with `scene`, its Board scene.json) as it was before an edit, and forget anything
    /// that was undone.
    static func record(before data: Data, _ p: Project, scene: Bool = false) throws {
        try push(data, p, "undo", scene: scene)
        for u in stack(p, "redo") { try? FileManager.default.removeItem(at: u) }
    }

    /// Step back (or forward) `steps` times. Returns how many steps were taken.
    static func step(_ p: Project, undo: Bool, steps: Int) throws -> Int {
        var done = 0
        for _ in 0..<max(1, steps) {
            guard let top = stack(p, undo ? "undo" : "redo").last else { break }
            let scene = isScene(top)
            let file: URL
            if scene {
                guard let b = BoardProject.bundleURL(try ProjectStore.find(p.id)) else { break }
                file = b.appendingPathComponent("scene.json")
            } else {
                file = ProjectStore.fileURL(p.id)
            }
            let current = try Data(contentsOf: file)
            try push(current, p, undo ? "redo" : "undo", scene: scene)
            let restored = try Data(contentsOf: top)
            try restored.write(to: file, options: .atomic)
            if !scene { ProjectStore.noteBaseline(p.id, restored) }
            try FileManager.default.removeItem(at: top)
            done += 1
        }
        return done
    }

    static func depth(_ p: Project) -> (undo: Int, redo: Int) { (stack(p, "undo").count, stack(p, "redo").count) }
}
