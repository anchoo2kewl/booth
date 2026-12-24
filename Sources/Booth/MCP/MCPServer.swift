import AVFoundation
import Foundation

/// `Booth mcp`: a stdio JSON-RPC (MCP) server over the same projects the app shows, built to be cheap in tokens.
/// - Replies are short text (capped near 6 KB, with a `cursor` to page on) or one small JPEG for seeing.
/// - A long session is understood through `overview` (cached analysis), not by watching it.
/// - Changes go in one batched `edit` call; `undo` restores the exact project file.
/// - The running app is driven over a local socket (`app`); everything else works on files, and the app picks up
///   project.json changes within a second.
enum MCPServer {
    struct ToolError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    enum Reply {
        case text(String)
        case image(Data, String)
    }

    static let budget = 6000

    /// Version 2026-07-28 has no session: each request states its version in `_meta`. Older clients use `initialize`.
    static let stateless = "2026-07-28"
    static let versions = [stateless, "2025-11-25", "2025-06-18"]
    static let serverInfo = ["name": "booth", "version": "0.3.0"]

    static func run() {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id = msg["id"]
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            guard id != nil else { continue }   // notifications need no reply
            let meta = params["_meta"] as? [String: Any] ?? [:]
            let stated = meta["io.modelcontextprotocol/protocolVersion"]
            if let version = stated as? String, !versions.contains(version) {
                fail(id, -32022, "Unsupported protocol version", ["supported": versions, "requested": version])
                continue
            }
            let capabilities = meta["io.modelcontextprotocol/clientCapabilities"]
            let modern = stated as? String == stateless || method == "server/discover" || (stated == nil && capabilities != nil)
            if (stated != nil && !(stated is String)) || (modern && (stated as? String != stateless || !(capabilities is [String: Any]))) {
                fail(id, -32602, "The request must state its version and client capabilities")
                continue
            }
            func reply(_ id: Any?, _ result: [String: Any], cache: Bool = false) {
                var result = result
                if modern {
                    result["resultType"] = "complete"
                    result["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
                    if cache { result["ttlMs"] = 300_000; result["cacheScope"] = "private" }
                }
                send(["jsonrpc": "2.0", "id": id!, "result": result])
            }
            switch method {
            case "server/discover":
                reply(id, ["supportedVersions": versions, "capabilities": ["tools": [:]],
                           "instructions": instructions], cache: true)
            case "initialize" where !modern:
                let asked = params["protocolVersion"] as? String
                let version = versions.dropFirst().first { $0 == asked } ?? "2025-06-18"
                reply(id, ["protocolVersion": version,
                           "capabilities": ["tools": [:]],
                           "serverInfo": serverInfo,
                           "instructions": instructions])
            case "ping" where !modern:
                reply(id, [:])
            case "tools/list":
                reply(id, ["tools": tools], cache: true)
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                do {
                    switch try call(name, args) {
                    case let .text(s):
                        reply(id, ["content": [["type": "text", "text": s]]])
                    case let .image(d, s):
                        reply(id, ["content": [["type": "image", "data": d.base64EncodedString(), "mimeType": "image/jpeg"],
                                               ["type": "text", "text": s]]])
                    }
                } catch {
                    reply(id, ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
                }
            default:
                fail(id, -32601, "Unknown method \(method)")
            }
        }
    }

    static let instructions = """
    Booth makes videos: Stage records the screen (cursor, clicks and keys kept separately, then auto-polished), Cutting \
    Room edits, Booth voices any video against timed lines (teleprompter). Work cheaply: list_projects → overview (what \
    happens when, from cached analysis: windows, clicks, typing, on-screen text, speech) → look only where you need to \
    see (one small contact sheet) → edit with many ops in one call (cuts, speed, zooms, callouts, captions, music, look) \
    → render_preview to check → export (background job; poll job). For a voice-over: draft_script gives beats with time \
    windows → lines action:set writes the lines in one call → check_fit lists only lines that don't fit → the person \
    reads in the app (app action:record_start kind:full). Times are timeline seconds. Every edit is undoable (undo). \
    Lines are checked claims: keep facts exact and don't add absolutes.
    """

    // MARK: - Tools (short descriptions: they cost tokens on every turn)

    static let P = str("Project id (default latest)")
    static let S: [String: Any] = ["type": "string"], N: [String: Any] = ["type": "number"], I: [String: Any] = ["type": "integer"]
    static let B: [String: Any] = ["type": "boolean"], A: [String: Any] = ["type": "array", "items": [:]], O: [String: Any] = ["type": "object"]

    static var tools: [[String: Any]] { baseTools + [motionTool] }

    static let baseTools: [[String: Any]] = [
        tool("list_projects", "Projects: id, title, length, lines, contents.", [:]),
        tool("create_project", "New project from video, recording (.boothrec, moved in) or script (.md). Lines from lines [{text,start?,finish?}] | import (.srt/.vtt/.txt/.md) | text | draft_from_audio.",
             ["video": S, "recording": S, "script": S, "title": S, "lines": A, "import": S, "text": S, "draft_from_audio": B]),
        tool("project", "One project in brief: tracks, lines, takes, transcript, finishing, look, undo depth.", ["project": P]),
        tool("overview", "What happens when (cached): segments with window, clicks, typing, shortcuts, on-screen text; speech; transcript excerpt. detail: brief|full; cursor pages.",
             ["project": P, "detail": S, "cursor": I]),
        tool("look", "See frames as ONE small JPEG: contact sheet over from..to (count ≤16) or times, or one frame at `at` (crop [x,y,w,h] 0..1). width px; raw = source picture. Board projects show the motion scene live.",
             ["project": P, "from": N, "to": N, "count": I, "times": A, "at": N, "crop": A, "width": I, "raw": B]),
        tool("transcript", "What's said, one line per sentence with times (from/to, cursor). make:true transcribes first.",
             ["project": P, "from": N, "to": N, "make": B, "cursor": I]),
        tool("search", "Find text in transcript, on-screen text, window titles, lines → times.", ["project": P, "query": S], required: ["query"]),
        tool("draft_script", "Voice-over beats: windows with what's on screen, what was said, syllable budget. pace syll/s; min/max beat s (3/9).",
             ["project": P, "pace": N, "min": N, "max": N]),
        tool("lines", "Timed lines. action get | set (lines [{start,finish,text}] replaces all) | add{text,start?,finish?,at?} | delete{line} | split{line,word?} | merge{line} | times{line,start,finish} | text{line,text} | revert{line}.",
             ["project": P, "action": S, "lines": A, "line": I, "text": S, "start": N, "finish": N, "at": N, "word": I]),
        tool("check_fit", "Lines that don't fit their windows at the reader's pace (fitting ones only counted).", ["project": P, "pace": N, "line": I]),
        tool("edit", """
             Many changes, one undo step, all or nothing. ops [{op,…}]: cut{from,to,ripple?} cut_source{ranges} cut_text{text,all?} \
             fillers pauses{longer_than,to} split{at,clip?} delete{clips,ripple?} speed{from,to|clip,speed} freeze{at,duration} \
             move{clip,to|by} trim{clip,edge,to} enable{clips,on} transition{clip,kind,duration} marker{at,label} \
             zoom{action:add|update|remove|auto,id,from,to,level,x,y} layout{from,to,layout} \
             annotate{action,id,kind:text|arrow|box|highlight|blur|pixelate|keystrokes|spotlight|magnifier,from,to,frame:[x,y,w,h],text,color,…} \
             captions{source:transcript|script,style,burn,remove} music{file|generate{mood,tempo,seed,intensity,drums},bed_db,volume_db,dip_db,duck,duck_db,fade_in,fade_out,offset,loop,remove} \
             leveler{enabled,target_db} fade{in,out} loudness{lufs} look{preset,…fields} title{title}. dry_run checks only.
             """, ["project": P, "ops": A, "dry_run": B], required: ["ops"]),
        tool("undo", "Undo (redo:true redoes) the last edit calls; restores the exact project file.", ["project": P, "steps": I, "redo": B]),
        tool("render_preview", "Quick low-res MP4 of from..to (height 360) + a 6-frame sheet.", ["project": P, "from": N, "to": N, "height": I]),
        tool("export", "Background export (poll job). format h264|hevc|prores422|prores422HQ|gif|m4a|wav|mp3|passthrough; height, fps, quality low|medium|high|max, captions none|srt|vtt|both, burn_captions, gif_width, gif_fps; path (default Exports).",
             ["project": P, "path": S, "format": S, "height": I, "fps": N, "quality": S, "captions": S, "burn_captions": B, "gif_width": N, "gif_fps": N]),
        tool("job", "Background job status; no id lists them.", ["id": S]),
        tool("send_to_booth", "Render the edit into a new Booth project with lines drafted from the speech (job).", ["project": P]),
        tool("find_music", "Audio files in ~/Music and the project (path, length).", ["query": S, "project": P]),
        tool("music", """
             Background music. action search{query,provider:openverse|ccmixter|archive|jamendo|all,by?,n?} (free music: CC0/PD; \
             by:true adds credited CC BY; ccMixter is CC BY only) | library (your own folders) | \
             generate{mood:calm|uplifting|tech|warm|pulse|ambient|piano|cinematic|inspiring|corporate|playful|lofi|chill|synthwave|\
             darktech|suspense|news|drive (upbeat four-on-the-floor, crisp plucks),tempo,key,minor,seed,intensity,drums} (made here, fitted to the project) | \
             add{source:gen|path|openverse:<id>|ccmixter:<id>|archive:<id>|jamendo:<id> (from a search)|youtube:<url>, start, length} \
             (youtube: that section of the video's sound, looped over the film) | mix{bed (LU the music sits under the voice while it speaks, as heard after ducking; -12; up to -2),band (extra dB the music's \
             speech band ducks while the voice speaks, 6),master (finished mix LUFS, -14),gain (fixed dB),pause (dB the music rises when nobody speaks; 0 = same as under the voice),duck (0 = off),attack, \
             release,dip,fade_in,fade_out,offset (s into the track),loop_length (s of it to loop; 0 = all),crossfade (s at each loop), \
             start_at,end_at (where in the film it plays; 0 = end),tone (dB, - darker + brighter),width (0 mono … 1.5 wide),loop} | \
             report (voice/bed/ducking/masking) | preview{from,to} (m4a to listen) | credits | remove | \
             keep{name?,owner?} (keep the project's generated music in the library for any project; tagged © owner, no credit needed) | \
             owner{owner?} (who music made in Booth is copyright of).
             """, ["project": P, "action": S, "query": S, "provider": S, "by": B, "n": I, "mood": S, "tempo": N, "key": S, "minor": B, "seed": I,
                    "intensity": N, "drums": B, "source": S, "start": N, "length": N, "bed": N, "gain": N, "pause": N, "name": S, "owner": S, "duck": N, "attack": N, "release": N,
                    "dip": N, "fade_in": N, "fade_out": N, "offset": N, "loop_length": N, "crossfade": N, "start_at": N, "end_at": N, "tone": N,
                    "width": N, "loop": B, "band": N, "master": N, "from": N, "to": N], required: ["action"]),
        tool("voice", "Booth takes. action transcribe (measure the read) | analyze | process (cleanup + mux; preset, settings {targetLUFS…}, output) | presets.",
             ["project": P, "action": S, "preset": S, "settings": O, "output": S, "which": S], required: ["action"]),
        tool("script_file", "Lines as a file. action save (linked .md) | export{path .md/.srt/.vtt/.txt} | list{dir}.",
             ["project": P, "action": S, "path": S, "dir": S], required: ["action"]),
        tool("app", """
             Drive the running app (starts it). action status | open_project{project} | set_mode{mode:booth|stage|cuttingRoom|board} | play | pause \
             | seek{t} | select_line{line} | open_teleprompter | record_start{kind:full|line|stage, line, source:display|window|area, window, \
             mic, camera, system_audio, countdown, new_project} | record_pause | marker | record_stop | board{project, select:id|[ids]|null, \
             shot:id|null, seek, play, zoom:px/s|"fit", view:camera|free, auto_key, library} (Board editor UI; opens the project in Board; \
             replies with its state: selection, playhead, camera, view, auto-key) | board_debug{snapshot:path.png} \
             | render{project} (queue a Board picture render in the app) | jobs{id?} (renders and exports: status, progress, \
             seconds left) | cancel_job{id} | process{preset?} (process the open project's takes with the app's own choices: \
             plosives, studio sound; nothing when already processed with exactly those) | quick_export (the open project, \
             picture as it is + finished soundtrack, to Movies/Booth/Exports; follow it with jobs).
             """, ["action": S, "project": S, "id": S, "mode": S, "t": N, "line": I, "kind": S, "source": S, "window": S, "mic": B, "camera": B,
                   "system_audio": B, "countdown": B, "new_project": B, "select": ["description": "element id, [ids] or null"], "shot": S,
                   "seek": N, "play": B, "zoom": ["description": "timeline px per second, or \"fit\""], "view": S, "auto_key": B, "library": B,
                   "snapshot": S, "preset": S], required: ["action"]),
    ]

    static func tool(_ name: String, _ desc: String, _ props: [String: Any], required: [String] = []) -> [String: Any] {
        ["name": name, "description": desc, "inputSchema": ["type": "object", "properties": props, "required": required]]
    }
    static func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }

    // MARK: - Dispatch

    /// Old tool names keep working (not listed, so they cost nothing).
    static func alias(_ name: String, _ a: [String: Any]) -> (String, [String: Any]) {
        var a = a
        switch name {
        case "get_project": return ("project", a)
        case "edit_line": a["action"] = a["revert"] as? Bool == true ? "revert" : "text"; return ("lines", a)
        case "add_line": a["action"] = "add"; return ("lines", a)
        case "delete_line": a["action"] = "delete"; return ("lines", a)
        case "set_line_times": a["action"] = "times"; return ("lines", a)
        case "split_line": a["action"] = "split"; return ("lines", a)
        case "merge_line": a["action"] = "merge"; return ("lines", a)
        case "set_lines": a["action"] = "set"; return ("lines", a)
        case "save_script": a["action"] = "save"; return ("script_file", a)
        case "export_script": a["action"] = "export"; return ("script_file", a)
        case "list_scripts": a["action"] = "list"; return ("script_file", a)
        case "open_script": a["script"] = a["path"]; return ("create_project", a)
        case "transcribe": a["action"] = "transcribe"; return ("voice", a)
        case "analyze": a["action"] = "analyze"; return ("voice", a)
        case "presets": a["action"] = "presets"; return ("voice", a)
        case "process_and_export": a["action"] = "process"; return ("voice", a)
        default: return (name, a)
        }
    }

    static func call(_ rawName: String, _ rawArgs: [String: Any]) throws -> Reply {
        let (name, a) = alias(rawName, rawArgs)
        func project() throws -> Project { try ProjectStore.find(a["project"] as? String ?? "latest") }
        switch name {
        case "list_projects":
            return .text(listProjects())
        case "create_project":
            return .text(try createProject(a))
        case "project":
            return .text(try projectSummary(project()))
        case "overview":
            return .text(try overview(project(), full: (a["detail"] as? String) == "full", cursor: a["cursor"] as? Int))
        case "look":
            return try look(project(), a)
        case "transcript":
            return .text(try transcript(project(), a))
        case "search":
            guard let q = a["query"] as? String, !q.isEmpty else { throw ToolError(message: "query is required") }
            return .text(try search(project(), q))
        case "draft_script":
            return .text(try draftScript(project(), a))
        case "lines":
            return .text(try lines(project(), a))
        case "check_fit":
            return .text(try checkFit(project(), a))
        case "edit":
            return .text(try edit(project(), a))
        case "undo":
            let p = try project()
            let before = p.timeline.duration
            let n = try EditHistory.step(p, undo: !(a["redo"] as? Bool ?? false), steps: a["steps"] as? Int ?? 1)
            let q = try ProjectStore.find(p.id)
            let d = EditHistory.depth(q)
            return .text("\(a["redo"] as? Bool == true ? "redone" : "undone") \(n) · \(f(before))→\(f(q.timeline.duration)) s · undo \(d.undo) / redo \(d.redo)")
        case "render_preview":
            return try renderPreview(project(), a)
        case "export":
            let p = try project()
            let s = try Produce.settings(a, base: FinishSettings.of(p).export)
            let url = (a["path"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? MediaLibrary.exports.appendingPathComponent(s.filename(for: p))
            let j = try Produce.export(p, settings: s, to: url)
            return .text("job \(j.id) started → \(url.path) (poll job)")
        case "job":
            if let id = a["id"] as? String {
                guard let s = Produce.find(id) else { throw ToolError(message: "No job \(id)") }
                return .text(compact(s))
            }
            Produce.lock.lock(); defer { Produce.lock.unlock() }
            let all = Produce.jobs.values.sorted { $0.started < $1.started }.map { compact($0.summary) }
            return .text(all.isEmpty ? "no jobs" : all.joined(separator: "\n"))
        case "send_to_booth":
            let j = try Produce.sendToBooth(project())
            return .text("job \(j.id) started (poll job)")
        case "find_music":
            return .text(findMusic(a["query"] as? String, project: try? project()))
        case "music":
            var args = a
            let action = (a["action"] as? String) ?? ""
            // Search and library don't need a project; the rest default to the latest one.
            if args["project"] == nil, !["search", "library"].contains(action), let id = try? project().id {
                args["project"] = id
            }
            return .text(MusicAPI.json(try MusicAPI.call(action, args)))
        case "voice":
            return .text(try voice(project(), a))
        case "script_file":
            return .text(try scriptFile(a))
        case "motion":
            return try motion(a)
        case "app":
            return .text(try app(a))
        default:
            throw ToolError(message: "Unknown tool \(rawName)")
        }
    }

    // MARK: - Formatting

    static func f(_ v: Double) -> String { String(format: "%.2f", v) }
    static func t(_ v: Double) -> String { LookSheet.time(v) }
    static func clip(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n - 1)) + "…" : s }
    /// Doubles to at most 2 decimals, so 10.38 doesn't print as 10.380000000000001.
    static func tidy(_ v: Any) -> Any {
        if let d = v as? Double, !(v is Int) { return Produce.dec(d, 2) }
        if let a = v as? [Any] { return a.map(tidy) }
        if let o = v as? [String: Any] { return o.mapValues(tidy) }
        return v
    }

    static func compact(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: tidy(o), options: [.sortedKeys, .withoutEscapingSlashes]) else { return "\(o)" }
        return String(decoding: d, as: UTF8.self)
    }

    /// Lines up to the budget; the rest is one `cursor` away.
    static func page(_ head: [String], _ rows: [String], cursor: Int?, tool: String) -> String {
        var out = head
        var size = head.reduce(0) { $0 + $1.utf8.count + 1 }
        let start = max(0, cursor ?? 0)
        var i = start
        while i < rows.count {
            let n = rows[i].utf8.count + 1
            if size + n > budget, i > start { break }
            out.append(rows[i]); size += n; i += 1
        }
        if i < rows.count { out.append("… \(rows.count - i) more: \(tool) cursor=\(i)") }
        return out.joined(separator: "\n")
    }

    // MARK: - Projects

    static func listProjects() -> String {
        let rows = ProjectStore.list().map { p -> String in
            var bits = [p.id, "\"\(clip(p.title, 44))\"", "\(f(p.timeline.duration > 0 ? p.timeline.duration : p.videoDuration)) s"]
            if !p.lines.isEmpty { bits.append("\(p.lines.count) lines") }
            if StageProject.isStage(p) { bits.append("stage") }
            if !p.passes.isEmpty { bits.append("\(p.passes.count) takes") }
            if Transcript.of(p) != nil { bits.append("transcript") }
            return bits.joined(separator: " · ")
        }
        return rows.isEmpty ? "no projects" : rows.joined(separator: "\n")
    }

    static func createProject(_ a: [String: Any]) throws -> String {
        let path = { (k: String) -> URL? in (a[k] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }
        var p: Project
        if let rec = path("recording") {
            p = try ProjectStore.create(recording: rec, title: a["title"] as? String)
            StageProject.prepare(&p)
            try ProjectStore.save(p)
        } else if let script = path("script") ?? (a["video"] == nil ? path("import").flatMap { $0.pathExtension.lowercased() == "md" ? $0 : nil } : nil) {
            var url = script
            if !FileManager.default.fileExists(atPath: url.path) {
                let name = script.lastPathComponent
                url = ProjectStore.scriptsDir.appendingPathComponent(name.hasSuffix(".md") ? name : name + ".md")
            }
            p = try Blocking.run { try await ProjectStore.open(script: url) }
            try ensureReference(&p)
        } else {
            guard let video = path("video") else { throw ToolError(message: "video, recording or script is required") }
            let split = LineImport.Split(rawValue: a["split"] as? String ?? "paragraphs") ?? .paragraphs
            let title = a["title"] as? String
            p = try Blocking.run { () -> Project in
                let dur = try await AVURLAsset(url: video).load(.duration).seconds
                var lines: [ScriptLine] = []
                if let given = a["lines"] as? [[String: Any]] {
                    lines = try explicitLines(given, duration: dur)
                } else if let imp = a["import"] as? String {
                    lines = try LineImport.lines(from: URL(fileURLWithPath: (imp as NSString).expandingTildeInPath), duration: dur, split: split)
                } else if let text = a["text"] as? String {
                    lines = LineImport.spread(LineImport.pieces(text, split: split), duration: dur)
                } else if a["draft_from_audio"] as? Bool == true {
                    lines = try await ProjectStore.draftLines(fromAudioOf: video, duration: dur)
                }
                return try await ProjectStore.create(video: video, title: title, lines: lines)
            }
        }
        return "created " + (try projectSummary(p))
    }

    static func projectSummary(_ p: Project) throws -> String {
        var out: [String] = []
        let pic = p.timeline.sources.first { $0.hasVideo == true }
        out.append("\(p.id) · \"\(p.title)\" · \(f(p.timeline.duration > 0 ? p.timeline.duration : p.videoDuration)) s"
                   + (pic.flatMap { s in s.width.map { "\($0)×\(s.height ?? 0)" } }.map { " · \($0)" } ?? ""))
        if let rec = StageProject.recordingSource(p) { out.append("stage recording \(rec.path)") } else { out.append("picture \(p.videoPath)") }
        out.append("tracks: " + p.timeline.tracks.filter { !$0.clips.isEmpty }.map { "\($0.role ?? $0.id)(\($0.clips.count))" }.joined(separator: " "))
        var l = "lines \(p.lines.count)"
        if !p.lines.isEmpty {
            let fits = ProjectStore.fit(p)
            let over = fits.filter { $0.status == "over" }.count
            l += " (\(over) over at \(f(p.pace)) syll/s)"
        }
        if !p.passes.isEmpty { l += " · takes \(p.passes.count)\(p.processedIsCurrent ? ", processed" : "")" }
        if let tr = Transcript.of(p) { l += " · transcript \(tr.words.count) words" } else if let w = p.words { l += " · take words \(w.count)" }
        out.append(l)
        let s = FinishSettings.of(p)
        var fin = "finish: loudness \(f(p.outputLUFS ?? -14)) LUFS"
        if s.leveler.enabled { fin += " · leveler" }
        if s.music.sourceID != nil {
            fin += " · music\(s.music.generated.map { " (\($0.mood.rawValue))" } ?? "") "
                + (s.music.autoBalance ? "\(f(s.music.bedDb)) LU under voice" : "\(f(s.music.gainDb)) dB") + (s.music.duck.enabled ? " ducked" : "")
        }
        if !p.credits.isEmpty { fin += " · \(p.credits.count) credit\(p.credits.count == 1 ? "" : "s")" }
        let caps = Captions.read(p.timeline).count
        if caps > 0 { fin += " · \(caps) captions\(s.export.burnCaptions ? " burned" : "")" }
        out.append(fin)
        if StageProject.isStage(p) {
            let look = StageProject.look(p)
            out.append("look \(look.name) · \(look.aspect.rawValue) \(Int(look.outputHeight))p\(Int(look.fps)) · zooms \(StageProject.zooms(p).count) · layouts \(StageProject.layouts(p).count)")
        }
        let d = EditHistory.depth(p)
        out.append("markers \(p.timeline.markers?.count ?? 0) · undo \(d.undo) / redo \(d.redo)")
        return out.joined(separator: "\n")
    }

    // MARK: - Understanding

    /// Source span → timeline span (nil when it was cut out entirely).
    static func onTimeline(_ map: TimeMap, _ s: Double, _ e: Double) -> (Double, Double)? {
        if map.pieces.isEmpty || map.isIdentity { return (s, e) }
        let r = map.ranges(source: s, e)
        guard let a = r.first?.lowerBound, let b = r.last?.upperBound else { return nil }
        return (a, b)
    }

    static func overview(_ p: Project, full: Bool, cursor: Int?) throws -> String {
        let an = try SessionAnalysis.of(p)
        let map = TimeMap(p.timeline)
        var head: [String] = []
        var h = "\(p.id) · \(f(p.timeline.duration)) s"
        if let w = an.width, let hh = an.height { h += " · \(w)×\(hh)" }
        if let fps = an.fps { h += " · \(Int(fps.rounded())) fps" }
        h += an.stage ? " · stage recording" : " · video"
        if !map.isIdentity && !map.pieces.isEmpty { h += " · edited (\(map.pieces.count) pieces)" }
        head.append(h)
        let talk = an.speech.reduce(0) { $0 + $1.e - $1.s }
        if an.duration > 0 {
            var sp = "speech \(Int((talk / an.duration * 100).rounded()))%"
            let gaps = zip(an.speech, an.speech.dropFirst()).filter { $1.s - $0.e >= 2 }
                .compactMap { onTimeline(map, $0.e, $1.s) }.prefix(10).map { "\(t($0.0))–\(t($0.1))" }
            if !gaps.isEmpty { sp += " · silences ≥2 s: " + gaps.joined(separator: ", ") }
            if an.speech.isEmpty { sp = "no speech detected" }
            head.append(sp)
        }
        if !an.idle.isEmpty {
            let idle = an.idle.compactMap { onTimeline(map, $0.s, $0.e) }.prefix(10).map { "\(t($0.0))–\(t($0.1))" }
            head.append("idle (no input ≥3 s): " + idle.joined(separator: ", "))
        }
        head.append("segments (time | where | did | on screen):")
        var rows: [String] = []
        for g in an.segments {
            guard let (a, b) = onTimeline(map, g.s, g.e) else { continue }
            var where_ = [g.app, g.title].compactMap { $0 }.joined(separator: " — ")
            if where_.isEmpty { where_ = "scene" }
            var did: [String] = []
            if g.clicks > 0 { did.append("\(g.clicks) click\(g.clicks == 1 ? "" : "s")") }
            if let ty = g.typed { did.append("typed \"\(ty)\"") }
            if !g.shortcuts.isEmpty { did.append(g.shortcuts.joined(separator: " ")) }
            if g.scrolls > 0 { did.append("scroll") }
            if g.idle { did.append("idle") }
            let ocr = (g.ocr ?? []).prefix(full ? 6 : 2).map { "\"\(clip($0, full ? 60 : 40))\"" }.joined(separator: " ")
            rows.append("\(t(a))–\(t(b)) | \(clip(where_, 50)) | \(did.isEmpty ? "-" : did.joined(separator: ", ")) | \(ocr)")
        }
        // A short transcript excerpt (the transcript tool has all of it).
        let sents = sentences(timelineWords(p))
        if !sents.isEmpty {
            rows.append("said (\(sents.count) sentences\(sents.count > 12 && !full ? ", first 12; transcript has all" : "")):")
            for s in sents.prefix(full ? 40 : 12) { rows.append("\(t(s.t)) \(clip(s.text, 110))") }
        }
        return page(head, rows, cursor: cursor, tool: "overview")
    }

    static func timelineWords(_ p: Project) -> [TimedWord] {
        if let tr = Transcript.of(p) { return tr.timelineWords(p.timeline) }
        return p.words ?? []
    }

    /// Words grouped into sentences (end punctuation, a pause over 0.8 s, or 24 words).
    static func sentences(_ words: [TimedWord]) -> [(t: Double, e: Double, text: String)] {
        var out: [(Double, Double, String)] = []
        var cur: [TimedWord] = []
        func flush() {
            guard let a = cur.first, let b = cur.last else { return }
            out.append((a.s, b.e, cur.map(\.w).joined(separator: " ")))
            cur = []
        }
        for (i, w) in words.enumerated() {
            if let last = cur.last, w.s - last.e > 0.8 { flush() }
            cur.append(w)
            let end = w.w.hasSuffix(".") || w.w.hasSuffix("?") || w.w.hasSuffix("!")
            if end || cur.count >= 24 || i == words.count - 1 { flush() }
        }
        return out
    }

    static func transcript(_ p: Project, _ a: [String: Any]) throws -> String {
        var p = p
        if a["make"] as? Bool == true {
            guard TranscriptionService.isAvailable else { throw ToolError(message: "Transcription needs whisper: run scripts/install-models.sh") }
            let before = try Data(contentsOf: ProjectStore.fileURL(p.id))
            let words: [TimedWord]
            var clock = "recording"
            if let rec = StageProject.recordingURL(p) {
                words = try Blocking.run { try await Transcript.transcribe(recording: rec) }
            } else if let pic = Transcript.pictureSourceURL(p) {
                words = try Blocking.run { try await Transcript.transcribe(media: pic) }
            } else {
                throw ToolError(message: "Nothing to transcribe")
            }
            if StageProject.recordingURL(p) == nil && Transcript.pictureSourceURL(p) == nil { clock = "timeline" }
            var tr = Transcript(words: words)
            tr.clock = clock
            Transcript.save(tr, to: &p)
            try ProjectStore.save(p)
            try EditHistory.record(before: before, p)
        }
        let words = timelineWords(p)
        guard !words.isEmpty else { return "no transcript yet: transcript make:true" }
        let lo = MCPArgs.num(a["from"]) ?? 0, hi = MCPArgs.num(a["to"]) ?? .infinity
        let rows = sentences(words).filter { $0.e > lo && $0.t < hi }.map { "\(t($0.t)) \($0.text)" }
        return page(["\(words.count) words"], rows, cursor: a["cursor"] as? Int, tool: "transcript")
    }

    static func search(_ p: Project, _ query: String) throws -> String {
        let q = query.lowercased()
        var hits: [(Double, String)] = []
        let words = timelineWords(p)
        let phrase = EditOps.phrase(query, in: words, all: true)
        for r in phrase.prefix(10) {
            let ctx = words[max(0, r.lowerBound - 5)...min(words.count - 1, r.upperBound + 5)].map(\.w).joined(separator: " ")
            hits.append((words[r.lowerBound].s, "said: …\(ctx)…"))
        }
        if let an = try? SessionAnalysis.of(p) {
            let map = TimeMap(p.timeline)
            for g in an.segments {
                guard let (a, _) = onTimeline(map, g.s, g.e) else { continue }
                if let line = (g.ocr ?? []).first(where: { $0.lowercased().contains(q) }) { hits.append((a, "screen: \"\(clip(line, 60))\"")) }
                if let ti = g.title, ti.lowercased().contains(q) { hits.append((a, "window: \(clip(ti, 60))")) }
                if let ty = g.typed, ty.lowercased().contains(q) { hits.append((a, "typed: \(ty)")) }
            }
        }
        for l in p.lines where l.text.lowercased().contains(q) { hits.append((l.start, "line \(l.n): \(clip(l.text, 70))")) }
        hits.sort { $0.0 < $1.0 }
        guard !hits.isEmpty else { return "no match for \"\(query)\"" }
        return hits.prefix(25).map { "\(t($0.0)) \($0.1)" }.joined(separator: "\n") + (hits.count > 25 ? "\n… \(hits.count - 25) more" : "")
    }

    static func draftScript(_ p: Project, _ a: [String: Any]) throws -> String {
        let an = try SessionAnalysis.of(p)
        let map = TimeMap(p.timeline)
        let pace = MCPArgs.num(a["pace"]) ?? p.pace
        let minLen = MCPArgs.num(a["min"]) ?? 3, maxLen = MCPArgs.num(a["max"]) ?? 9
        // Segments on the timeline, long ones split at their quietest point (or in equal parts).
        var beats: [(s: Double, e: Double, g: SessionAnalysis.Segment?)] = an.segments.compactMap { g in
            onTimeline(map, g.s, g.e).map { ($0.0, $0.1, g) }
        }
        if beats.isEmpty { beats = [(0, p.timeline.duration, nil)] }
        var split: [(s: Double, e: Double, g: SessionAnalysis.Segment?)] = []
        for b in beats {
            let len = b.e - b.s
            if len <= maxLen { split.append(b); continue }
            let n = Int((len / maxLen).rounded(.up))
            for k in 0..<n { split.append((b.s + len * Double(k) / Double(n), b.s + len * Double(k + 1) / Double(n), b.g)) }
        }
        var merged: [(s: Double, e: Double, g: SessionAnalysis.Segment?)] = []
        for b in split {
            if let last = merged.last, b.e - b.s < minLen || last.e - last.s < minLen, b.e - last.s <= maxLen * 1.3 {
                merged[merged.count - 1].e = b.e
            } else {
                merged.append(b)
            }
        }
        let words = timelineWords(p)
        let head = ["\(merged.count) beats · pace \(f(pace)) syll/s (≈ \(f(pace / 1.45)) words/s); leave ~15% of each window free"]
        var rows: [String] = []
        for (i, b) in merged.enumerated() {
            let win = b.e - b.s
            let syl = Int((win * 0.85 * pace).rounded())
            var shows: [String] = []
            if let g = b.g {
                let w = [g.app, g.title].compactMap { $0 }.joined(separator: " — ")
                if !w.isEmpty { shows.append(clip(w, 40)) }
                if g.clicks > 0 { shows.append("\(g.clicks) clicks") }
                if let ty = g.typed { shows.append("types \"\(clip(ty, 24))\"") }
                if !g.shortcuts.isEmpty { shows.append(g.shortcuts.prefix(3).joined(separator: " ")) }
                if let o = g.ocr?.first { shows.append("\"\(clip(o, 40))\"") }
            }
            var row = "\(i + 1). \(t(b.s))–\(t(b.e)) (\(f(win)) s, ~\(syl) syl) \(shows.joined(separator: "; "))"
            let said = words.filter { $0.s >= b.s && $0.s < b.e }.map(\.w).joined(separator: " ")
            if !said.isEmpty { row += " | said: \(clip(said, 90))" }
            rows.append(row)
        }
        return page(head, rows, cursor: a["cursor"] as? Int, tool: "draft_script")
    }

    // MARK: - Lines

    /// Save `p` after `change`, as one undoable step.
    static func mutate(_ p: Project, _ change: (inout Project) throws -> Void) throws -> Project {
        let before = try Data(contentsOf: ProjectStore.fileURL(p.id))
        var q = p
        try change(&q)
        try ProjectStore.save(q)
        try EditHistory.record(before: before, q)
        return q
    }

    static func lineRows(_ p: Project, only: Set<Int>? = nil) -> [String] {
        p.lines.filter { only?.contains($0.n) ?? true }.map { "\($0.n) \(f($0.start))–\(f($0.finish)) \($0.text)" }
    }

    static func lines(_ p: Project, _ a: [String: Any]) throws -> String {
        let action = a["action"] as? String ?? "get"
        let n = a["line"] as? Int
        switch action {
        case "get":
            return page(["\(p.lines.count) lines"], lineRows(p), cursor: a["cursor"] as? Int, tool: "lines")
        case "set":
            guard let given = a["lines"] as? [[String: Any]], !given.isEmpty else { throw ToolError(message: "lines [{start, finish, text}] is required") }
            let q = try mutate(p) { q in
                var ls = try explicitLines(given, duration: q.videoDuration)
                ls.sort { $0.start < $1.start }
                for i in ls.indices {
                    ls[i].n = i + 1
                    ls[i].start = max(0, ls[i].start)
                    if i + 1 < ls.count { ls[i].finish = min(ls[i].finish, ls[i + 1].start - 0.01) }
                    ls[i].finish = min(max(ls[i].finish, ls[i].start + LineEdit.minWindow), q.videoDuration)
                }
                q.lines = ls
            }
            return try checkFit(q, [:], header: "set \(q.lines.count) lines")
        case "add":
            guard let text = a["text"] as? String else { throw ToolError(message: "text is required") }
            var added = 0
            let q = try mutate(p) { q in
                let at = MCPArgs.num(a["at"]) ?? q.lines.last.map { $0.finish } ?? 0
                added = try LineEdit.add(&q, text: text, at: at, start: MCPArgs.num(a["start"]), finish: MCPArgs.num(a["finish"]), onScreen: "")
            }
            return "added line \(added)\n" + lineRows(q, only: [added]).joined()
        case "delete":
            guard let n else { throw ToolError(message: "line is required") }
            let q = try mutate(p) { try LineEdit.delete(&$0, line: n) }
            return "deleted \(n); \(q.lines.count) lines"
        case "split":
            guard let n else { throw ToolError(message: "line is required") }
            let q = try mutate(p) { try LineEdit.split(&$0, line: n, beforeWord: a["word"] as? Int) }
            return lineRows(q, only: [n, n + 1]).joined(separator: "\n")
        case "merge":
            guard let n else { throw ToolError(message: "line is required") }
            let q = try mutate(p) { try LineEdit.merge(&$0, line: n) }
            return lineRows(q, only: [n]).joined(separator: "\n")
        case "times":
            guard let n else { throw ToolError(message: "line is required") }
            let q = try mutate(p) { try LineEdit.setTimes(&$0, line: n, start: MCPArgs.num(a["start"]), finish: MCPArgs.num(a["finish"])) }
            return fitRow(ProjectStore.fit(q).first { $0.n == n })
        case "text", "revert":
            guard let n else { throw ToolError(message: "line is required") }
            let q = try mutate(p) { q in
                guard let i = q.lines.firstIndex(where: { $0.n == n }) else { throw ProjectError.noLine(n) }
                if action == "revert" {
                    q.lines[i].text = q.lines[i].original
                } else {
                    guard let text = (a["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                        throw ToolError(message: "text is required")
                    }
                    q.lines[i].text = text
                }
            }
            return fitRow(ProjectStore.fit(q).first { $0.n == n })
        default:
            throw ToolError(message: "action: get, set, add, delete, split, merge, times, text, revert")
        }
    }

    static func fitRow(_ l: ProjectStore.LineFit?) -> String {
        guard let l else { return "no such line" }
        var s = "\(l.n) \(l.status) · est \(f(l.estimated)) / window \(f(l.window)) s"
        if let m = l.measured { s += " · read \(f(m))" }
        return s + " · \(clip(l.text, 80))"
    }

    static func checkFit(_ p: Project, _ a: [String: Any], header: String? = nil) throws -> String {
        var p = p
        try ensureReference(&p)
        if let pace = MCPArgs.num(a["pace"]) { p.measuredPace = pace }
        var fits = ProjectStore.fit(p)
        if let n = a["line"] as? Int { fits = fits.filter { $0.n == n } }
        var counts: [String: Int] = [:]
        for l in fits { counts[l.status, default: 0] += 1 }
        var out: [String] = []
        if let header { out.append(header) }
        out.append("pace \(f(p.pace)) (\(a["pace"] != nil ? "override" : p.paceSource)) · " + counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
        for l in fits where l.status != "fits" { out.append(fitRow(l) + (l.note.isEmpty ? "" : " — \(l.note)")) }
        return out.joined(separator: "\n")
    }

    // MARK: - Editing

    static func edit(_ p: Project, _ a: [String: Any]) throws -> String {
        guard let ops = a["ops"] as? [[String: Any]], !ops.isEmpty else { throw ToolError(message: "ops [{op, …}] is required") }
        var q = p
        if StageProject.isStage(q) { StageProject.prepare(&q) }
        let before = q.timeline.duration
        let log = try EditOps.apply(ops, to: &q)
        if a["dry_run"] as? Bool == true {
            return "dry run ok · \(ops.count) ops · \(f(before))→\(f(q.timeline.duration)) s\n" + log.map { "- " + $0 }.joined(separator: "\n")
        }
        let beforeData = try Data(contentsOf: ProjectStore.fileURL(p.id))
        try ProjectStore.save(q)
        try EditHistory.record(before: beforeData, q)
        let d = EditHistory.depth(q)
        return "ok · \(ops.count) ops · \(f(before))→\(f(q.timeline.duration)) s · undo \(d.undo)\n" + log.map { "- " + $0 }.joined(separator: "\n")
    }

    // MARK: - Seeing and producing

    static func look(_ p: Project, _ a: [String: Any]) throws -> Reply {
        let raw = a["raw"] as? Bool ?? false
        if BoardProject.isBoard(p), !raw, a["crop"] == nil, let b = BoardProject.bundleURL(p), let m = try? MotionDocument.load(b) {
            // A Board project: the motion scene as it is now (edits show before the picture is re-rendered).
            let times: [Double]
            if let at = MCPArgs.num(a["at"]) { times = [at] }
            else if let ts = (a["times"] as? [Any])?.compactMap(MCPArgs.num), !ts.isEmpty { times = Array(ts.prefix(16)) }
            else {
                let from = MCPArgs.num(a["from"]) ?? 0, to = min(MCPArgs.num(a["to"]) ?? m.duration, m.duration)
                times = LookSheet.spread(from: from, to: to, count: min(16, max(1, a["count"] as? Int ?? 6)))
            }
            let w = times.count == 1 ? min(1920, max(160, a["width"] as? Int ?? 960)) : min(640, max(120, a["width"] as? Int ?? 320))
            let jpg = try motionLook(p, times: times, width: w)
            return .image(jpg, "motion \(times.count == 1 ? "frame \(t(times[0]))" : "\(times.count) frames \(t(times.first!))…\(t(times.last!))") · \(jpg.count / 1024) KB (raw: the project's picture)")
        }
        if let at = MCPArgs.num(a["at"]) {
            let w = min(1920, max(160, a["width"] as? Int ?? 960))
            var crop = (a["crop"] as? [Any])?.compactMap(MCPArgs.num) ?? []
            if crop.count != 4 { crop = [] }
            let render = crop.isEmpty ? Double(w) : min(1920, Double(w) / max(0.1, crop[2]))
            guard var img = try LookSheet.frames(p, times: [at], maxWidth: render, raw: raw).first?.image else {
                throw ToolError(message: "No frame at \(f(at)) s")
            }
            if !crop.isEmpty { img = LookSheet.crop(img, crop) }
            img = LookSheet.scaled(img, width: w)
            let jpg = LookSheet.jpeg(img, quality: 0.7)
            return .image(jpg, "frame \(t(at))\(raw ? " (raw)" : "") · \(img.width)×\(img.height) · \(jpg.count / 1024) KB")
        }
        let d = p.timeline.duration
        let times: [Double]
        if let ts = (a["times"] as? [Any])?.compactMap(MCPArgs.num), !ts.isEmpty {
            times = Array(ts.prefix(16))
        } else {
            let from = MCPArgs.num(a["from"]) ?? 0, to = MCPArgs.num(a["to"]) ?? d
            times = LookSheet.spread(from: from, to: min(to, d), count: min(16, max(1, a["count"] as? Int ?? 6)))
        }
        let tw = min(640, max(120, a["width"] as? Int ?? 320))
        let tiles = try LookSheet.frames(p, times: times, maxWidth: Double(tw), raw: raw)
        let cols = a["columns"] as? Int ?? (times.count <= 4 ? times.count : times.count <= 9 ? 3 : 4)
        guard let sheet = LookSheet.sheet(tiles, tileWidth: tw, columns: cols) else { throw ToolError(message: "No frames") }
        let jpg = LookSheet.jpeg(sheet, quality: 0.6)
        return .image(jpg, "\(times.count) frames \(t(times.first ?? 0))…\(t(times.last ?? 0))\(raw ? " (raw)" : "") · \(jpg.count / 1024) KB")
    }

    static func renderPreview(_ p: Project, _ a: [String: Any]) throws -> Reply {
        let from = MCPArgs.num(a["from"]) ?? 0, to = min(MCPArgs.num(a["to"]) ?? p.timeline.duration, p.timeline.duration)
        guard to > from else { throw ToolError(message: "to must be after from") }
        let q = Produce.range(p, from: from, to: to)
        var s = ExportSettings()
        s.format = .h264
        s.height = a["height"] as? Int ?? 360
        s.fps = 30
        s.quality = .low
        let url = MCPCache.dir(p).appendingPathComponent(String(format: "preview-%.1f-%.1f.mp4", from, to))
        let job = try Produce.job(q)
        try Blocking.run { _ = try await ExportService.export(job, settings: s, to: url) }
        let desc = (try? Blocking.run { try await Produce.describe(url) }) ?? ""
        let tiles = try LookSheet.frames(p, times: LookSheet.spread(from: from, to: to, count: 6), maxWidth: 320, raw: false)
        guard let sheet = LookSheet.sheet(tiles, tileWidth: 320, columns: 3) else { return .text("\(url.path) · \(desc)") }
        return .image(LookSheet.jpeg(sheet, quality: 0.6), "\(url.path) · \(desc)")
    }

    static func findMusic(_ query: String?, project: Project?) -> String {
        let exts: Set<String> = ["mp3", "m4a", "wav", "aif", "aiff", "flac", "caf", "aac"]
        let fm = FileManager.default
        var roots = [fm.urls(for: .musicDirectory, in: .userDomainMask)[0]]
        if let p = project { roots.append(p.dir) }
        let q = query?.lowercased()
        var found: [URL] = []
        for root in roots {
            guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let u as URL in e {
                // Booth's own takes and renders aren't music.
                if ["passes", "Projects-backup", ".mcp", "recordings"].contains(where: { u.path.contains("/\($0)") }) { e.skipDescendants(); continue }
                if e.level > 5 { e.skipDescendants(); continue }
                guard exts.contains(u.pathExtension.lowercased()) else { continue }
                let name = u.lastPathComponent.lowercased()
                if ["composite.wav", "processed.wav"].contains(name) { continue }
                if let q, !name.contains(q), !u.deletingLastPathComponent().lastPathComponent.lowercased().contains(q) { continue }
                found.append(u)
                if found.count >= 30 { break }
            }
        }
        guard !found.isEmpty else { return "no audio files\(query.map { " matching \"\($0)\"" } ?? "") in ~/Music" }
        return found.map { u in
            let d = (try? Blocking.run { try await AVURLAsset(url: u).load(.duration).seconds }) ?? 0
            return "\(u.path) · \(t(d))"
        }.joined(separator: "\n")
    }

    // MARK: - Booth voice

    static func voice(_ p: Project, _ a: [String: Any]) throws -> String {
        var p = p
        switch a["action"] as? String ?? "" {
        case "presets":
            return Preset.all.map { "\($0.name): \($0.summary)" }.joined(separator: "\n")
        case "transcribe":
            try ProjectStore.transcribe(&p)
            try ensureReference(&p)
            return try checkFit(p, [:], header: "read pace \(p.measuredPace.map(f) ?? "?") syll/s")
        case "analyze":
            let url = (a["which"] as? String) == "processed" ? p.processedURL : p.compositeURL
            guard FileManager.default.fileExists(atPath: url.path) else { throw ProjectError.noComposite }
            let an = Analysis.of(try AudioIO.load(url))
            return compact(an.jsonObject) + "\n" + an.notes.joined(separator: "\n")
        case "process":
            guard p.hasComposite else { throw ProjectError.noComposite }
            let presetName = a["preset"] as? String ?? p.preset
            guard let preset = Preset.all.first(where: { $0.name.lowercased() == presetName.lowercased() }) else {
                throw ToolError(message: "No preset '\(presetName)' (voice action:presets)")
            }
            let overrides = a["settings"] as? [String: Any] ?? [:]
            if let tl = MCPArgs.num(overrides["targetLUFS"]) { p.outputLUFS = tl }
            let settings = try ChainSettings.merged(overrides, over: preset.settings.withOutput(lufs: p.outputLUFS))
            let out = try VoiceChainEffect(settings: settings).process(try AudioIO.load(p.compositeURL))
            try AudioIO.save(out, to: p.processedURL, format: .pcm24)
            // the same stamp the app writes, so it knows these takes are already processed with these settings
            let take = ((try? FileManager.default.attributesOfItem(atPath: p.compositeURL.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            try? ("\(preset.name)|\(take)|" + settings.signatureJSON).write(to: p.processedURL.appendingPathExtension("settings"), atomically: true, encoding: .utf8)
            p.preset = preset.name
            try ProjectStore.save(p)
            let an = Analysis.of(out)
            var result = "processed \(p.processedURL.path) · \(compact(an.jsonObject))"
            if a["export"] as? Bool ?? true {
                let dest = (a["output"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? ExportPaths.defaultURL(p)
                let proj = p
                try Blocking.run {
                    let vo = try VoiceOverCompositor.forProject(proj)
                    try await ExportService.export(proj, compositor: vo, audio: proj.processedURL,
                                                   preset: vo.passthroughVideo ? .passthrough : .h264, to: dest,
                                                   renderSize: vo.renderSize,
                                                   fps: StageProject.isStage(proj) ? StageProject.look(proj).fps : nil)
                }
                result += "\nvideo \(dest.path)"
            }
            return result
        default:
            throw ToolError(message: "action: transcribe, analyze, process, presets")
        }
    }

    static func scriptFile(_ a: [String: Any]) throws -> String {
        switch a["action"] as? String ?? "" {
        case "list":
            let dir = (a["dir"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? ProjectStore.scriptsDir
            let projects = Set(ProjectStore.list().map(\.id))
            let rows = ProjectStore.availableScripts(in: dir).map { u -> String in
                let id = u.deletingPathExtension().lastPathComponent
                return "\(id)\(projects.contains(id) ? " (project)" : "") · \(u.path)"
            }
            return rows.isEmpty ? "no .md scripts in \(dir.path)" : rows.joined(separator: "\n")
        case "save":
            var p = try ProjectStore.find(a["project"] as? String ?? "latest")
            guard let path = p.scriptPath else { throw ProjectError.noScript(p.id) }
            let edited = p.lines.filter { $0.text != $0.original }.map(\.n)
            try ProjectStore.commit(&p)
            return "saved \(path) · edited lines \(edited.map(String.init).joined(separator: ","))"
        case "export":
            var p = try ProjectStore.find(a["project"] as? String ?? "latest")
            guard let path = a["path"] as? String else { throw ToolError(message: "path is required") }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let format = LineImport.Format(rawValue: url.pathExtension.lowercased()) else {
                throw ToolError(message: "Use a .md, .srt, .vtt or .txt path")
            }
            if format == .md && p.scriptPath == nil {
                try ProjectStore.link(&p, script: url)
                return "written \(url.path) (linked)"
            }
            try LineImport.export(p, as: format, scriptDir: url.deletingLastPathComponent()).write(to: url, atomically: true, encoding: .utf8)
            return "written \(url.path)"
        default:
            throw ToolError(message: "action: save, export, list")
        }
    }

    // MARK: - The running app

    static func app(_ a: [String: Any]) throws -> String {
        let action = a["action"] as? String ?? "status"
        if action == "status", !ControlClient.isListening { return "Booth isn't running (any other action starts it)" }
        try ControlClient.ensureRunning()
        var req = a
        req["action"] = action
        let timeout = action == "record_stop" ? 90 : 30
        let r = try ControlClient.send(req, timeout: timeout)
        if let e = r["error"] as? String {
            var rest = r
            rest.removeValue(forKey: "error")
            throw ToolError(message: "\(e) · \(compact(rest))")
        }
        return compact(r)
    }

    // MARK: - Helpers kept from the first server

    /// Lines given over MCP; any without times are spread over the gaps the timed ones leave.
    static func explicitLines(_ given: [[String: Any]], duration: Double) throws -> [ScriptLine] {
        let texts = given.map { ($0["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        guard given.allSatisfy({ MCPArgs.num($0["start"]) != nil }) else {
            var lines = LineImport.spread(texts, duration: duration)
            for (i, g) in given.enumerated() {
                if let s = MCPArgs.num(g["start"]) { lines[i].start = s }
                if let f = MCPArgs.num(g["finish"]) { lines[i].finish = f }
                lines[i].onScreen = g["onScreen"] as? String ?? ""
            }
            return lines
        }
        return given.enumerated().map { i, g in
            let s = MCPArgs.num(g["start"])!
            let f = MCPArgs.num(g["finish"]) ?? (s + max(1.5, Fit.estimate(texts[i], pace: Fit.defaultPace) + 0.4))
            return ScriptLine(n: i + 1, start: s, finish: max(f, s + LineEdit.minWindow), onScreen: g["onScreen"] as? String ?? "",
                              text: texts[i], original: texts[i])
        }
    }

    /// The reference read is transcribed once per project; it's what "the reference takes 3.1 s" comes from.
    static func ensureReference(_ p: inout Project) throws {
        guard p.referenceWords == nil, p.referencePath != nil, Transcriber.modelURL != nil else { return }
        let copy = p
        p.referenceWords = try Blocking.run { try await ProjectStore.referenceWords(copy) }
        try ProjectStore.save(p)
    }

    // MARK: - Plumbing

    static func fail(_ id: Any?, _ code: Int, _ message: String, _ data: [String: Any]? = nil) {
        var error: [String: Any] = ["code": code, "message": message]
        error["data"] = data
        send(["jsonrpc": "2.0", "id": id!, "error": error])
    }

    static func send(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        FileHandle.standardOutput.write(d)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}

enum ExportPaths {
    static func defaultURL(_ p: Project) -> URL {
        let dir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("Booth", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(p.id)-vo.mp4")
    }
}
