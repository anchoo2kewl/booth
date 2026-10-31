import Foundation

/// Carries non-Sendable values into Blocking.run (the caller waits, so nothing is shared).
struct SendableBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

// The MCP `motion` tool: a project's motion document (.boothmotion, made in Board or attached). Reading and editing
// scene.json happens here (every ops call is one step for `undo`); anything that needs the HTML player (frames for
// `look`, renders, new projects) runs in a separate Booth process, because this server's main thread is busy
// reading stdin and WebKit needs it.
extension MCPServer {
    static let motionTool = tool("motion", """
        Board motion documents (.boothmotion). action outline (canvas, elements id/type/text/box/anims, beats, shots) | \
        ops{ops:[set{id,props} add{element,after} remove{id} animate{animation:{target,preset,start,duration,params}} \
        key{id,prop,t,value,ease} unanimate{id} morph{id,to,start,duration} shot{shot:{id,start,duration,move,ease,to|frame}} unshot{id} \
        beat{beat} canvas{props} sprite_from_drawing{drawing,id,x,y,w,h,layer,start} sprite_create{spec:{elements|nodes},title,id,x,y,w,start}]} \
        (types text shape path sprite group code{code,lang} math{tex} axes{w,h,xRange,yRange} graph{fn,parent:axes}; presets Write Create \
        FadeIn Transform{to} Indicate Circumscribe focus{lines} trace pop-in draw-on … see docs/MOTION.md) \
        one undo step (undo), all or nothing; see it with look | refresh (re-export changed go-draw sprites) | render (picture, \
        background) | attach{bundle} (to this project; keeps its video) | open{bundle,title} | new{diagram|spec,lines,title} | \
        redirect | diagrams.
        """, ["action": S, "project": S, "ops": A, "diagram": S, "spec": O, "lines": A, "title": S, "bundle": S], required: ["action"])

    static func motion(_ a: [String: Any]) throws -> Reply {
        let action = a["action"] as? String ?? ""
        func project() throws -> Project {
            let p = try ProjectStore.find(a["project"] as? String ?? "latest")
            guard BoardProject.isBoard(p) else { throw ToolError(message: "\(p.id) has no motion document (motion action:attach|open|new)") }
            return p
        }
        func bundle(_ p: Project) throws -> URL {
            guard let b = BoardProject.bundleURL(p) else { throw ToolError(message: "no motion document") }
            return b
        }
        switch action {
        case "outline":
            let p = try project()
            let d = try MotionDocument.load(try bundle(p))
            return .text(cap(outlineText(d, project: p)))
        case "ops":
            let p = try project()
            guard let ops = a["ops"] as? [[String: Any]], !ops.isEmpty else { throw ToolError(message: "ops: [{op, …}] required") }
            let b = try bundle(p)
            let before = try Data(contentsOf: b.appendingPathComponent("scene.json"))
            var d = try MotionDocument.load(b)
            let sendable = SendableBox((ops, d))
            var (plain, notes, expanded) = try Blocking.run { () async throws -> ([[String: Any]], [String], MotionDocument) in
                var doc = sendable.value.1
                let r = try await MotionSprites.expand(sendable.value.0, doc: &doc)
                return (r.ops, r.notes, doc)
            }
            d = expanded
            let log = try d.apply(plain)
            if MotionDocument.needsV2(plain), try d.upgradePlayer() { notes.append("player updated (features 2)") }
            try d.save()
            try EditHistory.record(before: before, p, scene: true)
            return .text((notes + log).joined(separator: " · ") + " · \(d.elements.count) elements · picture stale (render when done)")
        case "refresh":
            let p = try project()
            let b = try bundle(p)
            let before = try Data(contentsOf: b.appendingPathComponent("scene.json"))
            let doc = SendableBox(try MotionDocument.load(b))
            let (d, r) = try Blocking.run { () async -> (MotionDocument, (refreshed: [String], failed: [String])) in
                var m = doc.value
                let r = await MotionSprites.refresh(&m)
                return (m, r)
            }
            guard !r.refreshed.isEmpty else { return .text("sprites up to date" + (r.failed.isEmpty ? "" : " · failed: " + r.failed.joined(separator: "; "))) }
            try d.save()
            try EditHistory.record(before: before, p, scene: true)
            return .text("refreshed \(r.refreshed.joined(separator: ", "))" + (r.failed.isEmpty ? "" : " · failed: " + r.failed.joined(separator: "; ")))
        case "render":
            let p = try project()
            guard BoardProject.isStale(p) else { return .text("picture up to date") }
            try launchBooth(["board", "render", p.id])
            return .text("rendering \(p.id) in the background (outline shows stale:false when done)")
        case "attach":
            guard let b = a["bundle"] as? String else { throw ToolError(message: "bundle path required") }
            let p = try ProjectStore.find(a["project"] as? String ?? "latest")
            return .text(try runBooth(["board", "attach", p.id, (b as NSString).expandingTildeInPath], timeout: 3600).trimmingCharacters(in: .whitespacesAndNewlines))
        case "redirect":
            let p = try project()
            try BoardProject.redirect(p)
            return .text("re-directed \(p.id) for \(p.lines.count) lines · picture stale (render when done)")
        case "diagrams":
            return .text(cap(try runBooth(["board", "list"], timeout: 30)))
        case "new":
            var ref = a["diagram"] as? String
            if let spec = a["spec"] as? [String: Any] {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("booth-spec-\(UUID().uuidString).json")
                try JSONSerialization.data(withJSONObject: spec).write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                let out = try runBooth(["board", "create", url.path] + ((a["title"] as? String).map { [$0] } ?? []), timeout: 60)
                ref = out.split(separator: " ").first.map(String.init)
            }
            guard let ref, !ref.isEmpty else { throw ToolError(message: "diagram (go-draw id/url/file) or spec required") }
            var args = ["board", "new", ref]
            if let lines = a["lines"] as? [String], !lines.isEmpty {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("booth-lines-\(UUID().uuidString).txt")
                try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
                args.append(url.path)
            }
            if let t = a["title"] as? String { if args.count == 3 { args.append("/dev/null") }; args.append(t) }
            return .text("diagram \(ref) → " + (try runBooth(args, timeout: 1800)).trimmingCharacters(in: .whitespacesAndNewlines))
        case "open":
            guard let b = a["bundle"] as? String else { throw ToolError(message: "bundle path required") }
            var args = ["board", "open", (b as NSString).expandingTildeInPath]
            if let t = a["title"] as? String { args.append(t) }
            return .text(try runBooth(args, timeout: 1800).trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            throw ToolError(message: "action: outline | ops | refresh | render | attach | open | new | redirect | diagrams")
        }
    }

    /// The outline as short lines: one per element (children indented under their parent), then beats and shots.
    static func outlineText(_ d: MotionDocument, project p: Project) -> String {
        let o = d.outline(elementsLimit: 400)
        let rows = o["elements"] as? [[String: Any]] ?? []
        func n(_ v: Any?) -> String { f((v as? NSNumber)?.doubleValue ?? 0) }
        var out = ["\(p.id) · \(Int(d.width))×\(Int(d.height)) \(Int(d.fps)) fps \(f(d.duration)) s · \(rows.count) elements · \(d.animations.count) animations" +
                   (BoardProject.isStale(p) ? " · picture stale" : "") + (BoardProject.document(p)?.keepVideo == true ? " · project keeps its video" : "")]
        let ids = Set(rows.compactMap { $0["id"] as? String })
        let kids = Dictionary(grouping: rows.filter { ($0["parent"] as? String).map(ids.contains) ?? false }, by: { $0["parent"] as! String })
        func line(_ r: [String: Any], _ depth: Int) {
            var s = String(repeating: "  ", count: depth) + "\(r["id"] ?? "") \(r["type"] ?? "")"
            if let b = r["box"] as? [Int] { s += " [\(b.map(String.init).joined(separator: ","))]" }
            if r["screen"] as? Bool == true { s += " screen" }
            if let t = r["text"] as? String { s += " \"\(t)\"" } else if let a = r["asset"] as? String { s += " ←\(a)" }
            if let a = r["anim"] as? [String], !a.isEmpty { s += " · " + (NSOrderedSet(array: a).array as? [String] ?? a).joined(separator: ",") }
            out.append(s)
            for k in kids[r["id"] as? String ?? ""] ?? [] { line(k, depth + 1) }
        }
        for r in rows where !((r["parent"] as? String).map(ids.contains) ?? false) { line(r, 0) }
        if let more = o["more"] as? Int, more > 0 { out.append("… \(more) more") }
        let beats = d.beats
        if !beats.isEmpty {
            out.append("beats: " + beats.map { b in
                let v = ((b["vo"] ?? b["label"]) as? String).map { " \"\($0.count > 48 ? String($0.prefix(45)) + "…" : $0)\"" } ?? ""
                return "\(b["id"] ?? "") \(n(b["start"]))–\(n(b["finish"]))\(v)"
            }.joined(separator: " | "))
        }
        if !d.shots.isEmpty {
            out.append("shots: " + d.shots.map { "\($0["id"] ?? "") \($0["move"] ?? "") @\(n($0["start"]))+\(n($0["duration"]))" }.joined(separator: ", "))
        }
        return out.joined(separator: "\n")
    }

    /// `look` on a Board project: frames of the motion scene as it is now (rendered by a helper process).
    static func motionLook(_ p: Project, times: [Double], width: Int) throws -> Data {
        guard let b = BoardProject.bundleURL(p) else { throw ToolError(message: "no motion document") }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("booth-motion-look-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: out) }
        _ = try runBooth(["motion-sheet", b.path, out.path, "\(width)", times.map { String(format: "%.3f", $0) }.joined(separator: ",")], timeout: 180)
        return try Data(contentsOf: out)
    }

    private static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }

    private static func compactJSON(_ o: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func cap(_ s: String) -> String { s.count <= budget ? s : String(s.prefix(budget - 40)) + "… (truncated; ask for less)" }

    private static var boothExecutable: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }

    /// Run another Booth process (one with a run loop, for WebKit) and return its output.
    @discardableResult
    static func runBooth(_ args: [String], timeout: Double) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: boothExecutable)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); throw ToolError(message: "booth \(args.first ?? "") timed out") }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if p.terminationStatus != 0 { throw ToolError(message: out.split(separator: "\n").last.map(String.init) ?? "failed") }
        return out
    }

    static func launchBooth(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: boothExecutable)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
}
