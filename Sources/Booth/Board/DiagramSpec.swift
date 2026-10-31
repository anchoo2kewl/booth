import CoreGraphics
import Foundation

/// A compact way to write a diagram (what Claude writes over MCP, a few hundred bytes), expanded into full go-draw
/// elements with a consistent style and layout:
///
///     {"title": "Request path",
///      "nodes":  [{"id": "user", "label": "User", "kind": "user", "at": [0, 1]}, …],
///      "links":  [{"from": "user", "to": "web", "label": "HTTPS"}],
///      "groups": [{"label": "Your cloud", "nodes": ["api", "db"]}],
///      "frames": [{"name": "Shot 1", "nodes": ["user", "web"]}]}
///
/// `at` is [column, row] on a 300 × 190 grid (nodes without one are laid out along the flow). Kinds: user, client,
/// service, gateway, db, agent, model, check, tool, log, queue, external, note.
struct DiagramSpec: Codable {
    struct Node: Codable {
        var id: String
        var label: String?
        var kind: String?
        var at: [Double]?
        var w: Double?
        var h: Double?
    }
    struct Link: Codable {
        var id: String?
        var from: String
        var to: String
        var label: String?
        var dashed: Bool?
    }
    struct Group: Codable {
        var id: String?
        var label: String?
        var nodes: [String]
    }
    struct Frame: Codable {
        var name: String
        var nodes: [String]
    }

    var title: String?
    var nodes: [Node]
    var links: [Link]?
    var groups: [Group]?
    var frames: [Frame]?

    static let cell = CGSize(width: 300, height: 190)

    // The go-draw dark-mode-safe palette (stroke, fill).
    private static let palette: [String: (String, String)] = [
        "blue": ("#60a5fa", "#dbeafe"), "green": ("#34d399", "#ecfdf5"), "violet": ("#a78bfa", "#ede9fe"),
        "red": ("#f87171", "#fee2e2"), "gray": ("#9ca3af", "#f3f4f6"), "amber": ("#f59e0b", "#fef3c7"), "pink": ("#f472b6", "#fce7f3"),
    ]

    private static func style(_ kind: String?) -> (shape: String, color: String, size: CGSize, dashed: Bool, round: Bool) {
        switch kind ?? "service" {
        case "user": ("ellipse", "blue", CGSize(width: 170, height: 84), false, true)
        case "client", "app", "web": ("rect", "blue", CGSize(width: 200, height: 84), false, true)
        case "gateway", "api": ("rect", "blue", CGSize(width: 200, height: 84), false, true)
        case "db", "store", "database": ("rect", "green", CGSize(width: 200, height: 84), false, false)
        case "agent", "model": ("rect", "amber", CGSize(width: 200, height: 84), false, true)
        case "check", "shield", "policy", "gate": ("diamond", "red", CGSize(width: 200, height: 112), false, true)
        case "tool": ("rect", "gray", CGSize(width: 190, height: 80), false, true)
        case "log", "audit": ("rect", "gray", CGSize(width: 200, height: 84), true, true)
        case "queue": ("rect", "pink", CGSize(width: 200, height: 84), false, true)
        case "external": ("ellipse", "gray", CGSize(width: 180, height: 84), true, true)
        case "note": ("text", "gray", CGSize(width: 220, height: 44), false, false)
        default: ("rect", "violet", CGSize(width: 200, height: 84), false, true)
        }
    }

    static func decode(_ data: Data) throws -> DiagramSpec { try JSONDecoder().decode(DiagramSpec.self, from: data) }

    /// Positions for nodes without `at`: along the links (sources first), four to a row.
    private func layout() -> [String: CGPoint] {
        var pos: [String: CGPoint] = [:]
        for n in nodes { if let a = n.at, a.count == 2 { pos[n.id] = CGPoint(x: a[0] * Self.cell.width, y: a[1] * Self.cell.height) } }
        let free = nodes.filter { pos[$0.id] == nil }.map(\.id)
        guard !free.isEmpty else { return pos }
        var indeg = Dictionary(uniqueKeysWithValues: free.map { ($0, 0) })
        for l in links ?? [] where indeg[l.to] != nil && free.contains(l.from) { indeg[l.to]! += 1 }
        var order: [String] = []
        var ready = free.filter { indeg[$0] == 0 }
        var seen = Set<String>()
        while order.count < free.count {
            if ready.isEmpty { ready = [free.first { !seen.contains($0) }!] }
            let n = ready.removeFirst()
            guard seen.insert(n).inserted else { continue }
            order.append(n)
            for l in links ?? [] where l.from == n && indeg[l.to] != nil {
                indeg[l.to]! -= 1
                if indeg[l.to] == 0 { ready.append(l.to) }
            }
        }
        let startRow = (pos.values.map(\.y).max().map { $0 / Self.cell.height + 1 }) ?? 0
        for (i, id) in order.enumerated() {
            pos[id] = CGPoint(x: Double(i % 4) * Self.cell.width, y: (startRow + Double(i / 4)) * Self.cell.height)
        }
        return pos
    }

    /// go-draw element dictionaries, ready for `GoDrawClient.save`.
    func elements() -> [[String: Any]] {
        let pos = layout()
        var out: [[String: Any]] = []
        var boxes: [String: (CGRect, String)] = [:]
        func base(_ id: String, _ type: String, stroke: String, fill: String, dashed: Bool = false) -> [String: Any] {
            ["id": id, "type": type, "strokeColor": stroke, "fillColor": fill, "fillStyle": "solid", "strokeWidth": 2,
             "strokeStyle": dashed ? "dashed" : "solid", "roughness": 0, "opacity": 100, "angle": 0]
        }
        for n in nodes {
            guard let c = pos[n.id] else { continue }
            let st = Self.style(n.kind)
            let size = CGSize(width: n.w ?? st.size.width, height: n.h ?? st.size.height)
            let r = CGRect(x: c.x - size.width / 2, y: c.y - size.height / 2, width: size.width, height: size.height)
            boxes[n.id] = (r, st.shape)
            let (stroke, fill) = Self.palette[st.color]!
            var e = base(n.id, st.shape, stroke: stroke, fill: st.shape == "text" ? "" : fill, dashed: st.dashed)
            e["x"] = r.minX; e["y"] = r.minY; e["w"] = r.width; e["h"] = r.height
            if st.shape == "rect" { e["roundness"] = st.round ? "round" : "sharp" }
            e["text"] = n.label ?? n.id
            e["fontSize"] = st.shape == "text" ? 14 : 16
            e["fontFamily"] = "sans-serif"
            e["textAlign"] = st.shape == "text" ? "left" : "center"
            if let k = n.kind { e["name"] = k }
            out.append(e)
        }
        // Groups go underneath: insert them first.
        var groupEls: [[String: Any]] = []
        for (i, g) in (groups ?? []).enumerated() {
            let rs = g.nodes.compactMap { boxes[$0]?.0 }
            guard let f = rs.first else { continue }
            let u = rs.dropFirst().reduce(f) { $0.union($1) }
            let r = CGRect(x: u.minX - 36, y: u.minY - 58, width: u.width + 72, height: u.height + 94)
            let id = g.id ?? "group-\(i + 1)"
            var e = base(id, "rect", stroke: "#9ca3af", fill: "", dashed: true)
            e["x"] = r.minX; e["y"] = r.minY; e["w"] = r.width; e["h"] = r.height; e["roundness"] = "round"
            groupEls.append(e)
            if let label = g.label {
                var t = base("\(id)-label", "text", stroke: "#9ca3af", fill: "")
                t["x"] = r.minX + 16; t["y"] = r.minY + 12; t["w"] = 320; t["h"] = 22
                t["text"] = label; t["fontSize"] = 14; t["fontFamily"] = "sans-serif"; t["textAlign"] = "left"
                groupEls.append(t)
            }
        }
        for (i, l) in (links ?? []).enumerated() {
            guard let a = boxes[l.from], let b = boxes[l.to] else { continue }
            let p = Self.edge(from: a.0, shape: a.1, to: b.0, gap: 8), q = Self.edge(from: b.0, shape: b.1, to: a.0, gap: 8)
            var e = base(l.id ?? "link-\(i + 1)", "arrow", stroke: "#9ca3af", fill: "", dashed: l.dashed ?? false)
            e["x"] = p.x; e["y"] = p.y; e["x2"] = q.x; e["y2"] = q.y
            if let t = l.label { e["text"] = t; e["fontSize"] = 13; e["fontFamily"] = "sans-serif" }
            out.append(e)
        }
        for (i, f) in (frames ?? []).enumerated() {
            let rs = f.nodes.compactMap { boxes[$0]?.0 }
            guard let first = rs.first else { continue }
            let u = rs.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -60, dy: -60)
            out.append(["id": "frame-\(i + 1)", "type": "frame", "name": f.name, "x": u.minX, "y": u.minY, "w": u.width, "h": u.height,
                        "strokeColor": "#8b5cf6", "fillColor": "transparent", "opacity": 100, "angle": 0])
        }
        return groupEls + out
    }

    /// Where the line from `a`'s centre towards `b`'s centre leaves `a`'s box (plus a small gap).
    static func edge(from a: CGRect, shape: String = "rect", to b: CGRect, gap: Double) -> CGPoint {
        let c = CGPoint(x: a.midX, y: a.midY), d = CGPoint(x: b.midX - a.midX, y: b.midY - a.midY)
        let len = max(hypot(d.x, d.y), 1e-6)
        let ux = d.x / len, uy = d.y / len
        let hw = a.width / 2, hh = a.height / 2
        var t: Double
        switch shape {
        case "ellipse": t = 1 / max(sqrt(pow(ux / hw, 2) + pow(uy / hh, 2)), 1e-9)
        case "diamond": t = 1 / max(abs(ux) / hw + abs(uy) / hh, 1e-9)
        default:
            let tx = ux == 0 ? Double.infinity : hw / abs(ux)
            let ty = uy == 0 ? Double.infinity : hh / abs(uy)
            t = min(tx, ty)
        }
        t += gap
        return CGPoint(x: c.x + ux * t, y: c.y + uy * t)
    }

    /// The expanded diagram, without a server round trip (local fixtures, previews).
    func diagram() throws -> Diagram {
        let data = try JSONSerialization.data(withJSONObject: ["elements": elements()])
        return try Diagram.decode(data, title: title ?? "")
    }
}
