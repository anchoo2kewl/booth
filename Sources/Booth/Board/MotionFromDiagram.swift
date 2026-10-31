import CoreGraphics
import Foundation

/// Turns a diagram plus Booth's lines (and the director's shots) into a `.boothmotion` scene: every shape, connector
/// and label becomes an editable element (shape / path / text, labels as children of their shapes), reveals and
/// highlights become presets, the shot list becomes camera shots, and the lines become beats.
enum MotionFromDiagram {
    static func scene(diagram d: Diagram, lines: [ScriptLine], shots: [Shot], document doc: BoardDocument, duration: Double) -> [String: Any] {
        let theme = DiagramTheme.named(doc.theme)
        let size = doc.outputSize
        let W = Double(size.width), H = Double(size.height)
        let ink = theme.ink ?? "#1F2A24"

        // Elements, in drawing order (z follows it).
        var elements: [[String: Any]] = []
        for (z, e) in d.drawable.enumerated() {
            let b = e.bounds
            let stroke = theme.stroke(e.strokeColor)
            let sw = e.strokeWidth ?? 2
            let dash: [Double]? = e.strokeStyle == "dashed" ? [sw * 4, sw * 3] : e.strokeStyle == "dotted" ? [sw * 0.5, sw * 2.5] : nil
            var props: [String: Any] = ["x": r2(b.minX), "y": r2(b.minY), "w": r2(b.width), "h": r2(b.height), "z": z]
            if let o = e.opacity, o < 100 { props["opacity"] = o / 100 }
            var el: [String: Any] = ["id": e.id, "layer": "world"]
            if let n = e.name { el["name"] = n }
            switch e.type {
            case "rect", "ellipse":
                el["type"] = "shape"
                props["shape"] = e.type == "ellipse" ? "ellipse" : "rect"
                props["fill"] = theme.fill(e.fillColor) ?? "transparent"
                props["stroke"] = stroke
                props["strokeWidth"] = sw
                if e.type == "rect", e.roundness == "round" { props["radius"] = r2(min(b.width, b.height) * 0.15) }
                if let dash { props["dash"] = dash }
            case "diamond":
                el["type"] = "path"
                props["d"] = "M \(r2(b.width / 2)) 0 L \(r2(b.width)) \(r2(b.height / 2)) L \(r2(b.width / 2)) \(r2(b.height)) L 0 \(r2(b.height / 2)) Z"
                props["stroke"] = stroke
                props["strokeWidth"] = sw
                // Requested of the format: `fill` on paths. Until then a diamond is an outline.
                props["fill"] = theme.fill(e.fillColor) ?? "transparent"
                if let dash { props["dash"] = dash }
            case "line", "arrow", "pencil":
                el["type"] = "path"
                let pts = e.type == "pencil" ? (e.pts ?? []).map(\.cg) : e.path
                props["d"] = pathData(pts, origin: b.origin)
                props["stroke"] = stroke
                props["strokeWidth"] = sw
                props["cap"] = "round"
                if e.type == "arrow" { props["arrow"] = true }
                if let dash { props["dash"] = dash }
            case "text":
                el["type"] = "text"
                props["text"] = e.text ?? ""
                props["font"] = "sans"
                props["size"] = e.fontSize ?? 16
                props["color"] = theme.text(e.strokeColor)
                props["align"] = e.textAlign ?? "left"
                props["lineHeight"] = r2((e.fontSize ?? 16) * 1.3)
            case "image":
                el["type"] = "image"
                props["src"] = e.src ?? ""
            default:
                continue
            }
            el["props"] = props
            elements.append(el)
            // A shape's or connector's label: a text child, so it moves and fades with its parent.
            if e.type != "text", let label = e.label {
                let fs = e.fontSize ?? 16, lines = label.components(separatedBy: "\n").count
                let lh = fs * 1.3
                var lp: [String: Any] = ["text": label, "font": "sans", "size": fs, "weight": 600, "color": e.isConnector ? stroke : ink,
                                         "align": "center", "lineHeight": r2(lh), "z": 1]
                if e.isConnector, let mid = DiagramGeometry.point(along: e.path, at: 0.5) {
                    lp["x"] = r2(mid.x - b.minX - 90); lp["w"] = 180; lp["y"] = r2(mid.y - b.minY - lh * Double(lines) - 4)
                } else {
                    lp["x"] = 0; lp["w"] = r2(b.width); lp["y"] = r2((b.height - lh * Double(lines)) / 2)
                }
                elements.append(["id": "\(e.id)-label", "type": "text", "parent": e.id, "props": lp])
            }
        }

        // Animations from the shots' actions.
        var anims: [[String: Any]] = []
        let connectors = Set(d.drawable.filter(\.isConnector).map(\.id))
        let top = d.drawable.map(\.id)
        var n = 0
        func add(_ target: String, _ preset: String, _ start: Double, _ dur: Double, _ params: [String: Any] = [:], ease: String? = nil) {
            n += 1
            var a: [String: Any] = ["id": "a\(n)-\(target)", "target": target, "preset": preset, "start": r2(start), "duration": r2(dur)]
            if !params.isEmpty { a["params"] = params }
            if let ease { a["ease"] = ease }
            anims.append(a)
        }
        for s in shots {
            for a in s.actions {
                let start = s.start + a.at
                for id in a.ids where d.element(id) != nil {
                    switch a.kind {
                    case .reveal: add(id, "pop-in", start, a.duration ?? 0.6, ["from": 0.86])
                    case .draw:
                        if connectors.contains(id) {
                            add(id, "draw-on", start, a.duration ?? 0.8, [:], ease: "power2.inOut")
                            if d.element(id)?.label != nil { add("\(id)-label", "fade-in", start + (a.duration ?? 0.8) * 0.7, 0.4) }
                        } else {
                            add(id, "pop-in", start, a.duration ?? 0.9, ["from": 0.96])
                        }
                    case .highlight:
                        add(id, "pulse", start, a.duration ?? 1.6, a.color.map { ["color": $0] } ?? ["color": theme.accent])
                        add(id, "bump", start, 0.5)
                    case .pulse: add(id, "pulse", start, a.duration ?? 2.4, a.color.map { ["color": $0] } ?? [:])
                    case .flow:
                        let len = max(DiagramGeometry.length(d.element(id)?.path ?? []), 1)
                        add(id, "flow", start, a.duration ?? 3, ["count": max(1, min(4, Int(len / 240))), "speed": r2((a.speed ?? 240) / len), "radius": 6,
                                                                 "color": a.color ?? theme.accent])
                    case .emphasis: add(id, "bump", start, a.duration ?? 0.7)
                    case .hide: add(id, "fade-out", start, a.duration ?? 0.5)
                    case .swap:
                        add(id, "fade-out", start, a.duration ?? 0.8)
                    case .dim: break
                    }
                }
                if a.kind == .swap, let to = a.to, d.element(to) != nil { add(to, "fade-in", start, a.duration ?? 0.8) }
                if a.kind == .dim {
                    // Everything else fades back, then returns.
                    let keep = Set(a.ids)
                    let end = start + (a.duration ?? 2)
                    for id in top where !keep.contains(id) {
                        n += 1
                        anims.append(["id": "a\(n)-dim-\(id)", "target": id, "tracks": [
                            "opacity": [[r2(start), 1], [r2(start + 0.45), 0.28, "power2.out"], [r2(max(start + 0.5, end - 0.5)), 0.28], [r2(end), 1, "power2.inOut"]],
                        ]])
                    }
                }
            }
        }

        // Camera: each shot's move, then a slow creep in until the next one.
        let frames = CameraFraming(diagram: d, size: size, padding: doc.padding)
        var camShots: [[String: Any]] = []
        var initial = frames.state(for: shots.first ?? Shot(id: "x", start: 0, end: 1, target: .everything))
        if let f = shots.first {
            if f.move == .push { initial.zoom /= 1.35 }
            if f.move == .pull { initial.zoom *= 1.4 }
        }
        for (i, s) in shots.enumerated() {
            let st = frames.state(for: s)
            let md = s.move == .cut ? 0.0 : min(s.moveDuration ?? s.move.defaultDuration, (s.end - s.start) * 0.7)
            let ease: String = switch s.move {
            case .push: "back.out(1.15)"
            case .pull: "power3.inOut"
            case .whip: "expo.inOut"
            case .cut: "none"
            default: "power2.inOut"
            }
            var to: [String: Any] = ["cx": r2(st.cx), "cy": r2(st.cy), "zoom": r3(st.zoom), "tiltY": 0, "roll": 0]
            if s.move == .orbit { to["tiltY"] = (s.tilt ?? 0.07) * 180 / .pi }
            if s.move == .track, let path = s.target.ids?.compactMap({ d.element($0) }).first(where: \.isConnector)?.path, path.count > 1 {
                // Travel along the connector: a few waypoints, then settle on the framing.
                let legs = 3
                let travel = (s.end - s.start) * 0.6
                for k in 1...legs {
                    guard let p = DiagramGeometry.point(along: path, at: Double(k) / Double(legs)) else { continue }
                    camShots.append(["id": "\(s.id)-t\(k)", "start": r2(s.start + travel * Double(k - 1) / Double(legs)), "duration": r2(travel / Double(legs)),
                                     "move": "track", "ease": k == 1 ? "power2.in" : k == legs ? "power2.out" : "none",
                                     "to": ["cx": r2(p.x), "cy": r2(p.y), "zoom": r3(st.zoom)]])
                }
                camShots.append(["id": s.id, "start": r2(s.start + travel), "duration": r2((s.end - s.start) * 0.25), "move": "track", "ease": "power2.inOut", "to": to])
                continue
            }
            camShots.append(["id": s.id, "start": r2(s.start), "duration": r2(md), "move": moveLabel(s.move), "ease": ease, "to": to])
            // The creep: never quite still.
            let rest = s.end - s.start - md
            if rest > 0.4 {
                var drift: [String: Any] = ["zoom": r3(st.zoom * (1 + doc.drift))]
                if s.move == .orbit { drift["tiltY"] = 0 }
                camShots.append(["id": "\(s.id)-drift", "start": r2(s.start + md), "duration": r2(rest), "move": "drift", "ease": "sine.inOut", "to": drift])
            }
            _ = i
        }

        let beats: [[String: Any]] = lines.map { l in
            ["id": "b\(l.n)", "start": r2(l.start), "finish": r2(l.finish), "line": l.n, "label": String(l.text.prefix(40)), "vo": l.text]
        }
        let paper = theme.background
        return [
            "format": "boothmotion", "version": 1,
            "meta": ["title": d.title, "notes": "Made by Booth from a diagram\(doc.source?.id.map { " (go-draw \($0))" } ?? "")."],
            "canvas": ["width": W, "height": H, "fps": doc.fps, "duration": r2(duration)],
            "theme": [
                "colors": ["paper": paper, "ink": ink, "accent": theme.accent, "rust": "#B4532A"],
                "fonts": ["sans": ["family": "SF Pro Display", "weight": "400 700"]],
                "background": [
                    "color": "paper",
                    "grid": ["spacing": 24, "dot": 1.3, "color": theme.isDark ? "rgba(236,239,241,0.10)" : "rgba(31,42,36,0.13)", "fadeBelowZoom": 0.35],
                    "blobs": theme.glow.enumerated().map { i, c in
                        ["x": i == 0 ? W * 0.18 : W * 0.86, "y": i == 0 ? H * 0.22 : H * 0.78, "r": W * 0.42, "color": c, "parallax": 0.08, "drift": 24] as [String: Any]
                    },
                ],
            ],
            "assets": [String: Any](),
            "elements": elements,
            "animations": anims,
            "camera": [
                "initial": ["cx": r2(initial.cx), "cy": r2(initial.cy), "zoom": r3(initial.zoom)],
                "shots": camShots,
                "effects": [Any](),
                "motionBlur": ["enabled": doc.motionBlur, "strength": 0.32, "zoomStrength": 0.1, "max": 34],
            ],
            "beats": beats,
        ]
    }

    private static func moveLabel(_ m: CameraMove) -> String {
        switch m {
        case .push: "push-in"
        case .pull: "pull-back"
        case .whip: "whip"
        case .track: "track"
        case .orbit: "orbit"
        case .drift: "drift"
        case .cut: "cut"
        case .ease: "ease"
        }
    }

    static func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
    static func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    static func pathData(_ pts: [CGPoint], origin o: CGPoint) -> String {
        guard let f = pts.first else { return "" }
        return "M \(r2(f.x - o.x)) \(r2(f.y - o.y))" + pts.dropFirst().map { " L \(r2($0.x - o.x)) \(r2($0.y - o.y))" }.joined()
    }
}

/// Fits a shot's target into the frame: the camera state (centre and zoom) the player uses.
struct CameraFraming {
    let diagram: Diagram
    let size: CGSize
    let padding: Double
    let all: CGRect
    let maxZoom: Double

    init(diagram: Diagram, size: CGSize, padding: Double) {
        self.diagram = diagram
        self.size = size
        self.padding = padding
        all = diagram.bounds
        // Don't zoom in so far that a typical label is enormous (about 3.4× its size at 1080p).
        let fonts = diagram.drawable.compactMap { $0.label != nil ? ($0.fontSize ?? 16) : nil }.sorted()
        let typical = fonts.isEmpty ? 16 : fonts[fonts.count / 2]
        maxZoom = Double(size.width) / 1920 * min(1920 / max(320, 1920 * typical / 54), 4)
    }

    func rect(for s: Shot) -> CGRect {
        if s.target.all == true { return all }
        if let f = s.target.frame, let fr = diagram.frames.first(where: { $0.name == f || $0.id == f }) { return fr.bounds }
        if let rc = s.target.rect, rc.count == 4 { return CGRect(x: rc[0], y: rc[1], width: rc[2], height: rc[3]) }
        if let ids = s.target.ids, let r = BoardDirector.rect(ids, in: diagram) { return r }
        return all
    }

    func state(for s: Shot) -> (cx: Double, cy: Double, zoom: Double) {
        let r = rect(for: s)
        let framed = s.target.frame != nil && s.target.ids == nil
        let pad = framed ? 0 : (s.padding ?? padding)
        let W = Double(size.width), H = Double(size.height)
        var zoom = min(W / max(r.width * (1 + 2 * pad), 1), H / max(r.height * (1 + 2 * pad), 1))
        let allZoom = min(W / max(all.width * (1 + 2 * padding), 1), H / max(all.height * (1 + 2 * padding), 1))
        zoom = min(zoom, max(maxZoom, allZoom))
        if s.target.all != true { zoom = max(zoom, allZoom) }
        return (r.midX, r.midY, zoom)
    }

    /// Whether the target is fully inside the frame with `margin` at this camera state.
    func contains(_ s: Shot, at st: (cx: Double, cy: Double, zoom: Double), margin: Double = 0.02) -> Bool {
        let W = Double(size.width) / st.zoom, H = Double(size.height) / st.zoom
        let view = CGRect(x: st.cx - W / 2, y: st.cy - H / 2, width: W, height: H).insetBy(dx: W * margin, dy: H * margin)
        return view.contains(rect(for: s).insetBy(dx: 1, dy: 1))
    }
}

enum DiagramGeometry {
    static func length(_ p: [CGPoint]) -> Double {
        zip(p, p.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    static func point(along p: [CGPoint], at u: Double) -> CGPoint? {
        guard let first = p.first else { return nil }
        let total = length(p)
        guard total > 0 else { return first }
        var target = min(max(u, 0), 1) * total
        for (a, b) in zip(p, p.dropFirst()) {
            let seg = hypot(b.x - a.x, b.y - a.y)
            if target <= seg { let t = target / max(seg, 1e-9); return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
            target -= seg
        }
        return p.last
    }
}
