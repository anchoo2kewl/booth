import Foundation

// Kits from the command line (see MotionKit and docs/KITS.md).
//   Booth kit list                                              kits and their components
//   Booth kit new <kit> [name] [--extends a,b]                  an empty kit
//   Booth kit save <bundle> <element> <kit> <component> [--name N] [--param name=text …] [--no-anims] [--desc D]
//   Booth kit use <bundle> <kit>                                give a film the kit's look
//   Booth kit insert <bundle> <kit> <component> <x> <y> [t] [--param name=text …] [--id ID] [--screen] [--enter preset]
enum KitCLI {
    static func run(_ cmd: String, _ a: [String]) -> Bool {
        guard cmd == "kit" else { return false }
        do { try kit(a) } catch {
            print("error: \(error.localizedDescription)")
            exit(1)
        }
        return true
    }

    private static func usage() -> Never {
        print("usage: Booth kit list | new <kit> [name] [--extends a,b] | save <bundle> <element> <kit> <component> [--name N] [--param k=v] [--no-anims] [--desc D] | use <bundle> <kit> | insert <bundle> <kit> <component> <x> <y> [t] [--param k=v] [--id ID] [--screen] [--enter preset]")
        exit(2)
    }

    /// Positional arguments and --flags (repeatable --param k=v).
    private static func parse(_ a: [String]) -> (pos: [String], flags: [String: String], params: [String: String]) {
        var pos: [String] = [], flags: [String: String] = [:], params: [String: String] = [:]
        var i = 0
        while i < a.count {
            let x = a[i]
            if x.hasPrefix("--") {
                let k = String(x.dropFirst(2))
                if ["no-anims", "screen"].contains(k) { flags[k] = "1" } else if i + 1 < a.count {
                    if k == "param", let eq = a[i + 1].firstIndex(of: "=") { params[String(a[i + 1][..<eq])] = String(a[i + 1][a[i + 1].index(after: eq)...]) } else { flags[k] = a[i + 1] }
                    i += 1
                }
            } else { pos.append(x) }
            i += 1
        }
        return (pos, flags, params)
    }

    private static func bundle(_ path: String) throws -> MotionDocument { try MotionDocument.load(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)) }

    static func kit(_ args: [String]) throws {
        guard let sub = args.first else { usage() }
        let (r, flags, params) = parse(Array(args.dropFirst()))
        switch sub {
        case "list":
            print(MotionKit.summary())
        case "new":
            guard let id = r.first else { usage() }
            let k = try MotionKit.create(id, name: r.count > 1 ? r[1] : nil, extends: flags["extends"].map { $0.split(separator: ",").map(String.init) } ?? [])
            print("kit \(k.id) at \(k.url.path)")
        case "save":
            guard r.count >= 4 else { usage() }
            var k = try MotionKit.create(r[2])
            try k.saveComponent(r[3], name: flags["name"], from: try bundle(r[0]), element: r[1], params: params,
                                animations: flags["no-anims"] == nil, description: flags["desc"])
            print("saved \(r[2])/\(r[3])")
        case "use", "insert":
            guard r.count >= (sub == "use" ? 2 : 5) else { usage() }
            var d = try bundle(r[0])
            var op: [String: Any] = sub == "use" ? ["op": "use_kit", "kit": r[1]] : ["op": "insert", "kit": r[1], "component": r[2],
                                                                                      "at": [Double(r[3]) ?? 0, Double(r[4]) ?? 0], "t": Double(r.count > 5 ? r[5] : "0") ?? 0]
            if !params.isEmpty { op["params"] = params }
            if let id = flags["id"] { op["id"] = id }
            if flags["screen"] != nil { op["layer"] = "screen" }
            if let e = flags["enter"] { op["enter"] = e }
            let x = try MotionKit.expand([op], doc: &d)
            _ = try d.apply(x.ops)
            _ = try? d.upgradePlayer(to: MotionDocument.playerTemplate.map(MotionDocument.playerFeatures) ?? 2)
            try d.save()
            print(x.notes.joined(separator: " · ") + " · \(x.ops.count) ops")
        case "test":
            guard let dir = r.first else { usage() }
            try test(URL(fileURLWithPath: dir, isDirectory: true))
        default:
            usage()
        }
    }

    /// Headless check of kits: save from one film, insert into another, inheritance, params, files, use_kit.
    static func test(_ dir: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        let kits = dir.appendingPathComponent("kits"), src = dir.appendingPathComponent("src.boothmotion"), dst = dir.appendingPathComponent("dst.boothmotion")
        setenv("BOOTH_KITS_DIR", kits.path, 1)
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed += 1 } }
        // a source film with a sprite, a font and an animated group
        for b in [src, dst] { try fm.createDirectory(at: b.appendingPathComponent("assets"), withIntermediateDirectories: true) }
        try Data("<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'/>".utf8).write(to: src.appendingPathComponent("assets/dot.svg"))
        try Data("font".utf8).write(to: src.appendingPathComponent("assets/hand.woff2"))
        let srcScene: [String: Any] = ["format": "boothmotion", "version": 1, "canvas": ["width": 1920, "height": 1080, "fps": 60, "duration": 20],
            "theme": ["colors": ["chalk": "#eee", "ink": "#111"], "fonts": ["hand": ["family": "Hand", "src": "assets/hand.woff2"]], "background": ["color": "#000"]],
            "assets": ["dot": ["type": "svg", "src": "assets/dot.svg", "width": 10, "height": 10]],
            "elements": [["id": "note", "type": "group", "props": ["x": 500, "y": 300, "w": 200, "h": 100]],
                         ["id": "note-art", "type": "sprite", "parent": "note", "props": ["x": 0, "y": 0, "w": 200, "h": 100, "asset": "dot"]],
                         ["id": "note-text", "type": "text", "parent": "note", "props": ["x": 10, "y": 10, "text": "a README", "font": "hand", "color": "chalk"]]],
            "animations": [["id": "x1", "target": "note", "preset": "pop-in", "start": 5, "duration": 0.5],
                           ["id": "x2", "target": "note-text", "tracks": ["opacity": [[5.2, 0], [5.6, 1]]]]],
            "camera": ["shots": [[String: Any]]()]]
        var dstScene = srcScene
        dstScene["theme"] = ["colors": ["ink": "#222"], "fonts": [String: Any](), "background": ["color": "#fff"]]
        dstScene["assets"] = [String: Any](); dstScene["elements"] = [[String: Any]](); dstScene["animations"] = [[String: Any]]()
        try JSONSerialization.data(withJSONObject: srcScene).write(to: src.appendingPathComponent("scene.json"))
        try JSONSerialization.data(withJSONObject: dstScene).write(to: dst.appendingPathComponent("scene.json"))

        var base = try MotionKit.create("base", name: "Base")
        base.json["theme"] = ["colors": ["accent": "#0f0"], "background": ["grain": 0.05]]
        base.json["camera"] = ["effects": [["type": "handheld", "start": 0, "whole": true, "amp": 4]]]
        try base.save()
        var series = try MotionKit.create("series", name: "Series", extends: ["base"])
        try series.saveComponent("note", name: "Note", from: try MotionDocument.load(src), element: "note", params: ["text": "a README"])
        series = try MotionKit.load("series")
        let c = series.components.first { $0["id"] as? String == "note" } ?? [:]
        let els = c["elements"] as? [[String: Any]] ?? []
        check(els.map { $0["id"] as? String ?? "" } == ["root", "art", "text"], "saved with local ids root/art/text")
        check((els[0]["props"] as? [String: Any])?["x"] as? Int == 0, "saved root sits at 0, 0")
        check(((els[2]["props"] as? [String: Any])?["text"] as? String) == "{{text}}", "text became {{text}}")
        check(fm.fileExists(atPath: series.url.appendingPathComponent("assets/dot.svg").path), "sprite copied into the kit")
        check(fm.fileExists(atPath: series.url.appendingPathComponent("fonts/hand.woff2").path), "font copied into the kit")
        let anims = c["animations"] as? [[String: Any]] ?? []
        check(anims.count == 2 && MotionDocument.num(anims[0]["start"]) == 0 && ((anims[1]["tracks"] as? [String: Any])?["opacity"] as? [[Any]])?.first.flatMap { MotionDocument.num($0.first) } == 0.2,
              "animations kept, relative to the first (0 and 0.2)")

        var d = try MotionDocument.load(dst)
        let ops: [[String: Any]] = [["op": "use_kit", "kit": "series"],
                                    ["op": "insert", "kit": "series", "component": "note", "at": [100, 50], "t": 3, "params": ["text": "an issue"]],
                                    ["op": "insert", "kit": "series", "component": "note", "at": [400, 50], "t": 4]]
        let x = try MotionKit.expand(ops, doc: &d)
        _ = try d.apply(x.ops)
        try d.save()
        d = try MotionDocument.load(dst)
        check(d.element("note") != nil && d.element("note-2") != nil && d.element("note-2-text") != nil, "two inserts get unique ids (note, note-2)")
        check(d.props("note-text")["text"] as? String == "an issue" && d.props("note-2-text")["text"] as? String == "a README", "params filled (given and default)")
        check(MotionDocument.num(d.props("note")["x"]) == 100 && MotionDocument.num(d.props("note-2")["x"]) == 400, "roots placed at `at`")
        check(d.element("note-art")?["parent"] as? String == "note", "children re-parented")
        check(d.animations.contains { $0["target"] as? String == "note" && MotionDocument.num($0["start"]) == 3 }, "animations shifted to t")
        check(fm.fileExists(atPath: dst.appendingPathComponent("assets/kits/series/assets/dot.svg").path) && d.props("note-art")["asset"] as? String == "dot",
              "sprite copied into the film and registered")
        let th = d.scene["theme"] as? [String: Any] ?? [:]
        check((th["colors"] as? [String: Any])?["accent"] as? String == "#0f0", "use_kit brings the base kit's colours")
        check(((th["fonts"] as? [String: Any])?["hand"] as? [String: Any])?["src"] as? String == "assets/kits/series/fonts/hand.woff2", "font copied and pointed at")
        let fx = (d.camera["effects"] as? [[String: Any]] ?? []).first { $0["type"] as? String == "handheld" }
        check(fx.flatMap { MotionDocument.num($0["duration"]) } == 20, "whole-film handheld spans the film")
        check(((d.scene["meta"] as? [String: Any])?["kits"] as? [String]) == ["series"], "film notes the kit it uses")
        var bad = try MotionDocument.load(dst)
        check((try? MotionKit.expand([["op": "insert", "kit": "series", "component": "nope"]], doc: &bad)) == nil, "unknown component is an error")
        print(failed == 0 ? "ALL PASS" : "\(failed) FAILED")
        if failed > 0 { exit(1) }
    }
}
