import Foundation

// Kits: what a set of films share. A kit is a folder (default ~/Music/Booth/Kits/<id>, or BOOTH_KITS_DIR) with a
// kit.json: a theme (colours, fonts, shadows, background), camera defaults, sprites and fonts as files, and
// components (a few elements, optionally animated, with {{params}} in their text). A kit can extend others: a
// series kit ("ai-agent-lens") builds on a personal one ("house") that any project can use. See docs/KITS.md.
//
// Kits are used through two ops, expanded here into plain ones before the document applies them (so the editor,
// the MCP `motion` tool and the CLI all share them, and undo works as for any edit):
//
//     {"op": "use_kit", "kit": "ai-agent-lens"}            the kit's theme, fonts, background and camera defaults
//     {"op": "insert", "kit": "ai-agent-lens", "component": "sticky-note", "at": [x, y], "t": 3.2,
//      "params": {"text": "a README"}, "id": "note-1", "layer": "screen", "enter": "pop-in"}
//
// Files a component needs (sprites, fonts) are copied into the bundle, so a film keeps working without the kit.
struct MotionKit {
    enum KitError: LocalizedError {
        case notFound(String), bad(String)
        var errorDescription: String? {
            switch self {
            case let .notFound(id): "No kit or component '\(id)' (kits: \(MotionKit.list().map(\.id).joined(separator: ", ")))"
            case let .bad(m): "Kit: \(m)"
            }
        }
    }

    let id: String
    let url: URL
    var json: [String: Any]

    static var root: URL {
        let env = ProcessInfo.processInfo.environment["BOOTH_KITS_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let dir = env.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("Booth/Kits", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()   // the kits folder may be a link to a repo
    }

    var name: String { json["name"] as? String ?? id }
    var extends: [String] { json["extends"] as? [String] ?? [] }
    var components: [[String: Any]] { json["components"] as? [[String: Any]] ?? [] }
    var assets: [String: Any] { json["assets"] as? [String: Any] ?? [:] }
    var theme: [String: Any] { json["theme"] as? [String: Any] ?? [:] }
    var kitURL: URL { url.appendingPathComponent("kit.json") }

    static func list() -> [MotionKit] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { try? load($0.lastPathComponent) }.sorted { $0.id < $1.id }
    }

    static func load(_ id: String) throws -> MotionKit {
        let url = root.appendingPathComponent(id, isDirectory: true)
        guard let d = try? Data(contentsOf: url.appendingPathComponent("kit.json")),
              let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw KitError.notFound(id) }
        return MotionKit(id: id, url: url, json: o)
    }

    /// Create an empty kit (or return the existing one).
    static func create(_ id: String, name: String? = nil, extends: [String] = []) throws -> MotionKit {
        if let k = try? load(id) { return k }
        let url = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let k = MotionKit(id: id, url: url, json: ["format": "boothkit", "version": 1, "id": id, "name": name ?? id, "extends": extends,
                                                  "theme": [String: Any](), "assets": [String: Any](), "components": [[String: Any]]()])
        try k.save()
        return k
    }

    func save() throws {
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: kitURL, options: .atomic)
    }

    /// This kit and everything it extends, bases first (each once).
    func chain() throws -> [MotionKit] {
        var out: [MotionKit] = [], seen: Set<String> = []
        func visit(_ k: MotionKit) throws {
            guard seen.insert(k.id).inserted else { return }
            for b in k.extends { try visit(try MotionKit.load(b)) }
            out.append(k)
        }
        try visit(self)
        return out
    }

    /// A component by id, looked up in this kit first, then in what it extends; with the kit that holds it.
    func component(_ cid: String) throws -> (MotionKit, [String: Any]) {
        for k in try chain().reversed() {
            if let c = k.components.first(where: { $0["id"] as? String == cid }) { return (k, c) }
        }
        throw KitError.notFound("\(id)/\(cid)")
    }

    /// The theme with everything it extends merged in (later kits win).
    func resolvedTheme() throws -> [String: Any] {
        try chain().reduce([String: Any]()) { MotionDocument.merge($0, $1.theme) }
    }
    func resolvedCamera() throws -> [String: Any] {
        try chain().reduce([String: Any]()) { MotionDocument.merge($0, $1.json["camera"] as? [String: Any] ?? [:]) }
    }
    /// Assets by key with the kit folder each lives in.
    func resolvedAssets() throws -> [String: (MotionKit, [String: Any])] {
        var out: [String: (MotionKit, [String: Any])] = [:]
        for k in try chain() { for (key, v) in k.assets { if let a = v as? [String: Any] { out[key] = (k, a) } } }
        return out
    }

    // MARK: Expanding kit ops

    /// Turn `use_kit` and `insert` ops into plain ones, copying the files they need into the bundle.
    static func expand(_ ops: [[String: Any]], doc: inout MotionDocument) throws -> (ops: [[String: Any]], notes: [String]) {
        guard ops.contains(where: { ["use_kit", "insert"].contains($0["op"] as? String ?? "") }) else { return (ops, []) }
        var out: [[String: Any]] = [], notes: [String] = []
        var scratch = doc   // ops applied as we go, so later inserts see earlier ids and assets
        for op in ops {
            let kind = op["op"] as? String ?? ""
            var plain: [[String: Any]]
            switch kind {
            case "use_kit":
                guard let kid = op["kit"] as? String else { throw KitError.bad("use_kit needs kit") }
                plain = try MotionKit.load(kid).useOps(doc: scratch)
                notes.append("kit \(kid)")
            case "insert":
                guard let kid = op["kit"] as? String, let cid = op["component"] as? String else { throw KitError.bad("insert needs kit and component") }
                plain = try MotionKit.load(kid).insertOps(cid, op: op, doc: scratch)
                notes.append("inserted \(kid)/\(cid) as \((plain.first { $0["op"] as? String == "add" }?["element"] as? [String: Any])?["id"] as? String ?? "?")")
            default:
                plain = [op]
            }
            _ = try scratch.apply(plain)
            out += plain
        }
        return (out, notes)
    }

    /// The bundle path a kit file is copied to (`assets/kits/<kit>/<path in the kit>`), copying it if needed.
    private func bring(_ src: String, into doc: MotionDocument) throws -> String {
        let from = url.appendingPathComponent(src)
        let rel = "assets/kits/\(id)/\(src)"
        let to = doc.url.appendingPathComponent(rel)
        let fm = FileManager.default
        guard fm.fileExists(atPath: from.path) else { throw KitError.bad("\(id) is missing \(src)") }
        if !fm.contentsEqual(atPath: from.path, andPath: to.path) {
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: to)
            try fm.copyItem(at: from, to: to)
        }
        return rel
    }

    /// A theme with its font files brought into the bundle (font `src`s rewritten).
    private func themeForBundle(_ theme: [String: Any], doc: MotionDocument) throws -> [String: Any] {
        var t = theme
        if let fonts = t["fonts"] as? [String: Any] {
            var f = fonts
            for (k, v) in fonts {
                guard var font = v as? [String: Any], let src = font["src"] as? String, !src.hasPrefix("http") else { continue }
                font["src"] = try owner(ofFile: src).bring(src, into: doc)
                f[k] = font
            }
            t["fonts"] = f
        }
        return t
    }

    /// The kit in the chain whose folder holds `src` (fonts and assets can come from a base kit).
    private func owner(ofFile src: String) throws -> MotionKit {
        for k in try chain().reversed() where FileManager.default.fileExists(atPath: k.url.appendingPathComponent(src).path) { return k }
        return self
    }

    /// Ops that give a film this kit's look: theme (kit wins), camera effects by type, motion blur, and a note of the kit.
    func useOps(doc: MotionDocument) throws -> [[String: Any]] {
        var ops: [[String: Any]] = [["op": "theme", "props": try themeForBundle(try resolvedTheme(), doc: doc)]]
        let cam = try resolvedCamera()
        var camProps: [String: Any] = [:]
        if let mb = cam["motionBlur"] { camProps["motionBlur"] = mb }
        if let fx = cam["effects"] as? [[String: Any]], !fx.isEmpty {
            // one of each kit effect type (a whole-film effect spans the film), the film's other effects kept
            let kinds = Set(fx.compactMap { $0["type"] as? String })
            var list = (doc.camera["effects"] as? [[String: Any]] ?? []).filter { !kinds.contains($0["type"] as? String ?? "") }
            for var e in fx {
                if e["duration"] == nil || e["whole"] as? Bool == true { e["start"] = e["start"] ?? 0; e["duration"] = doc.duration; e["whole"] = nil }
                list.append(e)
            }
            camProps["effects"] = list
        }
        if !camProps.isEmpty { ops.append(["op": "camera", "props": camProps]) }
        var kits = (doc.scene["meta"] as? [String: Any])?["kits"] as? [String] ?? []
        if !kits.contains(id) { kits.append(id) }
        ops.append(["op": "meta", "props": ["kits": kits]])
        return ops
    }

    /// Ops that put a component into the film: its assets and any theme keys it uses that the film lacks, then its
    /// elements (ids made unique, roots placed at `at`, {{params}} filled) and animations shifted to `t`.
    func insertOps(_ cid: String, op: [String: Any], doc: MotionDocument) throws -> [[String: Any]] {
        let (home, comp) = try component(cid)
        let params = (comp["params"] as? [String: Any] ?? [:]).merging(op["params"] as? [String: Any] ?? [:]) { $1 }
        func fill(_ v: Any) -> Any {
            if let s = v as? String {
                var r = s
                for (k, val) in params { r = r.replacingOccurrences(of: "{{\(k)}}", with: "\(val)") }
                return r
            }
            if let a = v as? [Any] { return a.map(fill) }
            if let o = v as? [String: Any] { return o.mapValues(fill) }
            return v
        }
        let els = (comp["elements"] as? [[String: Any]] ?? []).map { fill($0) as! [String: Any] }
        guard !els.isEmpty else { throw KitError.bad("\(home.id)/\(cid) has no elements") }
        let localIDs = Set(els.compactMap { $0["id"] as? String })
        let taken = Set(doc.elements.compactMap { $0["id"] as? String })
        // the root takes the prefix itself; others are prefix-local
        var prefix = op["id"] as? String ?? cid
        if op["id"] == nil || taken.contains(prefix) {
            let base = prefix
            var n = 1
            while taken.contains(prefix) || localIDs.contains(where: { taken.contains("\(prefix)-\($0)") }) { n += 1; prefix = "\(base)-\(n)" }
        }
        let rootID = els.first { e in !((e["parent"] as? String).map(localIDs.contains) ?? false) }?["id"] as? String
        func newID(_ local: String) -> String { local == rootID ? prefix : "\(prefix)-\(local)" }

        var ops: [[String: Any]] = []
        // theme keys the component may use that the film doesn't have yet (the film's own values are kept)
        let kitTheme = try themeForBundle(try resolvedTheme(), doc: doc)
        let filmTheme = doc.scene["theme"] as? [String: Any] ?? [:]
        var missing: [String: Any] = [:]
        for key in ["colors", "fonts", "shadows"] {
            let have = filmTheme[key] as? [String: Any] ?? [:]
            let add = (kitTheme[key] as? [String: Any] ?? [:]).filter { have[$0.key] == nil }
            if !add.isEmpty { missing[key] = add }
        }
        if !missing.isEmpty { ops.append(["op": "theme", "props": missing]) }
        // sprites: copy the file, reuse a film asset with the same file, else add under the kit's key (or kit-key)
        let kitAssets = try resolvedAssets()
        let filmAssets = doc.scene["assets"] as? [String: Any] ?? [:]
        var assetKey: [String: String] = [:]
        for e in els {
            guard let key = (e["props"] as? [String: Any])?["asset"] as? String, assetKey[key] == nil, let (owner, a) = kitAssets[key], let src = a["src"] as? String else { continue }
            let rel = try owner.bring(src, into: doc)
            var entry = a
            entry["src"] = rel
            if let (k, _) = filmAssets.first(where: { ($0.value as? [String: Any])?["src"] as? String == rel }) { assetKey[key] = k; continue }
            let k = filmAssets[key] == nil ? key : "\(owner.id)-\(key)"
            ops.append(["op": "asset", "id": k, "asset": entry])
            assetKey[key] = k
        }
        let at = op["at"] as? [Any] ?? []
        let ax = MotionDocument.num(at.first) ?? 0, ay = MotionDocument.num(at.count > 1 ? at[1] : nil) ?? 0
        let t0 = MotionDocument.num(op["t"]) ?? 0
        for var e in els {
            let local = e["id"] as? String ?? ""
            e["id"] = newID(local)
            var p = e["props"] as? [String: Any] ?? [:]
            if let k = p["asset"] as? String, let nk = assetKey[k] { p["asset"] = nk }
            if let par = e["parent"] as? String, localIDs.contains(par) { e["parent"] = newID(par) } else {
                e["parent"] = op["parent"] as? String
                p["x"] = (MotionDocument.num(p["x"]) ?? 0) + ax
                p["y"] = (MotionDocument.num(p["y"]) ?? 0) + ay
                if let layer = op["layer"] as? String { e["layer"] = layer }
            }
            e["props"] = p
            ops.append(["op": "add", "element": e])
        }
        let anims = comp["animations"] as? [[String: Any]] ?? []
        for (i, a0) in anims.enumerated() {
            guard let target = a0["target"] as? String, localIDs.contains(target) else { continue }
            var a = fill(a0) as! [String: Any]
            a["id"] = "a-\(prefix)-\(i + 1)"
            a["target"] = newID(target)
            if let s = MotionDocument.num(a["start"]) { a["start"] = MotionDocument.r2(s + t0) }
            if let tracks = a["tracks"] as? [String: Any] {
                a["tracks"] = tracks.mapValues { keys -> Any in
                    (keys as? [[Any]] ?? []).map { k -> [Any] in var k = k; if let t = MotionDocument.num(k.first) { k[0] = MotionDocument.r2(t + t0) }; return k }
                }
            }
            ops.append(["op": "animate", "animation": a])
        }
        if anims.isEmpty, let enter = op["enter"] as? String, !enter.isEmpty {
            ops.append(["op": "animate", "animation": ["id": "a-\(prefix)-enter", "target": prefix, "preset": enter, "start": MotionDocument.r2(t0), "duration": 0.6]])
        }
        return ops
    }

    // MARK: Saving into a kit

    /// Save an element (with everything inside it and its animations) from a film as a component of this kit.
    /// `params` turns text into parameters: {"text": "a README"} makes that text {{text}}. Times become relative to
    /// the component's first animation; the root sits at 0, 0. Sprites and fonts it uses are copied into the kit.
    mutating func saveComponent(_ cid: String, name: String?, from doc: MotionDocument, element eid: String, params: [String: String] = [:],
                                animations keepAnims: Bool = true, description: String? = nil) throws {
        guard doc.element(eid) != nil else { throw MotionDocument.MotionError.notFound(eid) }
        let ids = doc.subtree(eid)
        func local(_ id: String) -> String { id == eid ? "root" : (id.hasPrefix(eid + "-") ? String(id.dropFirst(eid.count + 1)) : id) }
        func param(_ v: Any) -> Any {
            if let s = v as? String {
                var r = s
                for (k, val) in params where !val.isEmpty { r = r.replacingOccurrences(of: val, with: "{{\(k)}}") }
                return r
            }
            if let a = v as? [Any] { return a.map(param) }
            if let o = v as? [String: Any] { return o.mapValues(param) }
            return v
        }
        var usedAssets: Set<String> = [], usedFonts: Set<String> = []
        var els: [[String: Any]] = []
        for e0 in doc.elements where ids.contains(e0["id"] as? String ?? "") {
            var e = e0
            let id = e["id"] as? String ?? ""
            e["id"] = local(id)
            var p = e["props"] as? [String: Any] ?? [:]
            if id == eid { e["parent"] = nil; e["layer"] = e0["layer"]; p["x"] = 0; p["y"] = 0 } else if let par = e["parent"] as? String { e["parent"] = local(par) }
            if let a = p["asset"] as? String { usedAssets.insert(a) }
            if let f = p["font"] as? String { usedFonts.insert(f) }
            for s in p["spans"] as? [[String: Any]] ?? [] { if let f = s["font"] as? String { usedFonts.insert(f) } }
            e["props"] = p
            e["locked"] = nil; e["hidden"] = nil
            els.append(param(e) as! [String: Any])
        }
        var anims: [[String: Any]] = []
        if keepAnims {
            let mine = doc.animations.filter { ids.contains($0["target"] as? String ?? "") }
            let starts = mine.compactMap { a -> Double? in
                if let s = MotionDocument.num(a["start"]) { return s }
                return (a["tracks"] as? [String: Any])?.values.compactMap { ($0 as? [[Any]])?.first.flatMap { MotionDocument.num($0.first) } }.min()
            }
            let t0 = starts.min() ?? 0
            for var a in mine {
                a["id"] = nil
                a["target"] = local(a["target"] as? String ?? "")
                if let s = MotionDocument.num(a["start"]) { a["start"] = MotionDocument.r2(s - t0) }
                if let tracks = a["tracks"] as? [String: Any] {
                    a["tracks"] = tracks.mapValues { keys -> Any in
                        (keys as? [[Any]] ?? []).map { k -> [Any] in var k = k; if let t = MotionDocument.num(k.first) { k[0] = MotionDocument.r2(t - t0) }; return k }
                    }
                }
                anims.append(param(a) as! [String: Any])
            }
        }
        // files: sprites and fonts into the kit's folder
        let fm = FileManager.default
        var kitAssets = assets
        let filmAssets = doc.scene["assets"] as? [String: Any] ?? [:]
        for key in usedAssets {
            guard var a = filmAssets[key] as? [String: Any], let src = a["src"] as? String, !src.hasPrefix("http") else { continue }
            let rel = "assets/" + URL(fileURLWithPath: src).lastPathComponent
            let to = url.appendingPathComponent(rel)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.contentsEqual(atPath: doc.url.appendingPathComponent(src).path, andPath: to.path) {
                try? fm.removeItem(at: to)
                try fm.copyItem(at: doc.url.appendingPathComponent(src), to: to)
            }
            a["src"] = rel
            kitAssets[key] = a
        }
        json["assets"] = kitAssets
        let have = try resolvedTheme()
        var theme = self.theme
        var fonts = theme["fonts"] as? [String: Any] ?? [:]
        let filmFonts = (doc.scene["theme"] as? [String: Any])?["fonts"] as? [String: Any] ?? [:]
        for f in usedFonts where (have["fonts"] as? [String: Any])?[f] == nil {
            guard var font = filmFonts[f] as? [String: Any], let src = font["src"] as? String else { continue }
            let rel = "fonts/" + URL(fileURLWithPath: src).lastPathComponent
            let to = url.appendingPathComponent(rel)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: to.path) { try fm.copyItem(at: doc.url.appendingPathComponent(src), to: to) }
            font["src"] = rel
            fonts[f] = font
        }
        if !fonts.isEmpty { theme["fonts"] = fonts; json["theme"] = theme }
        var c: [String: Any] = ["id": cid, "name": name ?? cid, "elements": els]
        if !anims.isEmpty { c["animations"] = anims }
        if !params.isEmpty { c["params"] = params }
        if let description { c["description"] = description }
        var list = components.filter { $0["id"] as? String != cid }
        list.append(c)
        json["components"] = list
        try save()
    }

    /// One line per kit (for the MCP and the CLI).
    static func summary() -> String {
        let kits = list()
        guard !kits.isEmpty else { return "no kits in \(root.path)" }
        return kits.map { k in
            let comps = k.components.map { c -> String in
                let ps = (c["params"] as? [String: Any])?.keys.sorted() ?? []
                return (c["id"] as? String ?? "?") + (ps.isEmpty ? "" : "{\(ps.joined(separator: ","))}")
            }
            return "\(k.id)\(k.extends.isEmpty ? "" : " (extends \(k.extends.joined(separator: ", ")))"): \(k.name) · \(k.assets.count) sprites · components: \(comps.joined(separator: " "))"
        }.joined(separator: "\n")
    }
}
