import Foundation

/// Carries non-Sendable values into Blocking.run (the caller waits, so nothing is shared).
struct SendableBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

// The MCP `motion` tool: a project's motion document (.boothmotion, made in Board or attached). Reading and editing
// scene.json happens here (every ops call is one step for `undo`); anything that needs the HTML player (frames for
// `look`, renders, new projects) runs in a separate Booth process, because this server's main thread is busy
// reading stdin and WebKit needs it.
extension MCPServer {
    static let motionTool = tool("motion", """
        Board motion documents (.boothmotion). action outline (canvas, elements id/type/[x,y,w,h]/text/anims, beats, shots) | \
        detail{id} (one element's props, presets and keys; or a shot or beat) | ops{ops:[…]} (one undo step for undo, all or nothing; \
        the open editor shows them live). Elements: add{element:{id,type,props,parent,layer:screen},after,enter:FadeIn,at} \
        set{id,props,name,parent,layer,at} move{id|ids,x,y|dx,dy,at} resize{id,w,h|by,keep_aspect,x,y,at} remove{id} \
        duplicate{id,new_id,dx,dy} group{ids,id,name} ungroup{id} z{id,to:front|back|forward|backward|n,above,below} \
        lock{id|ids,on} hide{id|ids,on}. at:t is auto-key (keyed props become keys at t once the element has keys at or before t). \
        Animation: animate{animation:{id,target,preset,start,duration,ease,params}} edit_anim{id,start,duration,ease,params} \
        unanimate{id} key{id,prop,t,value,ease} edit_key{id,prop,t,to,value,ease} unkey{id,prop,t} ease{ease,anim|shot|id+t+prop} \
        morph{id,to,start,duration}. Camera: shot{shot:{id,start,duration,move,ease,to:{cx,cy,zoom,roll,tiltX,tiltY}|frame:{ids,padding}}} \
        unshot{id}. beat{beat:{id,start,finish,line,vo}} unbeat{id} canvas|theme|meta{props}. Sprites: \
        sprite_from_drawing{drawing,id,x,y,w,h,layer,start} sprite_create{spec:{elements|nodes},title,id,x,y,w,start}. \
        Kits (shared looks and components, see action kits): use_kit{kit} insert{kit,component,at:[x,y],t,params,id,layer,parent,enter} \
        asset{id,asset}. \
        (types text shape path sprite group code{code,lang} math{tex} axes{w,h,xRange,yRange} graph{fn,parent:axes}; presets Write Create \
        FadeIn Transform{to} Indicate Circumscribe focus{lines} trace pop-in draw-on … see docs/MOTION.md; keyable x y rotation scale \
        scaleX scaleY rotateY opacity draw blur dotT) | refresh (re-export changed go-draw sprites) | render (picture, background) | \
        attach{bundle,picture?,beats_as_lines?} (keeps its video unless picture) | adopt{picture=true,beats_as_lines?} (render becomes the picture; beats become the lines) | kits (list kits and their components) | \
        save_component{kit,element,id,name,params:{name:text},animations=true,extends} (save a film's element into a kit) | open{bundle,title} | new{diagram|spec,lines,title} | redirect | diagrams. \
        Editor state (selection, playhead, camera view, auto-key, timeline zoom): app action board.
        """, ["action": S, "project": S, "ops": A, "id": S, "diagram": S, "spec": O, "lines": A, "title": S, "bundle": S, "kit": S, "element": S, "name": S, "params": O, "picture": B, "beats_as_lines": B, "animations": B, "extends": A], required: ["action"])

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
        case "detail":
            let p = try project()
            guard let id = a["id"] as? String else { throw ToolError(message: "detail needs id") }
            return .text(cap(try detailText(try MotionDocument.load(try bundle(p)), id)))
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
            let kit = try MotionKit.expand(plain, doc: &d)
            plain = kit.ops
            notes += kit.notes
            let log = try d.apply(plain)
            if MotionDocument.needsV2(plain), try d.upgradePlayer() { notes.append("player updated (features 2)") }
            try d.save()
            try EditHistory.record(before: before, p, scene: true)
            nudgeEditor(p)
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
            // the app renders it in its queue (started in the background if needed); progress shows in its toolbar
            try ControlClient.ensureRunning(wait: 30)
            let r = try ControlClient.send(["action": "render", "project": p.id])
            if let e = r["error"] as? String { throw ToolError(message: e) }
            return .text("rendering \(p.id) in Booth (job \(r["id"] as? String ?? "?"); app action jobs for progress; outline shows stale:false when done)")
        case "attach":
            guard let b = a["bundle"] as? String else { throw ToolError(message: "bundle path required") }
            let p = try ProjectStore.find(a["project"] as? String ?? "latest")
            let flags = (a["picture"] as? Bool == true ? ["--picture"] : []) + (a["beats_as_lines"] as? Bool == true ? ["--lines"] : [])
            return .text(try runBooth(["board", "attach", p.id, (b as NSString).expandingTildeInPath] + flags, timeout: 3600).trimmingCharacters(in: .whitespacesAndNewlines))
        case "adopt":
            let p = try project()
            let flags = (a["picture"] as? Bool ?? true ? ["--picture"] : []) + (a["beats_as_lines"] as? Bool == true ? ["--lines"] : [])
            return .text(try runBooth(["board", "adopt", p.id] + flags, timeout: 3600).trimmingCharacters(in: .whitespacesAndNewlines))
        case "kits":
            return .text(MotionKit.summary())
        case "save_component":
            // save an element of this film (and what's inside it) into a kit as a component
            let p = try project()
            guard let kid = a["kit"] as? String, let eid = a["element"] as? String else { throw ToolError(message: "save_component needs kit and element (and id, name, params?)") }
            var k = try MotionKit.create(kid, extends: a["extends"] as? [String] ?? [])
            let cid = a["id"] as? String ?? eid
            try k.saveComponent(cid, name: a["name"] as? String, from: try MotionDocument.load(try bundle(p)), element: eid,
                                params: a["params"] as? [String: String] ?? [:], animations: a["animations"] as? Bool ?? true,
                                description: a["description"] as? String)
            return .text("saved \(kid)/\(cid)")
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
            throw ToolError(message: "action: outline | detail | ops | refresh | render | attach | adopt | kits | save_component | open | new | redirect | diagrams")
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
            if r["locked"] as? Bool == true { s += " locked" }
            if r["hidden"] as? Bool == true { s += " hidden" }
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

    /// Tell an open Board editor the scene changed (it also notices within a second on its own).
    static func nudgeEditor(_ p: Project) {
        guard ControlClient.isListening else { return }
        _ = try? ControlClient.send(["action": "board_reload", "project": p.id], timeout: 3)
    }

    /// One element (props, presets, keys), shot or beat, compactly.
    static func detailText(_ d: MotionDocument, _ id: String) throws -> String {
        if let s = d.shots.first(where: { $0["id"] as? String == id }) { return "shot " + compactJSON(tidy(s)) }
        if let b = d.beats.first(where: { $0["id"] as? String == id }) { return "beat " + compactJSON(tidy(b)) }
        guard let e = d.element(id) else { throw ToolError(message: "no element, shot or beat '\(id)'") }
        var head = "\(id) \(e["type"] ?? "")"
        if let n = e["name"] as? String { head += " \"\(n)\"" }
        if let par = e["parent"] as? String { head += " in \(par)" }
        if let l = e["layer"] as? String { head += " layer \(l)" }
        if d.isLocked(id) { head += " locked" }
        if d.isHidden(id) { head += " hidden" }
        let kids = d.elements.filter { $0["parent"] as? String == id }.compactMap { $0["id"] as? String }
        var out = [head, "props " + compactJSON(tidy(e["props"] ?? [String: Any]()))]
        if !kids.isEmpty { out.append("children " + kids.prefix(30).joined(separator: ",") + (kids.count > 30 ? " … \(kids.count - 30) more" : "")) }
        for a in d.animations where a["target"] as? String == id {
            let aid = a["id"] as? String ?? ""
            if let pr = a["preset"] as? String {
                var s = "\(aid) \(pr) @\(f(num(a["start"]) ?? 0))+\(f(num(a["duration"]) ?? 0.6))"
                if let e = a["ease"] as? String { s += " \(e)" }
                if let q = a["params"] { s += " " + compactJSON(tidy(q)) }
                out.append(s)
            }
            if let tracks = a["tracks"] as? [String: Any] {
                let parts = tracks.keys.sorted().map { k in
                    k + ": " + (tracks[k] as? [[Any]] ?? []).map { key in
                        "\(f(num(key.first) ?? 0))=\(key.count > 1 ? (num(key[1]).map(f) ?? "\(key[1])") : "?")" + (key.count > 2 ? " \(key[2])" : "")
                    }.joined(separator: " | ")
                }
                out.append("\(aid) keys " + parts.joined(separator: "; "))
            }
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
