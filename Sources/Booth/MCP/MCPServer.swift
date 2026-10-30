import AVFoundation
import Foundation

/// `Booth mcp`: a stdio JSON-RPC (MCP) server over the same projects the app shows.
/// The app watches project.json, so line edits made here appear in the teleprompter within a second.
enum MCPServer {
    struct ToolError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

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
            switch method {
            case "initialize":
                let version = params["protocolVersion"] as? String ?? "2025-06-18"
                reply(id, ["protocolVersion": version,
                           "capabilities": ["tools": [:]],
                           "serverInfo": ["name": "booth", "version": "0.2.0"],
                           "instructions": instructions])
            case "ping":
                reply(id, [:])
            case "tools/list":
                reply(id, ["tools": tools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                do {
                    let result = try call(name, args)
                    reply(id, ["content": [["type": "text", "text": json(result)]]])
                } catch {
                    reply(id, ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
                }
            default:
                send(["jsonrpc": "2.0", "id": id!, "error": ["code": -32601, "message": "Unknown method \(method)"]])
            }
        }
    }

    static let instructions = """
    Booth records voice-overs onto videos from timed lines. A project is any video plus lines (text with a start \
    and finish in seconds). Make one with create_project (from a video, optionally with text, lines, an .srt/.vtt/.txt/.md \
    file, or a draft from the video's speech), or from a Booth .md script with open_script. list_projects lists them. \
    Edit lines with edit_line (text), add_line, delete_line, split_line, merge_line and set_line_times. Workflow: \
    check_fit (does each line fit its Start–Finish window at the reader's pace?) → edit_line to tighten lines \
    that run over (keep the meaning; the scripts' claims are checked, so don't add absolutes) → the person reads \
    in the app → transcribe to measure the real read → check_fit again → process_and_export. \
    save_script writes edits back to the .md only when asked.
    """

    // MARK: - Tools

    static let tools: [[String: Any]] = [
        tool("list_projects", "List Booth projects: id, title, video, duration, line count, whether recorded, linked .md.", [:]),
        tool("create_project", """
             Create a project from any video. Lines come from (in order of precedence): `lines` (explicit), `import` (a .md, .srt, \
             .vtt or .txt file), `text` (paragraphs, or sentences with split=sentences, spread over the video by length), \
             or `draft_from_audio` (transcribe the video's own speech into lines). With none, the project starts empty.
             """,
             ["video": str("Path to the video file"), "title": str("Project title (default: from the file name)"),
              "lines": ["type": "array", "description": "Lines: [{text, start?, finish?, onScreen?}] (seconds). Missing times are spread over the video.",
                        "items": ["type": "object"]],
              "import": str("Path to a .md, .srt, .vtt or .txt file to take lines from"),
              "text": str("Plain text: one line per paragraph (or sentence)"),
              "split": str("paragraphs (default) or sentences, for text and .txt"),
              "draft_from_audio": bool("Transcribe the video's speech into lines")], required: ["video"]),
        tool("add_line", "Add a line. With start (and finish) it goes there, clamped to the free gap; else at `at` seconds (default: end of the last line).",
             ["project": str("Project id or 'latest'"), "text": str("Text to read"), "start": num("Start, seconds"),
              "finish": num("Finish, seconds"), "at": num("Place it in the gap at this time"), "onScreen": str("What's on screen (note)")],
             required: ["text"]),
        tool("delete_line", "Delete a line; the rest are renumbered in time order.",
             ["project": str("Project id or 'latest'"), "line": int("Line number")], required: ["line"]),
        tool("set_line_times", "Set a line's start and/or finish (seconds), clamped between its neighbours and the video.",
             ["project": str("Project id or 'latest'"), "line": int("Line number"), "start": num("New start"), "finish": num("New finish")],
             required: ["line"]),
        tool("split_line", "Split a line in two before a word (0-based index), else at the sentence break nearest the middle.",
             ["project": str("Project id or 'latest'"), "line": int("Line number"), "word": int("Split before this word index")],
             required: ["line"]),
        tool("merge_line", "Merge a line with the one after it.",
             ["project": str("Project id or 'latest'"), "line": int("Line number")], required: ["line"]),
        tool("export_script", "Write the lines to a file: .md (Booth script; links it to the project if it has none), .srt, .vtt or .txt.",
             ["project": str("Project id or 'latest'"), "path": str("Output path; the extension picks the format")], required: ["path"]),
        tool("list_scripts", "List Booth .md scripts in a folder (default: the scripts folder), and which already have projects.",
             ["dir": str("Folder to list (default: the configured scripts folder)")]),
        tool("open_script", "Open a script as a project (reuses the existing project, keeping edits and recordings). Returns lines and fit.",
             ["path": str("Path to the .md script, or its name, e.g. ciso-ep1")], required: ["path"]),
        tool("get_project", "Lines (current and original text), passes recorded, and status of a project.",
             ["project": str("Project id (script name) or 'latest'")]),
        tool("check_fit", """
             Check whether each line fits its window. Estimates read time from the reference read's timing for that line \
             (scaled by edited syllables and by the reader's measured pace), else from syllables at 4.0 syll/s; \
             once transcribed, also compares with the actual recorded read.
             """,
             ["project": str("Project id or 'latest'"), "line": int("Only this line number"),
              "pace": num("Override syllables per second for the estimate")]),
        tool("edit_line", "Replace a line's text. The app's teleprompter updates live. Returns the new fit for that line.",
             ["project": str("Project id or 'latest'"), "line": int("Line number (#)"), "text": str("New text to read"),
              "revert": bool("Restore the original text instead")], required: ["line"]),
        tool("transcribe", "Transcribe the current recording (whisper, word timings) and report how long each line actually took.",
             ["project": str("Project id or 'latest'")]),
        tool("save_script", "Write the edited lines back into the .md script (table Read column and 'Lines only' list).",
             ["project": str("Project id or 'latest'")]),
        tool("analyze", "Loudness, peak, noise floor, SNR and tonal balance of the recording, with plain-language notes.",
             ["project": str("Project id or 'latest'"), "which": str("composite (raw edit, default) or processed")]),
        tool("presets", "List processing presets.", [:]),
        tool("process_and_export", "Run the cleanup chain on the recording and mux it onto the silent video.",
             ["project": str("Project id or 'latest'"), "preset": str("Preset name (default: the project's)"),
              "settings": ["type": "object", "description": "Partial ChainSettings overrides, e.g. {\"targetLUFS\": -12}. Without targetLUFS, the project's output loudness (the app's slider, default -14) applies; a targetLUFS given here becomes the project's."],
              "output": str("Output path (.mp4 or .mov). Default ~/Movies/Booth/<id>-vo.mp4"),
              "export": bool("Also export the video (default true)")]),
    ]

    static func tool(_ name: String, _ desc: String, _ props: [String: Any], required: [String] = []) -> [String: Any] {
        ["name": name, "description": desc,
         "inputSchema": ["type": "object", "properties": props, "required": required]]
    }
    static func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
    static func int(_ d: String) -> [String: Any] { ["type": "integer", "description": d] }
    static func num(_ d: String) -> [String: Any] { ["type": "number", "description": d] }
    static func bool(_ d: String) -> [String: Any] { ["type": "boolean", "description": d] }

    static func call(_ name: String, _ a: [String: Any]) throws -> Any {
        func project() throws -> Project { try ProjectStore.find(a["project"] as? String ?? "latest") }
        switch name {
        case "list_scripts":
            let dir = (a["dir"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? ProjectStore.scriptsDir
            let projects = Set(ProjectStore.list().map(\.id))
            return ["dir": dir.path,
                    "scripts": ProjectStore.availableScripts(in: dir).map { u -> [String: Any] in
                        let id = u.deletingPathExtension().lastPathComponent
                        return ["name": id, "path": u.path, "hasProject": projects.contains(id)]
                    }]

        case "open_script":
            guard let path = a["path"] as? String else { throw ToolError(message: "path is required") }
            var url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            if !FileManager.default.fileExists(atPath: url.path) {
                url = ProjectStore.scriptsDir.appendingPathComponent(path.hasSuffix(".md") ? path : path + ".md")
            }
            var p = try blocking { try await ProjectStore.open(script: url) }
            try ensureReference(&p)
            return summary(p, fit: true)

        case "get_project":
            return summary(try project(), fit: false)

        case "check_fit":
            var p = try project()
            try ensureReference(&p)
            if let pace = a["pace"] as? Double { p.measuredPace = pace }
            var fits = ProjectStore.fit(p)
            if let n = a["line"] as? Int { fits = fits.filter { $0.n == n } }
            let over = fits.filter { $0.status == "over" }.map(\.n)
            return ["project": p.id, "pace": ProjectStore.r2(p.pace),
                    "paceSource": a["pace"] != nil ? "override" : p.paceSource,
                    "recorded": p.words != nil, "linesOver": over,
                    "lines": fits.map(encode)]

        case "edit_line":
            var p = try project()
            guard let n = a["line"] as? Int, let i = p.lines.firstIndex(where: { $0.n == n }) else {
                throw ProjectError.noLine(a["line"] as? Int ?? -1)
            }
            if a["revert"] as? Bool == true {
                p.lines[i].text = p.lines[i].original
            } else {
                guard let text = (a["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    throw ToolError(message: "text is required")
                }
                p.lines[i].text = text
            }
            try ProjectStore.save(p)
            return encode(ProjectStore.fit(p).first { $0.n == n }!)

        case "transcribe":
            var p = try project()
            try ProjectStore.transcribe(&p)
            try ensureReference(&p)
            return ["project": p.id, "pace": p.measuredPace.map(ProjectStore.r2) as Any,
                    "lines": ProjectStore.fit(p).map(encode)]

        case "save_script":
            var p = try project()
            guard let path = p.scriptPath else { throw ProjectError.noScript(p.id) }
            let edited = p.lines.filter { $0.text != $0.original }.map(\.n)
            try ProjectStore.commit(&p)
            return ["saved": path, "edited": edited]

        case "list_projects":
            return ProjectStore.list().map { p -> [String: Any] in
                var o: [String: Any] = ["id": p.id, "title": p.title, "video": p.videoPath, "duration": ProjectStore.r2(p.videoDuration),
                                        "lines": p.lines.count, "recorded": p.hasComposite]
                if let s = p.scriptPath { o["script"] = s }
                return o
            }

        case "create_project":
            guard let v = a["video"] as? String else { throw ToolError(message: "video is required") }
            let video = URL(fileURLWithPath: (v as NSString).expandingTildeInPath)
            let split = LineImport.Split(rawValue: a["split"] as? String ?? "paragraphs") ?? .paragraphs
            let title = a["title"] as? String
            let p = try blocking { () -> Project in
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
            return summary(p, fit: true)

        case "add_line":
            var p = try project()
            guard let text = a["text"] as? String else { throw ToolError(message: "text is required") }
            let at = num(a["at"]) ?? p.lines.last.map { $0.finish } ?? 0
            let n = try LineEdit.add(&p, text: text, at: at, start: num(a["start"]), finish: num(a["finish"]),
                                     onScreen: a["onScreen"] as? String ?? "")
            try ProjectStore.save(p)
            return ["added": n, "lines": lineList(p)]

        case "delete_line":
            var p = try project()
            guard let n = a["line"] as? Int else { throw ToolError(message: "line is required") }
            try LineEdit.delete(&p, line: n)
            try ProjectStore.save(p)
            return ["deleted": n, "lines": lineList(p)]

        case "set_line_times":
            var p = try project()
            guard let n = a["line"] as? Int else { throw ToolError(message: "line is required") }
            try LineEdit.setTimes(&p, line: n, start: num(a["start"]), finish: num(a["finish"]))
            try ProjectStore.save(p)
            return encode(ProjectStore.fit(p).first { $0.n == n }!)

        case "split_line":
            var p = try project()
            guard let n = a["line"] as? Int else { throw ToolError(message: "line is required") }
            try LineEdit.split(&p, line: n, beforeWord: a["word"] as? Int)
            try ProjectStore.save(p)
            return ["lines": lineList(p)]

        case "merge_line":
            var p = try project()
            guard let n = a["line"] as? Int else { throw ToolError(message: "line is required") }
            try LineEdit.merge(&p, line: n)
            try ProjectStore.save(p)
            return ["lines": lineList(p)]

        case "export_script":
            var p = try project()
            guard let path = a["path"] as? String else { throw ToolError(message: "path is required") }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let format = LineImport.Format(rawValue: url.pathExtension.lowercased()) else {
                throw ToolError(message: "Use a .md, .srt, .vtt or .txt path")
            }
            if format == .md && p.scriptPath == nil {
                try ProjectStore.link(&p, script: url)
                return ["written": url.path, "linked": true]
            }
            try LineImport.export(p, as: format, scriptDir: url.deletingLastPathComponent()).write(to: url, atomically: true, encoding: .utf8)
            return ["written": url.path]

        case "analyze":
            let p = try project()
            let url = (a["which"] as? String) == "processed" ? p.processedURL : p.compositeURL
            guard FileManager.default.fileExists(atPath: url.path) else { throw ProjectError.noComposite }
            let an = Analysis.of(try AudioIO.load(url))
            var o = an.jsonObject
            o["notes"] = an.notes
            o["file"] = url.path
            return o

        case "presets":
            return Preset.all.map { ["name": $0.name, "summary": $0.summary, "settings": $0.settings.jsonObject] }

        case "process_and_export":
            var p = try project()
            guard p.hasComposite else { throw ProjectError.noComposite }
            let presetName = a["preset"] as? String ?? p.preset
            guard let preset = Preset.all.first(where: { $0.name.lowercased() == presetName.lowercased() }) else {
                throw ToolError(message: "No preset '\(presetName)'. Use presets to list them.")
            }
            // The project's output loudness (the app's slider) applies unless the call sets its own.
            let overrides = a["settings"] as? [String: Any] ?? [:]
            if let t = overrides["targetLUFS"] as? Double { p.outputLUFS = t }
            let settings = try ChainSettings.merged(overrides, over: preset.settings.withOutput(lufs: p.outputLUFS))
            let out = try VoiceChainEffect(settings: settings).process(try AudioIO.load(p.compositeURL))
            try AudioIO.save(out, to: p.processedURL, format: .pcm24)
            p.preset = preset.name
            try ProjectStore.save(p)
            var result: [String: Any] = ["processed": p.processedURL.path, "analysis": Analysis.of(out).jsonObject]
            if a["export"] as? Bool ?? true {
                let dest = (a["output"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                    ?? ExportPaths.defaultURL(p)
                let proj = p
                try blocking {
                    // Passthrough when the picture can be copied; a rendered picture (Stage look, edits) is encoded.
                    let vo = try VoiceOverCompositor.forProject(proj)
                    try await ExportService.export(proj, compositor: vo, audio: proj.processedURL,
                                                   preset: vo.passthroughVideo ? .passthrough : .h264, to: dest,
                                                   renderSize: vo.renderSize,
                                                   fps: StageProject.isStage(proj) ? StageProject.look(proj).fps : nil)
                }
                result["video"] = dest.path
            }
            return result

        default:
            throw ToolError(message: "Unknown tool \(name)")
        }
    }

    static func num(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) }

    static func lineList(_ p: Project) -> [[String: Any]] {
        p.lines.map { ["n": $0.n, "start": $0.start, "finish": $0.finish, "text": $0.text] }
    }

    /// Lines given over MCP; any without times are spread over the gaps the timed ones leave.
    static func explicitLines(_ given: [[String: Any]], duration: Double) throws -> [ScriptLine] {
        let texts = given.map { ($0["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        guard given.allSatisfy({ num($0["start"]) != nil }) else {
            // Untimed (or partly timed): spread all of them, then apply the times that were given.
            var lines = LineImport.spread(texts, duration: duration)
            for (i, g) in given.enumerated() {
                if let s = num(g["start"]) { lines[i].start = s }
                if let f = num(g["finish"]) { lines[i].finish = f }
                lines[i].onScreen = g["onScreen"] as? String ?? ""
            }
            return lines
        }
        return given.enumerated().map { i, g in
            let s = num(g["start"])!
            let f = num(g["finish"]) ?? (s + max(1.5, Fit.estimate(texts[i], pace: Fit.defaultPace) + 0.4))
            return ScriptLine(n: i + 1, start: s, finish: max(f, s + LineEdit.minWindow), onScreen: g["onScreen"] as? String ?? "",
                              text: texts[i], original: texts[i])
        }
    }

    /// The reference read is transcribed once per project; it's what "the reference takes 3.1 s" comes from.
    static func ensureReference(_ p: inout Project) throws {
        guard p.referenceWords == nil, p.referencePath != nil, Transcriber.modelURL != nil else { return }
        let copy = p
        p.referenceWords = try blocking { try await ProjectStore.referenceWords(copy) }
        try ProjectStore.save(p)
    }

    static func summary(_ p: Project, fit: Bool) -> [String: Any] {
        var o: [String: Any] = [
            "id": p.id, "title": p.title, "script": p.scriptPath.map { $0 as Any } ?? NSNull(), "video": p.videoPath,
            "duration": ProjectStore.r2(p.videoDuration), "pace": ProjectStore.r2(p.pace), "paceSource": p.paceSource,
            "recorded": p.hasComposite, "transcribed": p.words != nil, "preset": p.preset,
            "passes": p.passes.map { ["id": $0.id, "kind": $0.kind.rawValue, "label": $0.label, "enabled": $0.enabled,
                                      "from": ProjectStore.r2($0.from), "to": ProjectStore.r2($0.to)] },
        ]
        if fit {
            o["lines"] = ProjectStore.fit(p).map(encode)
        } else {
            o["lines"] = p.lines.map { l -> [String: Any] in
                var d: [String: Any] = ["n": l.n, "start": l.start, "finish": l.finish, "text": l.text, "onScreen": l.onScreen]
                if l.text != l.original { d["original"] = l.original }
                return d
            }
        }
        return o
    }

    static func encode<T: Encodable>(_ v: T) -> Any {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(v))) ?? [:]
    }

    // MARK: - Plumbing

    /// MCP calls are synchronous; bridge the async export/decode APIs.
    static func blocking<T>(_ f: @escaping () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<T, Error>?
        Task.detached {
            do { result = .success(try await f()) } catch { result = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return try result!.get()
    }

    static func json(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(v) || v is [Any],
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys]) else { return "\(v)" }
        return String(decoding: d, as: UTF8.self)
    }

    static func reply(_ id: Any?, _ result: Any) {
        send(["jsonrpc": "2.0", "id": id!, "result": result])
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
