import CoreGraphics
import Foundation

// A diagram as data: go-draw's element model (rect, diamond, ellipse, line, arrow, pencil, text, image and the
// camera "frame"), read leniently so any drawing renders. Board turns one into a video by pointing a camera at it;
// anything that wants to reason about a drawing (auto-direction, the MCP outline) uses the graph helpers here.

struct DiagramPoint: Codable, Hashable {
    var x: Double
    var y: Double
    var cg: CGPoint { CGPoint(x: x, y: y) }
}

struct DiagramElement: Codable, Hashable, Identifiable {
    var id: String
    var type: String
    var x: Double = 0
    var y: Double = 0
    var x2: Double?
    var y2: Double?
    var w: Double?
    var h: Double?
    var pts: [DiagramPoint]?
    var cp: DiagramPoint?
    var strokeColor: String?
    var fillColor: String?
    var fillStyle: String?
    var strokeWidth: Double?
    var strokeStyle: String?
    var roughness: Double?
    var roundness: String?
    var opacity: Double?
    var angle: Double?
    var text: String?
    var fontSize: Double?
    var fontFamily: String?
    var textAlign: String?
    var src: String?
    var groupId: String?
    /// A frame's name, or any element's semantic name.
    var name: String?

    var isShape: Bool { ["rect", "diamond", "ellipse", "image", "text"].contains(type) }
    var isConnector: Bool { type == "arrow" || type == "line" }
    var label: String? {
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The polyline the connector follows, start to end (a curved one sampled along its quadratic Bézier).
    var path: [CGPoint] {
        if let pts, pts.count > 1 { return pts.map(\.cg) }
        let s = CGPoint(x: x, y: y), e = CGPoint(x: x2 ?? x, y: y2 ?? y)
        guard let cp else { return [s, e] }
        return (0...16).map { i in
            let t = Double(i) / 16, m = 1 - t
            return CGPoint(x: m * m * s.x + 2 * m * t * cp.x + t * t * e.x, y: m * m * s.y + 2 * m * t * cp.y + t * t * e.y)
        }
    }

    var bounds: CGRect {
        switch type {
        case "line", "arrow", "pencil":
            let p = type == "pencil" ? (pts ?? []).map(\.cg) : path + (cp.map { [$0.cg] } ?? [])
            guard let f = p.first else { return .zero }
            var r = CGRect(origin: f, size: .zero)
            for q in p.dropFirst() { r = r.union(CGRect(origin: q, size: .zero)) }
            return r
        default:
            let w = self.w ?? 0, h = self.h ?? 0
            return CGRect(x: min(x, x + w), y: min(y, y + h), width: abs(w), height: abs(h))
        }
    }

    var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
}

struct Diagram: Codable, Hashable {
    var title: String = ""
    var elements: [DiagramElement] = []

    var drawable: [DiagramElement] { elements.filter { $0.type != "frame" } }
    var frames: [DiagramElement] { elements.filter { $0.type == "frame" } }
    func element(_ id: String) -> DiagramElement? { elements.first { $0.id == id } }

    /// Every drawn element's bounds together (frames don't count).
    var bounds: CGRect {
        let rs = drawable.map(\.bounds).filter { !$0.isNull && ($0.width > 0 || $0.height > 0) }
        guard let f = rs.first else { return CGRect(x: 0, y: 0, width: 1920, height: 1080) }
        return rs.dropFirst().reduce(f) { $0.union($1) }
    }

    // MARK: Reading

    /// A go-draw scene (`{"elements": [...]}`), its /data response (`{"scene": {...}}`), or a bare element array.
    static func decode(_ data: Data, title: String = "") throws -> Diagram {
        let any = try JSONSerialization.jsonObject(with: data)
        var raw: [[String: Any]] = []
        var t = title
        if let arr = any as? [[String: Any]] { raw = arr }
        else if let o = any as? [String: Any] {
            if (o["type"] as? String) == "excalidraw" { return try fromExcalidraw(o, title: title) }
            if let s = o["scene"] as? [String: Any] { raw = s["elements"] as? [[String: Any]] ?? [] }
            else { raw = o["elements"] as? [[String: Any]] ?? [] }
            if t.isEmpty { t = o["title"] as? String ?? "" }
        }
        return Diagram(title: t, elements: raw.enumerated().compactMap { element(from: $1, index: $0) })
    }

    private static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d.isFinite ? d : nil }
        if let i = v as? Int { return Double(i) }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func point(_ v: Any?) -> DiagramPoint? {
        guard let o = v as? [String: Any], let x = num(o["x"]), let y = num(o["y"]) else { return nil }
        return DiagramPoint(x: x, y: y)
    }

    /// One go-draw element, leniently (unknown fields ignored, missing ones defaulted).
    static func element(from o: [String: Any], index: Int) -> DiagramElement? {
        guard let type = o["type"] as? String else { return nil }
        var e = DiagramElement(id: (o["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "el-\(index)", type: type == "rectangle" ? "rect" : type)
        e.x = num(o["x"]) ?? 0; e.y = num(o["y"]) ?? 0
        e.x2 = num(o["x2"]); e.y2 = num(o["y2"])
        e.w = num(o["w"]) ?? num(o["width"]); e.h = num(o["h"]) ?? num(o["height"])
        e.pts = (o["pts"] as? [Any])?.compactMap(point)
        e.cp = point(o["cp"])
        e.strokeColor = o["strokeColor"] as? String
        e.fillColor = (o["fillColor"] as? String) ?? (o["backgroundColor"] as? String)
        e.fillStyle = o["fillStyle"] as? String
        e.strokeWidth = num(o["strokeWidth"])
        e.strokeStyle = o["strokeStyle"] as? String
        e.roughness = num(o["roughness"])
        e.roundness = o["roundness"] as? String
        e.opacity = num(o["opacity"])
        e.angle = num(o["angle"])
        e.text = o["text"] as? String
        e.fontSize = num(o["fontSize"])
        e.fontFamily = o["fontFamily"] as? String
        e.textAlign = o["textAlign"] as? String
        e.src = o["src"] as? String
        e.groupId = o["groupId"] as? String
        e.name = o["name"] as? String
        return e
    }

    /// An Excalidraw file: rectangles, diamonds, ellipses, arrows and lines (points relative to x, y), free draw,
    /// text (a bound text element becomes its container's label) and frames.
    static func fromExcalidraw(_ o: [String: Any], title: String) throws -> Diagram {
        let raw = o["elements"] as? [[String: Any]] ?? []
        var labels: [String: String] = [:]
        for r in raw where (r["type"] as? String) == "text" && (r["isDeleted"] as? Bool) != true {
            if let c = r["containerId"] as? String, let t = r["text"] as? String { labels[c] = t }
        }
        var out: [DiagramElement] = []
        for (i, r) in raw.enumerated() where (r["isDeleted"] as? Bool) != true {
            guard let type = r["type"] as? String else { continue }
            if type == "text", r["containerId"] is String { continue }
            var e = DiagramElement(id: r["id"] as? String ?? "ex-\(i)", type: type)
            e.x = num(r["x"]) ?? 0; e.y = num(r["y"]) ?? 0
            e.w = num(r["width"]); e.h = num(r["height"])
            e.strokeColor = r["strokeColor"] as? String
            let bg = r["backgroundColor"] as? String
            e.fillColor = bg == "transparent" ? nil : bg
            e.fillStyle = r["fillStyle"] as? String
            e.strokeWidth = num(r["strokeWidth"])
            e.strokeStyle = r["strokeStyle"] as? String
            e.roughness = num(r["roughness"])
            e.roundness = r["roundness"] == nil || r["roundness"] is NSNull ? "sharp" : "round"
            e.opacity = num(r["opacity"])
            e.angle = num(r["angle"])
            e.fontSize = num(r["fontSize"])
            e.text = labels[e.id] ?? (r["text"] as? String)
            switch type {
            case "rectangle": e.type = "rect"
            case "diamond", "ellipse", "text", "image": break
            case "frame", "magicframe": e.type = "frame"; e.name = r["name"] as? String
            case "arrow", "line", "freedraw":
                let pts = (r["points"] as? [[Any]] ?? []).compactMap { p -> DiagramPoint? in
                    guard p.count >= 2, let px = num(p[0]), let py = num(p[1]) else { return nil }
                    return DiagramPoint(x: e.x + px, y: e.y + py)
                }
                e.type = type == "freedraw" ? "pencil" : type
                if type == "freedraw" { e.pts = pts }
                else if pts.count == 2 { e.x = pts[0].x; e.y = pts[0].y; e.x2 = pts[1].x; e.y2 = pts[1].y }
                else { e.pts = pts }
                e.w = nil; e.h = nil
            default: continue
            }
            out.append(e)
        }
        return Diagram(title: title, elements: out)
    }

    /// An SVG (or any image) as a single picture element: it renders and moves, but has no parts to reveal.
    static func fromImage(_ url: URL, size: CGSize) -> Diagram {
        Diagram(title: url.deletingPathExtension().lastPathComponent,
                elements: [DiagramElement(id: "image", type: "image", x: 0, y: 0, w: size.width, h: size.height, src: url.absoluteString)])
    }

    // MARK: Graph

    struct Link: Hashable {
        var id: String
        var from: String?
        var to: String?
        var label: String?
    }

    /// Each connector's ends resolved to the shape they touch (within `tolerance`), as go-draw's outline does.
    static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
        let t = l2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    func links(tolerance: Double = 24) -> [Link] {
        let shapes = drawable.filter(\.isShape)
        // The closest shape; among shapes the point is equally close to (e.g. inside a group box and next to a
        // node in it), the smallest, so an arrow joins the node rather than the box around it.
        func touch(_ p: CGPoint) -> String? {
            var best: (String, CGFloat, CGFloat)?
            for s in shapes where s.type != "text" {
                let b = s.bounds
                let dx = max(0, max(b.minX - p.x, p.x - b.maxX)), dy = max(0, max(b.minY - p.y, p.y - b.maxY))
                // Inside a box counts as touching it only near its edge.
                let inside = b.contains(p)
                var d = inside ? min(p.x - b.minX, b.maxX - p.x, p.y - b.minY, b.maxY - p.y) : hypot(dx, dy)
                // Diamonds and ellipses: how far from their own outline (an arrow leaving a diamond's slanted side
                // starts well inside its box).
                if s.type == "diamond" {
                    let v = [CGPoint(x: b.midX, y: b.minY), CGPoint(x: b.maxX, y: b.midY), CGPoint(x: b.midX, y: b.maxY), CGPoint(x: b.minX, y: b.midY)]
                    d = (0..<4).map { Self.distance(p, v[$0], v[($0 + 1) % 4]) }.min() ?? d
                } else if s.type == "ellipse", b.width > 0, b.height > 0 {
                    let r = hypot((p.x - b.midX) / (b.width / 2), (p.y - b.midY) / (b.height / 2))
                    d = abs(r - 1) * min(b.width, b.height) / 2
                }
                guard d <= tolerance else { continue }
                let area = b.width * b.height
                if let cur = best, (d.rounded() > cur.1.rounded() || (d.rounded() == cur.1.rounded() && area >= cur.2)) { continue }
                best = (s.id, d, area)
            }
            return best?.0
        }
        return drawable.filter(\.isConnector).map { c in
            let p = c.path
            return Link(id: c.id, from: p.first.flatMap(touch), to: p.last.flatMap(touch), label: c.label)
        }
    }

    /// Shapes in the order a viewer would meet them: along the arrows (sources first), ties and unlinked shapes in
    /// reading order (rows top to bottom, then left to right).
    func flowOrder() -> [String] {
        // Labelled shapes, not free text (titles, group captions) and not boxes drawn around other shapes.
        let candidates = drawable.filter { $0.isShape && $0.type != "text" && ($0.label != nil || $0.type == "image") }
        let shapes = candidates.filter { c in
            candidates.filter { $0.id != c.id && c.bounds.insetBy(dx: -2, dy: -2).contains($0.bounds) }.count < 2
        }
        let ids = Set(shapes.map(\.id))
        let rowHeight = max(40, (shapes.map { $0.bounds.height }.sorted().dropFirst(shapes.count / 2).first ?? 80))
        func reading(_ a: DiagramElement, _ b: DiagramElement) -> Bool {
            let ra = (a.bounds.minY / rowHeight).rounded(), rb = (b.bounds.minY / rowHeight).rounded()
            return ra != rb ? ra < rb : a.bounds.minX < b.bounds.minX
        }
        var indeg: [String: Int] = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) })
        var next: [String: [String]] = [:]
        for l in links() {
            guard let f = l.from, let t = l.to, f != t, ids.contains(f), ids.contains(t) else { continue }
            next[f, default: []].append(t)
            indeg[t, default: 0] += 1
        }
        let byID = Dictionary(uniqueKeysWithValues: shapes.map { ($0.id, $0) })
        var ready = shapes.filter { indeg[$0.id] == 0 }.sorted(by: reading).map(\.id)
        var out: [String] = []
        var seen = Set<String>()
        while !ready.isEmpty || out.count < shapes.count {
            if ready.isEmpty {
                // A cycle: break it at the earliest unseen shape in reading order.
                guard let s = shapes.filter({ !seen.contains($0.id) }).sorted(by: reading).first else { break }
                ready = [s.id]
            }
            let n = ready.removeFirst()
            guard seen.insert(n).inserted else { continue }
            out.append(n)
            for t in next[n] ?? [] {
                indeg[t, default: 1] -= 1
                if indeg[t] == 0 { ready.append(t) }
            }
            ready = ready.filter { !seen.contains($0) }.compactMap { byID[$0] }.sorted(by: reading).map(\.id)
        }
        return out
    }

    /// The shape nearest to `p` (for attaching unlabelled decorations to something that's revealed).
    func nearestShape(to p: CGPoint, among ids: [String]) -> String? {
        ids.compactMap { element($0) }.min { hypot($0.center.x - p.x, $0.center.y - p.y) < hypot($1.center.x - p.x, $1.center.y - p.y) }?.id
    }

    /// A token-cheap summary: one line per shape and link, boxes rounded.
    func outline() -> [String: Any] {
        func box(_ r: CGRect) -> [Int] { [Int(r.minX.rounded()), Int(r.minY.rounded()), Int(r.width.rounded()), Int(r.height.rounded())] }
        return [
            "title": title,
            "nodes": drawable.filter(\.isShape).map { e -> [String: Any] in
                var o: [String: Any] = ["id": e.id, "type": e.type, "box": box(e.bounds)]
                if let l = e.label { o["label"] = l }
                if let n = e.name { o["name"] = n }
                return o
            },
            "links": links().map { l -> [String: Any] in
                var o: [String: Any] = ["id": l.id]
                if let f = l.from { o["from"] = f }
                if let t = l.to { o["to"] = t }
                if let x = l.label { o["label"] = x }
                return o
            },
            "frames": frames.map { ["id": $0.id, "name": $0.name ?? $0.text ?? "", "box": box($0.bounds)] as [String: Any] },
            "bounds": box(bounds),
        ]
    }
}
