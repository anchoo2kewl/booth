import Foundation

// The MCP `motion` tool: Board projects (videos made inside Booth as .boothmotion documents). Reading and editing
// scene.json happens here; anything that needs the HTML player (frames, renders, new projects) runs in a separate
// Booth process, because this server's main thread is busy reading stdin and WebKit needs it.
extension MCPServer {
    static let motionTool = tool("motion", """
        Board videos (.boothmotion: elements, presets, camera, beats). action outline (ids, types, text, boxes, anims, beats, shots) \
        | ops{ops:[{op:set,id,props}|{op:add,element}|{op:remove,id}|{op:animate,animation:{target,preset,start,duration,params}}\
        |{op:key,id,prop,t,value,ease}|{op:unanimate,id}|{op:shot,shot:{id,start,duration,move,ease,to|frame}}|{op:unshot,id}\
        |{op:beat,beat}|{op:canvas,props}]} all-or-nothing | look{at | times | from,to,count; width} one JPEG | render (picture \
        for Booth/export, background) | redirect (diagram scenes: re-plan camera for current lines) | new{diagram: go-draw id/url/file \
        | spec:{nodes,links,groups,frames}; lines:[text]; title} | open{bundle; title} | diagrams (go-draw list).
        """, ["action": S, "project": S, "ops": A, "at": N, "times": A, "from": N, "to": N, "count": I, "width": I,
              "diagram": S, "spec": O, "lines": A, "title": S, "bundle": S], required: ["action"])

    static func motion(_ a: [String: Any]) throws -> Reply {
        let action = a["action"] as? String ?? ""
        func project() throws -> Project {
            let p = try ProjectStore.find(a["project"] as? String ?? "latest")
            guard BoardProject.isBoard(p) else { throw ToolError(message: "\(p.id) isn't a Board project (motion action:new or open)") }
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
            var o = d.outline()
            o["project"] = p.id
            o["stale"] = BoardProject.isStale(p)
            return .text(cap(compactJSON(o)))
        case "ops":
            let p = try project()
            guard let ops = a["ops"] as? [[String: Any]], !ops.isEmpty else { throw ToolError(message: "ops: [{op, …}] required") }
            var d = try MotionDocument.load(try bundle(p))
            let log = try d.apply(ops)
            try d.save()
            return .text("\(log.joined(separator: " · ")) · \(d.elements.count) elements · picture stale (render when done)")
        case "look":
            let p = try project()
            let b = try bundle(p)
            let d = try MotionDocument.load(b)
            let times: [Double]
            if let at = num(a["at"]) { times = [at] }
            else if let ts = (a["times"] as? [Any])?.compactMap(num), !ts.isEmpty { times = Array(ts.prefix(16)) }
            else {
                let from = num(a["from"]) ?? 0, to = min(num(a["to"]) ?? d.duration, d.duration)
                times = LookSheet.spread(from: from, to: to, count: min(16, max(1, a["count"] as? Int ?? 6)))
            }
            let width = times.count == 1 ? min(1920, max(160, a["width"] as? Int ?? 960)) : min(640, max(120, a["width"] as? Int ?? 320))
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("booth-motion-look-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: out) }
            _ = try runBooth(["motion-sheet", b.path, out.path, "\(width)", times.map { String(format: "%.3f", $0) }.joined(separator: ",")], timeout: 120)
            let jpg = try Data(contentsOf: out)
            return .image(jpg, "\(times.count == 1 ? "frame \(f(times[0])) s" : "\(times.count) frames \(f(times.first!))–\(f(times.last!)) s") · \(jpg.count / 1024) KB")
        case "render":
            let p = try project()
            guard BoardProject.isStale(p) else { return .text("picture up to date") }
            try launchBooth(["board", "render", p.id])
            return .text("rendering \(p.id) in the background (motion action:outline shows stale:false when done)")
        case "redirect":
            let p = try project()
            try BoardProject.redirect(p)
            return .text("re-directed \(p.id) for \(p.lines.count) lines · picture stale (render when done)")
        case "diagrams":
            return .text(try runBooth(["board", "list"], timeout: 30))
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
            throw ToolError(message: "action: outline | ops | look | render | redirect | new | open | diagrams")
        }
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
