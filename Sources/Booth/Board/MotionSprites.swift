import Foundation

/// go-draw drawings as sprites in a motion document. A sprite's SVG is exported from go-draw into the bundle
/// (`assets/sprites/godraw-<id>.svg`), and its asset entry is the manifest: `source {tool: "go-draw", id, revision,
/// url, title}`, where `revision` is the drawing's `updated_at` when it was exported. Refresh re-exports any sprite
/// whose drawing has changed since. The editor, the MCP `motion` tool and the CLI share these.
enum MotionSprites {
    struct Imported {
        var asset: String
        /// The SVG's size, padding included.
        var width: Double
        var height: Double
        var pad: Double
        var title: String
        var revision: String?
        var contentWidth: Double { max(1, width - 2 * pad) }
        var contentHeight: Double { max(1, height - 2 * pad) }
    }

    static func assetID(_ drawing: String) -> String { "godraw-\(drawing)" }

    /// The drawing's title and revision.
    static func info(_ id: String, client: GoDrawClient) async throws -> (title: String, revision: String?) {
        let (d, rev, _) = try await client.fetch(id)
        return (d.title, rev)
    }

    /// Export a drawing's SVG into the bundle and record it in the scene's assets (not saved).
    /// `asset` and `file` keep an existing asset's names on refresh.
    static func importDrawing(_ ref: String, into doc: inout MotionDocument, client: GoDrawClient = .shared,
                              asset: String? = nil, file: String? = nil) async throws -> Imported {
        let id = GoDrawClient.id(from: ref)
        let (title, revision) = try await info(id, client: client)
        let svg = try await client.exportSVG(id, revision: revision)
        let file = file ?? "assets/sprites/godraw-\(id).svg"
        try FileManager.default.createDirectory(at: doc.url.appendingPathComponent("assets/sprites"), withIntermediateDirectories: true)
        try svg.write(to: doc.url.appendingPathComponent(file), options: .atomic)
        let (w, h) = size(svg)
        let asset = asset ?? assetID(id)
        var assets = doc.scene["assets"] as? [String: Any] ?? [:]
        assets[asset] = ["type": "svg", "src": file, "width": w, "height": h, "pad": 20,
                         "source": ["tool": "go-draw", "id": id, "revision": revision ?? "", "url": client.viewURL(id).absoluteString, "title": title]]
        doc.scene["assets"] = assets
        return Imported(asset: asset, width: w, height: h, pad: 20, title: title, revision: revision)
    }

    /// An SVG's width and height attributes.
    static func size(_ svg: Data) -> (Double, Double) {
        let head = String(decoding: svg.prefix(600), as: UTF8.self)
        func attr(_ n: String) -> Double? {
            guard let r = head.range(of: "\(n)=\"([0-9.]+)\"", options: .regularExpression) else { return nil }
            return Double(head[r].split(separator: "\"")[1])
        }
        return (attr("width") ?? 400, attr("height") ?? 300)
    }

    /// A sprite element for an imported drawing. `o` may give id, x, y, w (or h; the other keeps the aspect),
    /// layer (default screen), parent, z, name. Without a box it is centred at up to 40% of the canvas.
    static func element(_ imp: Imported, _ o: [String: Any], doc: MotionDocument) -> [String: Any] {
        let cw = imp.contentWidth, ch = imp.contentHeight
        var w = num(o["w"]), h = num(o["h"])
        if w == nil, h == nil { let k = min(doc.width * 0.4 / cw, doc.height * 0.4 / ch, 1); w = cw * k; h = ch * k }
        else if let ww = w, h == nil { h = ww * ch / cw }
        else if let hh = h, w == nil { w = hh * cw / ch }
        let x = num(o["x"]) ?? (doc.width - w!) / 2, y = num(o["y"]) ?? (doc.height - h!) / 2
        var props: [String: Any] = ["x": round1(x), "y": round1(y), "w": round1(w!), "h": round1(h!), "asset": imp.asset, "z": num(o["z"]) ?? 30]
        if let r = num(o["rotation"]) { props["rotation"] = r }
        if let op = num(o["opacity"]) { props["opacity"] = op }
        var e: [String: Any] = ["id": o["id"] as? String ?? "sprite-\(imp.asset.dropFirst(7))", "type": "sprite", "name": o["name"] as? String ?? imp.title,
                                "layer": o["layer"] as? String ?? "screen", "props": props]
        if let p = o["parent"] as? String { e["parent"] = p }
        return e
    }

    /// Ops with `sprite_from_drawing{drawing, id?, x?, y?, w?, h?, layer?, start?, preset?}` and
    /// `sprite_create{spec | elements, title?, …same placement}` expanded into plain ops (add, plus animate when
    /// `start` is given). Assets are exported into the bundle as a side effect.
    static func expand(_ ops: [[String: Any]], doc: inout MotionDocument, client: GoDrawClient = .shared) async throws -> (ops: [[String: Any]], notes: [String]) {
        var out: [[String: Any]] = [], notes: [String] = []
        for op in ops {
            let kind = op["op"] as? String ?? ""
            guard kind == "sprite_from_drawing" || kind == "sprite_create" else { out.append(op); continue }
            var ref = op["drawing"] as? String ?? op["id_drawing"] as? String ?? ""
            if kind == "sprite_create" {
                let spec = op["spec"] as? [String: Any] ?? op
                let title = op["title"] as? String ?? spec["title"] as? String ?? "\(doc.url.deletingPathExtension().lastPathComponent) · \(op["id"] as? String ?? "sprite")"
                ref = try await create(spec, title: title, client: client)
                notes.append("drew \(ref)")
            }
            guard !ref.isEmpty else { throw MotionDocument.MotionError.bad("\(kind) needs drawing (id or URL)") }
            let imp = try await importDrawing(ref, into: &doc, client: client)
            let e = element(imp, op, doc: doc)
            out.append(["op": "add", "element": e])
            if let s = num(op["start"]) {
                out.append(["op": "animate", "animation": ["target": e["id"]!, "preset": op["preset"] as? String ?? "pop-in", "start": s,
                                                           "duration": num(op["duration"]) ?? 0.7]])
            }
        }
        return (out, notes)
    }

    /// Re-export every go-draw sprite whose drawing changed since it was imported. Elements keep their width;
    /// their height follows the drawing's new aspect. Returns the drawings refreshed (and those that failed).
    static func refresh(_ doc: inout MotionDocument, client: GoDrawClient = .shared, force: Bool = false) async -> (refreshed: [String], failed: [String]) {
        var refreshed: [String] = [], failed: [String] = []
        let assets = doc.scene["assets"] as? [String: Any] ?? [:]
        for (aid, v) in assets.sorted(by: { $0.key < $1.key }) {
            guard let a = v as? [String: Any], let src = a["source"] as? [String: Any], src["tool"] as? String == "go-draw",
                  let id = src["id"] as? String else { continue }
            do {
                let (_, rev) = try await info(id, client: client)
                guard force || rev != src["revision"] as? String else { continue }
                let oldAspect = max(1, (num(a["width"]) ?? 1) - 2 * (num(a["pad"]) ?? 20)) / max(1, (num(a["height"]) ?? 1) - 2 * (num(a["pad"]) ?? 20))
                let imp = try await importDrawing(id, into: &doc, client: client, asset: aid, file: a["src"] as? String)
                let newAspect = imp.contentWidth / imp.contentHeight
                if abs(newAspect - oldAspect) > 0.005, var els = doc.scene["elements"] as? [[String: Any]] {
                    for i in els.indices {
                        guard var p = els[i]["props"] as? [String: Any], p["asset"] as? String == aid, let w = num(p["w"]) else { continue }
                        p["h"] = round1(w / newAspect)
                        els[i]["props"] = p
                    }
                    doc.scene["elements"] = els
                }
                refreshed.append(id)
            } catch {
                failed.append("\(id): \(error.localizedDescription)")
            }
        }
        return (refreshed, failed)
    }

    // MARK: Drawing from a compact spec

    /// A new go-draw drawing from a compact spec; returns its id. The spec is either a diagram (`nodes`, `links`,
    /// `groups`: see DiagramSpec) or `elements` in shorthand:
    ///
    ///     {"t": "rect", "x": 0, "y": 0, "w": 220, "h": 90, "text": "Agent", "color": "blue", "r": 14, "dashed": true}
    ///     {"t": "ellipse" | "diamond", …same}            {"t": "text", "x", "y", "w", "text", "fs": 18, "color"}
    ///     {"t": "arrow" | "line", "x", "y", "x2", "y2"} or {"pts": [[x, y], …]}
    ///     {"t": "poly", "pts": [[x, y], …], "color", "fill"}   a filled polygon
    ///     {"t": "path", "x", "y", "w", "h", "d": "M0 0 L40 0 …", "vw", "vh"}   filled SVG path data in a box
    ///
    /// `color` is a palette name (blue, green, violet, red, gray, amber, pink) or a stroke colour; `fill`
    /// overrides the fill ("none" for none). `r` is the corner radius in px; `fs` the font size.
    static func create(_ spec: [String: Any], title: String, client: GoDrawClient = .shared) async throws -> String {
        let elements: [[String: Any]]
        if spec["nodes"] != nil {
            elements = try DiagramSpec.decode(JSONSerialization.data(withJSONObject: spec)).elements()
        } else {
            elements = try goDrawElements(spec["elements"] as? [[String: Any]] ?? [])
        }
        guard !elements.isEmpty else { throw MotionDocument.MotionError.bad("sprite_create needs spec {elements | nodes}") }
        let id = try await client.create(title: title)
        try await client.save(id, title: title, elements: elements)
        return id
    }

    static let palette: [String: (stroke: String, fill: String)] = [
        "blue": ("#60a5fa", "#dbeafe"), "green": ("#34d399", "#ecfdf5"), "violet": ("#a78bfa", "#ede9fe"),
        "red": ("#f87171", "#fee2e2"), "gray": ("#9ca3af", "#f3f4f6"), "amber": ("#f59e0b", "#fef3c7"), "pink": ("#f472b6", "#fce7f3"),
    ]

    static func goDrawElements(_ short: [[String: Any]]) throws -> [[String: Any]] {
        try short.enumerated().map { i, s in
            let t = s["t"] as? String ?? s["type"] as? String ?? "rect"
            let c = s["color"] as? String ?? "gray"
            let pal = palette[c] ?? (stroke: c, fill: "")
            var fill = s["fill"] as? String ?? pal.fill
            if fill == "none" { fill = "" }
            var e: [String: Any] = ["id": s["id"] as? String ?? "e\(i + 1)", "strokeColor": s["stroke"] as? String ?? pal.stroke,
                                    "fillColor": fill, "fillStyle": "solid", "strokeWidth": num(s["sw"]) ?? 2,
                                    "strokeStyle": (s["dashed"] as? Bool == true) ? "dashed" : "solid", "roughness": 0,
                                    "opacity": num(s["opacity"]) ?? 100, "angle": num(s["angle"]) ?? 0]
            func pts() throws -> [[String: Double]] {
                guard let p = s["pts"] as? [[Any]], p.count >= 2 else { throw MotionDocument.MotionError.bad("\(t) needs pts [[x, y], …]") }
                return p.map { ["x": num($0.first) ?? 0, "y": num($0.dropFirst().first) ?? 0] }
            }
            switch t {
            case "rect", "ellipse", "diamond", "text":
                e["type"] = t
                for k in ["x", "y", "w", "h"] { e[k] = num(s[k]) ?? (k == "w" ? 200 : k == "h" ? (t == "text" ? 24 : 80) : 0) }
                if let r = num(s["r"]) { e["cornerRadius"] = r; e["roundness"] = r > 0 ? "round" : "sharp" } else { e["roundness"] = t == "rect" ? "sharp" : "round" }
                if let text = s["text"] as? String { e["text"] = text; e["fontSize"] = num(s["fs"]) ?? 16; e["fontFamily"] = s["font"] as? String ?? "sans-serif"; e["textAlign"] = s["align"] as? String ?? "center" }
                if t == "text" { e["fillColor"] = ""; e["textAlign"] = s["align"] as? String ?? "left" }
            case "arrow", "line":
                e["type"] = t
                e["fillColor"] = ""
                if s["pts"] != nil { let p = try pts(); e["pts"] = p; e["x"] = p[0]["x"]; e["y"] = p[0]["y"]; e["x2"] = p.last!["x"]; e["y2"] = p.last!["y"] }
                else { for k in ["x", "y", "x2", "y2"] { e[k] = num(s[k]) ?? 0 } }
            case "poly", "polygon":
                e["type"] = "polygon"
                let p = try pts()
                e["pts"] = p
                e["x"] = p.map { $0["x"]! }.min()
                e["y"] = p.map { $0["y"]! }.min()
            case "path":
                guard let d = s["d"] as? String else { throw MotionDocument.MotionError.bad("path needs d") }
                e["type"] = "path"
                e["d"] = d
                for k in ["x", "y", "w", "h"] { e[k] = num(s[k]) ?? (k == "w" || k == "h" ? 100 : 0) }
                for k in ["vw", "vh"] { if let v = num(s[k]) { e[k] = v } }
            default:
                throw MotionDocument.MotionError.bad("unknown element t:'\(t)' (rect, ellipse, diamond, text, arrow, line, poly, path)")
            }
            return e
        }
    }

    private static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }
    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
}

extension GoDrawClient {
    /// The drawing as SVG on a transparent background (go-draw pads it by 20 px).
    /// `revision` goes into the URL so a cache in front of the server (Cloudflare keeps SVGs for hours) can't
    /// hand back an older drawing.
    func exportSVG(_ id: String, revision: String? = nil) async throws -> Data {
        var c = URLComponents(url: base.appendingPathComponent(id).appendingPathComponent("export.svg"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "bg", value: "transparent"), URLQueryItem(name: "v", value: revision ?? UUID().uuidString)]
        var r = URLRequest(url: c.url!, timeoutInterval: 30)
        r.setValue("Mozilla/5.0 (Macintosh) Booth", forHTTPHeaderField: "User-Agent")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw GoDrawError.http(code, "export.svg") }
        return data
    }
}
