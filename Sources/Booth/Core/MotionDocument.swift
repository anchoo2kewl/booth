import Foundation

/// A `.boothmotion` bundle's scene.json, held as plain JSON so nothing a newer player understands is lost on save.
/// Edits come in as small ops (the editor, the MCP `motion` tool and the CLI all use the same ones):
///
///     {"op": "set", "id": "title", "props": {"text": "…", "x": 120}}
///     {"op": "add", "element": {"id": "…", "type": "text", "props": {…}}}
///     {"op": "remove", "id": "…"}                         (its children and animations go too)
///     {"op": "animate", "animation": {"id": "…", "target": "…", "preset": "pop-in", "start": 2, "duration": 0.6}}
///     {"op": "key", "id": "…", "prop": "x", "t": 3.2, "value": 400, "ease": "power2.out"}
///     {"op": "unanimate", "id": "<animation id>"}
///     {"op": "morph", "id": "…", "to": "<next code | TeX | f(x) | path d>", "start": 5, "duration": 1.4}
///     {"op": "shot", "shot": {"id": "s3", "start": 8, "duration": 1.2, "move": "push-in", "to": {…}}}
///     {"op": "unshot", "id": "s3"}
///     {"op": "beat", "beat": {"id": "b2", "start": 5, "finish": 11.8, "line": 2, "vo": "…"}}
///     {"op": "canvas", "props": {"duration": 74}}
///     {"op": "theme", "props": {"colors": {"accent": "#2E7D5B"}}}
///     {"op": "asset", "id": "inkSticky", "asset": {"type": "svg", "src": "assets/…", "width": 272, "height": 251}}
///     (kits: "use_kit" and "insert" are expanded into these first, see MotionKit)
struct MotionDocument {
    enum MotionError: LocalizedError {
        case bad(String), notFound(String)
        var errorDescription: String? {
            switch self {
            case let .bad(m): "Motion document: \(m)"
            case let .notFound(id): "No element or animation '\(id)'"
            }
        }
    }

    let url: URL
    var scene: [String: Any]

    var sceneURL: URL { url.appendingPathComponent("scene.json") }

    static func load(_ url: URL) throws -> MotionDocument {
        let d = try Data(contentsOf: url.appendingPathComponent("scene.json"))
        guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any], o["format"] as? String == "boothmotion" || o["elements"] != nil else {
            throw MotionError.bad("\(url.lastPathComponent)/scene.json isn't a boothmotion scene")
        }
        return MotionDocument(url: url, scene: o)
    }

    var data: Data { (try? JSONSerialization.data(withJSONObject: scene, options: [.prettyPrinted, .sortedKeys])) ?? Data() }

    func save() throws { try data.write(to: sceneURL, options: .atomic) }

    // MARK: Reading

    var canvas: [String: Any] { scene["canvas"] as? [String: Any] ?? [:] }
    var width: Double { (canvas["width"] as? Double) ?? 1920 }
    var height: Double { (canvas["height"] as? Double) ?? 1080 }
    var fps: Double { (canvas["fps"] as? Double) ?? 60 }
    var duration: Double { (canvas["duration"] as? Double) ?? 0 }
    var elements: [[String: Any]] { scene["elements"] as? [[String: Any]] ?? [] }
    var animations: [[String: Any]] { scene["animations"] as? [[String: Any]] ?? [] }
    var camera: [String: Any] { scene["camera"] as? [String: Any] ?? [:] }
    var shots: [[String: Any]] { camera["shots"] as? [[String: Any]] ?? [] }
    var beats: [[String: Any]] { scene["beats"] as? [[String: Any]] ?? [] }

    func element(_ id: String) -> [String: Any]? { elements.first { $0["id"] as? String == id } }
    func props(_ id: String) -> [String: Any] { element(id)?["props"] as? [String: Any] ?? [:] }

    /// Ids of `id` and everything inside it.
    func subtree(_ id: String) -> Set<String> {
        var out: Set<String> = [id]
        var grew = true
        while grew {
            grew = false
            for e in elements { if let p = e["parent"] as? String, out.contains(p), let i = e["id"] as? String, out.insert(i).inserted { grew = true } }
        }
        return out
    }

    /// A token-cheap summary: canvas, one short row per element, beats, shot and animation counts.
    func outline(elementsLimit: Int = 200) -> [String: Any] {
        let animsByTarget = Dictionary(grouping: animations, by: { $0["target"] as? String ?? "" })
        let rows: [[String: Any]] = elements.prefix(elementsLimit).map { e in
            let p = e["props"] as? [String: Any] ?? [:]
            var r: [String: Any] = ["id": e["id"] ?? "", "type": e["type"] ?? ""]
            if let n = e["name"] as? String { r["name"] = n }
            if let par = e["parent"] as? String { r["parent"] = par }
            if let t = (p["text"] ?? p["tex"] ?? p["fn"] ?? (p["code"] as? String)?.split(separator: "\n").first.map(String.init)) as? String {
                r["text"] = t.count > 60 ? String(t.prefix(57)) + "…" : t
            }
            if let a = p["asset"] as? String { r["asset"] = a }
            let box = ["x", "y", "w", "h"].compactMap { (p[$0] as? Double).map { Int($0.rounded()) } }
            if box.count == 4 { r["box"] = box }
            if let l = e["layer"] as? String, l == "screen" { r["screen"] = true }
            if e["locked"] as? Bool == true { r["locked"] = true }
            if p["visible"] as? Bool == false { r["hidden"] = true }
            if let a = animsByTarget[e["id"] as? String ?? ""] {
                r["anim"] = a.compactMap { ($0["preset"] as? String) ?? (($0["tracks"] as? [String: Any]).map { "keys:" + $0.keys.sorted().joined(separator: ",") }) }
            }
            return r
        }
        return [
            "canvas": [Int(width), Int(height), Int(fps), (duration * 100).rounded() / 100],
            "elements": rows,
            "more": max(0, elements.count - elementsLimit),
            "beats": beats.map { b -> [String: Any] in
                var o: [String: Any] = ["id": b["id"] ?? "", "start": b["start"] ?? 0, "finish": b["finish"] ?? 0]
                if let l = b["line"] { o["line"] = l }
                if let v = (b["vo"] ?? b["label"]) as? String { o["vo"] = v.count > 70 ? String(v.prefix(67)) + "…" : v }
                return o
            },
            "shots": shots.map { s in "\(s["id"] ?? "") \(s["move"] ?? "") @\(s["start"] ?? 0)+\(s["duration"] ?? 0)" },
            "animations": animations.count,
        ]
    }

    // MARK: Editing

    mutating func setElements(_ e: [[String: Any]]) { scene["elements"] = e }
    mutating func setAnimations(_ a: [[String: Any]]) { scene["animations"] = a }

    /// Apply ops in order; all or nothing. Returns a short line per op.
    mutating func apply(_ ops: [[String: Any]]) throws -> [String] {
        var copy = self
        var log: [String] = []
        for op in ops { log.append(try copy.apply(op)) }
        self = copy
        return log
    }

    static func merge(_ a: [String: Any], _ b: [String: Any]) -> [String: Any] {
        var out = a
        for (k, v) in b {
            if v is NSNull { out[k] = nil }
            else if let bv = v as? [String: Any], let av = out[k] as? [String: Any] { out[k] = merge(av, bv) }
            else { out[k] = v }
        }
        return out
    }

    mutating func apply(_ op: [String: Any]) throws -> String {
        guard let kind = op["op"] as? String else { throw MotionError.bad("op without \"op\"") }
        // With `at` (auto-key), keyed props become keyframes at that time.
        if ["set", "move", "resize"].contains(kind), op["at"] != nil { return try applyAtTime(op) }
        switch kind {
        case "set":
            guard let id = op["id"] as? String, let props0 = op["props"] as? [String: Any] else { throw MotionError.bad("set needs id and props") }
            var els = elements
            guard let i = els.firstIndex(where: { $0["id"] as? String == id }) else { throw MotionError.notFound(id) }
            var props = props0
            // Text set on a text made of spans replaces the spans (keeping the first span's colour and weight).
            if let text = props["text"] as? String, props["spans"] == nil, let spans = (els[i]["props"] as? [String: Any])?["spans"] as? [[String: Any]] {
                var first = spans.first ?? [:]
                first["text"] = text
                props["spans"] = [first]
                props["text"] = nil
            }
            els[i]["props"] = Self.merge(els[i]["props"] as? [String: Any] ?? [:], props)
            for key in ["name", "parent", "layer", "locked"] where op[key] != nil { els[i][key] = op[key] is NSNull ? nil : op[key] }
            setElements(els)
            return "set \(id) \(props.keys.sorted().joined(separator: ","))"
        case "add":
            guard var e = op["element"] as? [String: Any], let id = e["id"] as? String, e["type"] is String else { throw MotionError.bad("add needs element {id, type, props}") }
            guard element(id) == nil else { throw MotionError.bad("id '\(id)' is taken") }
            if e["props"] == nil { e["props"] = [String: Any]() }
            var els = elements
            if let after = op["after"] as? String, let i = els.firstIndex(where: { $0["id"] as? String == after }) { els.insert(e, at: i + 1) } else { els.append(e) }
            setElements(els)
            if let enter = op["enter"] as? String, !enter.isEmpty {
                _ = try apply(["op": "animate", "animation": ["id": "a-\(id)-enter", "target": id, "preset": enter,
                                                             "start": Self.num(op["at"]) ?? 0, "duration": Self.num(op["duration"]) ?? 0.6]])
                return "added \(id) (\(enter))"
            }
            return "added \(id)"
        case "remove":
            guard let id = op["id"] as? String else { throw MotionError.bad("remove needs id") }
            guard element(id) != nil else { throw MotionError.notFound(id) }
            let gone = subtree(id)
            setElements(elements.filter { !gone.contains($0["id"] as? String ?? "") })
            setAnimations(animations.filter { !gone.contains($0["target"] as? String ?? "") })
            return "removed \(gone.count) element\(gone.count == 1 ? "" : "s")"
        case "animate":
            guard var a = op["animation"] as? [String: Any], let target = a["target"] as? String else { throw MotionError.bad("animate needs animation {target, preset|tracks}") }
            guard element(target) != nil else { throw MotionError.notFound(target) }
            var anims = animations
            if a["id"] == nil { a["id"] = "a-\(target)-\(anims.count + 1)" }
            if let i = anims.firstIndex(where: { $0["id"] as? String == a["id"] as? String }) { anims[i] = a } else { anims.append(a) }
            setAnimations(anims)
            return "animated \(target) (\(a["preset"] as? String ?? "tracks"))"
        case "key":
            guard let id = op["id"] as? String, let prop = op["prop"] as? String, let t = Self.num(op["t"]), let value = op["value"] else {
                throw MotionError.bad("key needs id, prop, t, value")
            }
            guard element(id) != nil else { throw MotionError.notFound(id) }
            setKey(id, prop, t, value, ease: op["ease"] as? String)
            return "key \(id).\(prop) @\(t)"
        case "morph":
            // A Transform to a next state: code, TeX, a graph's f(x) or a path's d.
            guard let id = op["id"] as? String, let to = op["to"] else { throw MotionError.bad("morph needs id, to, start") }
            guard element(id) != nil else { throw MotionError.notFound(id) }
            var anims = animations
            let start = (op["start"] as? NSNumber)?.doubleValue ?? 0
            var a: [String: Any] = ["id": op["aid"] as? String ?? "m-\(id)-\(Int((start * 100).rounded()))", "target": id, "preset": "Transform",
                                    "start": start, "duration": (op["duration"] as? NSNumber)?.doubleValue ?? 1.4, "params": ["to": to]]
            if let e = op["ease"] as? String { a["ease"] = e }
            if let i = anims.firstIndex(where: { $0["id"] as? String == a["id"] as? String }) { anims[i] = a } else { anims.append(a) }
            setAnimations(anims)
            return "morph \(id) @\(start)"
        case "unanimate":
            guard let id = op["id"] as? String else { throw MotionError.bad("unanimate needs id") }
            let before = animations.count
            setAnimations(animations.filter { $0["id"] as? String != id })
            guard animations.count < before else { throw MotionError.notFound(id) }
            return "removed animation \(id)"
        case "shot", "unshot":
            var cam = camera
            var list = shots
            if kind == "shot" {
                guard let s = op["shot"] as? [String: Any], let id = s["id"] as? String else { throw MotionError.bad("shot needs {id, start, duration, to|frame}") }
                if let i = list.firstIndex(where: { $0["id"] as? String == id }) {
                    // Framing given as a target replaces framing by elements (and the other way round).
                    var s = s
                    let place = ["cx", "cy", "zoom"]
                    if let to = s["to"] as? [String: Any], place.contains(where: { to[$0] != nil }), s["frame"] == nil, list[i]["frame"] != nil { s["frame"] = NSNull() }
                    if s["frame"] is [String: Any], let to = list[i]["to"] as? [String: Any], place.contains(where: { to[$0] != nil }) {
                        var t = s["to"] as? [String: Any] ?? [:]
                        for k in place where t[k] == nil { t[k] = NSNull() }
                        s["to"] = t
                    }
                    list[i] = Self.merge(list[i], s)
                } else { list.append(s) }
            } else {
                guard let id = op["id"] as? String, list.contains(where: { $0["id"] as? String == id }) else { throw MotionError.notFound(op["id"] as? String ?? "") }
                list.removeAll { $0["id"] as? String == id }
            }
            list.sort { (Self.num($0["start"]) ?? 0) < (Self.num($1["start"]) ?? 0) }
            cam["shots"] = list
            scene["camera"] = cam
            return "\(kind) \(op["id"] as? String ?? ((op["shot"] as? [String: Any])?["id"] as? String ?? ""))"
        case "beat":
            guard let b = op["beat"] as? [String: Any], let id = b["id"] as? String else { throw MotionError.bad("beat needs {id, start, finish}") }
            var list = beats
            if let i = list.firstIndex(where: { $0["id"] as? String == id }) { list[i] = Self.merge(list[i], b) } else { list.append(b) }
            list.sort { (Self.num($0["start"]) ?? 0) < (Self.num($1["start"]) ?? 0) }
            scene["beats"] = list
            return "beat \(id)"
        case "asset":
            // a sprite or image the scene can use: {"op": "asset", "id": "inkSticky", "asset": {type, src, width, height}} (null removes)
            guard let id = op["id"] as? String else { throw MotionError.bad("asset needs id") }
            var list = scene["assets"] as? [String: Any] ?? [:]
            if let a = op["asset"] as? [String: Any] { list[id] = a } else { list[id] = nil }
            scene["assets"] = list
            return "asset \(id)"
        case "canvas", "theme", "meta", "camera":
            guard let props = op["props"] as? [String: Any] else { throw MotionError.bad("\(kind) needs props") }
            scene[kind] = Self.merge(scene[kind] as? [String: Any] ?? [:], props)
            return "\(kind) \(props.keys.sorted().joined(separator: ","))"
        default:
            return try applyEdit(kind, op)
        }
    }

    // MARK: Bundles

    /// The player Booth ships (copied into every bundle it creates): the app's Resources, else the repo checkout.
    static var playerTemplate: URL? {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("motion-player"), FileManager.default.fileExists(atPath: r.appendingPathComponent("player.js").path) { return r }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/motion-player")
        return FileManager.default.fileExists(atPath: repo.appendingPathComponent("player.js").path) ? repo : nil
    }

    /// A new bundle at `url` with `scene` and the shipped player.
    static func create(at url: URL, scene: [String: Any]) throws -> MotionDocument {
        let fm = FileManager.default
        try fm.createDirectory(at: url.appendingPathComponent("assets/sprites"), withIntermediateDirectories: true)
        if let t = playerTemplate {
            let dst = url.appendingPathComponent("player")
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: t, to: dst)
        }
        let doc = MotionDocument(url: url, scene: scene)
        try doc.save()
        return doc
    }

    // MARK: Player features

    /// What a bundle's player supports: 1 = the first format; 2 adds code, math, axes/graph, Write/Create/
    /// Transform/Indicate/Circumscribe, focus, trace, path fill and morphs (see docs/MOTION.md). The API stays v1.
    static func playerFeatures(_ player: URL) -> Int {
        guard let js = try? String(contentsOf: player.appendingPathComponent("player.js"), encoding: .utf8),
              let r = js.range(of: #"features:\s*(\d+)"#, options: .regularExpression) else { return 1 }
        return Int(js[r].filter(\.isNumber)) ?? 1
    }

    static let v2Types: Set<String> = ["code", "math", "axes", "graph"]
    static let v2Presets: Set<String> = ["write", "create", "transform", "morph", "indicate", "circumscribe", "focus", "unfocus", "trace", "fadein"]

    /// Ops that need a features-2 player.
    static func needsV2(_ ops: [[String: Any]]) -> Bool {
        ops.contains { op in
            if op["op"] as? String == "morph" { return true }
            if let t = (op["element"] as? [String: Any])?["type"] as? String, v2Types.contains(t) { return true }
            if let pr = ((op["animation"] as? [String: Any])?["preset"] ?? op["enter"]) as? String,
               v2Presets.contains(pr.lowercased().replacingOccurrences(of: "-", with: "")) { return true }
            if let props = op["props"] as? [String: Any], props["fill"] != nil, op["op"] as? String == "set" { return true }
            return false
        }
    }

    /// Give the bundle Booth's player when its own is older than `features` (the API is the same; features only
    /// add). Returns true when it changed.
    @discardableResult
    func upgradePlayer(to features: Int = 2) throws -> Bool {
        let dst = url.appendingPathComponent("player")
        guard let t = Self.playerTemplate, Self.playerFeatures(dst) < features, Self.playerFeatures(t) >= features else { return false }
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.copyItem(at: t, to: dst)
        return true
    }

    /// Copy a bundle into a project (replacing any older copy), keeping its own player.
    static func copy(_ src: URL, into dir: URL) throws -> URL {
        let dst = dir.appendingPathComponent(src.lastPathComponent)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.copyItem(at: src, to: dst)
        return dst
    }
}
