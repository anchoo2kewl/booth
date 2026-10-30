import CoreGraphics
import Foundation

// The moving parts of a polished Stage recording, worked out once per (recording, look, segments): where the screen
// sits and how far it's zoomed, where the camera is, and the cursor. Everything is a pure function of time.

/// How screen and camera share the frame over a span of time. Stored as clips on an effect track (role "layout").
struct LayoutSegment: Codable, Hashable, Identifiable {
    enum Layout: String, Codable, CaseIterable {
        /// Screen framed, camera in a corner bubble.
        case overlay
        /// The camera fills the frame.
        case cameraOnly
        /// No camera.
        case screenOnly
        /// Screen and camera next to each other (stacked on a vertical output).
        case sideBySide

        var title: String {
            switch self {
            case .overlay: "Camera overlay"
            case .cameraOnly: "Camera only"
            case .screenOnly: "Screen only"
            case .sideBySide: "Side by side"
            }
        }
    }

    var id: String
    var start: Double
    var end: Double
    var layout: Layout

    static let trackRole = "layout"

    var clip: Clip {
        Clip(id: id, start: start, end: end, label: layout.title, role: "layout", params: ["layout": .string(layout.rawValue)])
    }

    init(id: String = UUID().uuidString, start: Double, end: Double, layout: Layout) {
        self.id = id; self.start = start; self.end = end; self.layout = layout
    }

    init(clip c: Clip) {
        self.init(id: c.id, start: c.start, end: c.end,
                  layout: Layout(rawValue: c.params?["layout"]?.string ?? "") ?? .overlay)
    }
}

/// One frame's geometry, in output pixels with a top-left origin.
struct StageGeometry {
    /// Where the (possibly zoomed) screen is drawn.
    var screen: CGRect
    /// The un-zoomed screen frame for the current layout.
    var frame: CGRect
    /// When set, the screen is cut to this area (side by side: its own half), even when zoomed.
    var clip: CGRect?
    /// How far the screen is zoomed relative to its frame (1 = not zoomed).
    var zoom: Double
    var camera: CGRect
    var cameraOpacity: Double
    /// Camera corner radius as a fraction of its shorter side (0.5 = circle).
    var cameraRound: Double
}

final class StageScene: @unchecked Sendable {
    let doc: RecordingDocument
    let look: StageLook
    let zooms: [ZoomSegment]
    let layouts: [LayoutSegment]
    let output: CGSize
    let screenSize: CGSize
    let cursor: CursorTrack
    let framing: ZoomFraming
    let hasCamera: Bool

    init(doc: RecordingDocument, look: StageLook, zooms: [ZoomSegment], layouts: [LayoutSegment], output: CGSize? = nil) {
        self.doc = doc
        self.look = look
        self.zooms = zooms.filter(\.enabled).sorted { $0.start < $1.start }
        self.layouts = layouts.sorted { $0.start < $1.start }
        screenSize = doc.size
        self.output = output ?? look.outputSize(screen: doc.size)
        cursor = CursorTrack(events: doc.events, duration: doc.duration, settings: look.cursor)
        framing = ZoomFraming(segments: self.zooms, events: doc.events, screen: doc.size)
        hasCamera = doc.cameraURL != nil && !look.camera.hidden

        // The springs read targets from self, so they're made once every other property is set.
        let canvas = self.output
        let layoutTarget: (Double) -> LayoutTarget = { [unowned self] t in self.layoutTarget(at: t) }
        layoutSimStorage = SpringSimulation(config: .camera, dims: 6, end: doc.duration) { t in
            let l = layoutTarget(t)
            return SpringTarget(values: [l.camera.minX / canvas.width, l.camera.minY / canvas.height,
                                         l.camera.width / canvas.width, l.camera.height / canvas.height,
                                         l.cameraOpacity, l.cameraRound])
        }
        zoomSimStorage = SpringSimulation(config: look.zoom.spring, dims: 4, end: doc.duration) { [unowned self] t in
            let (r, instant) = self.zoomTarget(at: t)
            return SpringTarget(values: [r.minX / canvas.width, r.minY / canvas.height, r.width / canvas.width, r.height / canvas.height],
                                instant: instant)
        }
    }

    private var zoomSimStorage: SpringSimulation!
    private var layoutSimStorage: SpringSimulation!

    func geometry(at t: Double) -> StageGeometry {
        let W = output.width, H = output.height
        let z = zoomSimStorage.value(at: t)
        var screen = CGRect(x: z[0] * W, y: z[1] * H, width: z[2] * W, height: z[3] * H)
        let lt = layoutTarget(at: t)
        let frame = lt.screen
        // Each edge springs on its own, so mid-move a zoomed screen could expose its edge for a moment; keep it covering.
        if screen.width > frame.width + 0.5, screen.height > frame.height + 0.5 {
            let area = lt.cell.union(frame)
            screen.origin.x = Self.clamp(screen.minX, size: screen.width, frame: frame, area: area, horizontal: true)
            screen.origin.y = Self.clamp(screen.minY, size: screen.height, frame: frame, area: area, horizontal: false)
        }
        let l = layoutSimStorage.value(at: t)
        let zoom = frame.width > 0 ? Double(screen.width / frame.width) : 1
        var cam = CGRect(x: l[0] * W, y: l[1] * H, width: l[2] * W, height: l[3] * H)
        // The camera bubble steps aside a little while zoomed, shrinking toward its corner.
        if layout(at: t) == .overlay, look.camera.zoomedScale < 1 {
            let k = 1 - (1 - look.camera.zoomedScale) * min(max(zoom - 1, 0), 1)
            let a = anchorPoint(look.camera.anchor, in: cam)
            cam = CGRect(x: a.x + (cam.minX - a.x) * k, y: a.y + (cam.minY - a.y) * k, width: cam.width * k, height: cam.height * k)
        }
        return StageGeometry(screen: screen, frame: frame, clip: layout(at: t) == .sideBySide ? lt.cell : nil, zoom: zoom, camera: cam,
                             cameraOpacity: hasCamera ? min(max(l[4], 0), 1) : 0, cameraRound: min(max(l[5], 0), 0.5))
    }

    /// The zoom segment in effect at `t`, if any.
    func zoom(at t: Double) -> ZoomSegment? { zooms.last { $0.start <= t && t < $0.end } }

    func layout(at t: Double) -> LayoutSegment.Layout {
        if let s = layouts.last(where: { $0.start <= t && t < $0.end }) { return s.layout }
        return hasCamera ? .overlay : .screenOnly
    }

    // MARK: Targets

    private struct LayoutTarget {
        var screen: CGRect
        /// The area the screen may fill when zoomed: the padded output, or its half when side by side.
        var cell: CGRect
        var camera: CGRect
        var cameraOpacity: Double
        var cameraRound: Double
    }

    private var padding: CGFloat { CGFloat(look.padding) * min(output.width, output.height) }

    private func fit(_ size: CGSize, in area: CGRect) -> CGRect {
        let s = min(area.width / max(size.width, 1), area.height / max(size.height, 1))
        let w = size.width * s, h = size.height * s
        return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
    }

    private var bubbleRound: Double {
        switch look.camera.shape {
        case .circle: 0.5
        case .rounded: 0.18
        case .square: 0.04
        }
    }

    private func bubble() -> CGRect {
        let W = output.width, H = output.height
        let short = min(W, H)
        let w = CGFloat(look.camera.size) * short
        let h = look.camera.shape == .rounded ? w * 0.75 : w
        let m = max(0.03 * short, padding * 0.5)
        let x: CGFloat, y: CGFloat
        switch look.camera.anchor {
        case .topLeft, .left, .bottomLeft: x = m
        case .top, .bottom: x = (W - w) / 2
        case .topRight, .right, .bottomRight: x = W - m - w
        }
        switch look.camera.anchor {
        case .topLeft, .top, .topRight: y = m
        case .left, .right: y = (H - h) / 2
        case .bottomLeft, .bottom, .bottomRight: y = H - m - h
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func anchorPoint(_ a: StageLook.Anchor, in r: CGRect) -> CGPoint {
        switch a {
        case .topLeft: CGPoint(x: r.minX, y: r.minY)
        case .top: CGPoint(x: r.midX, y: r.minY)
        case .topRight: CGPoint(x: r.maxX, y: r.minY)
        case .left: CGPoint(x: r.minX, y: r.midY)
        case .right: CGPoint(x: r.maxX, y: r.midY)
        case .bottomLeft: CGPoint(x: r.minX, y: r.maxY)
        case .bottom: CGPoint(x: r.midX, y: r.maxY)
        case .bottomRight: CGPoint(x: r.maxX, y: r.maxY)
        }
    }

    private func layoutTarget(at t: Double) -> LayoutTarget {
        let W = output.width, H = output.height, p = padding
        let full = CGRect(x: 0, y: 0, width: W, height: H)
        let area = full.insetBy(dx: p, dy: p)
        let framed = fit(screenSize, in: area)
        let b = bubble()
        switch layout(at: t) {
        case .overlay:
            return LayoutTarget(screen: framed, cell: area, camera: b, cameraOpacity: 1, cameraRound: bubbleRound)
        case .screenOnly:
            // Shrink the bubble a little as it fades, so it leaves rather than vanishes.
            return LayoutTarget(screen: framed, cell: area, camera: b.insetBy(dx: b.width * 0.05, dy: b.height * 0.05), cameraOpacity: 0,
                                cameraRound: bubbleRound)
        case .cameraOnly:
            return LayoutTarget(screen: framed, cell: area, camera: full, cameraOpacity: 1, cameraRound: 0)
        case .sideBySide:
            let gap = max(p * 0.6, 0.02 * min(W, H))
            if W >= H {
                let split = (W - 2 * p - gap) * 0.66
                let s = CGRect(x: p, y: p, width: split, height: H - 2 * p)
                let c = CGRect(x: p + split + gap, y: p, width: W - 2 * p - split - gap, height: H - 2 * p)
                return LayoutTarget(screen: fit(screenSize, in: s), cell: s, camera: c, cameraOpacity: 1, cameraRound: 0.06)
            } else {
                let split = (H - 2 * p - gap) * 0.55
                let s = CGRect(x: p, y: p, width: W - 2 * p, height: split)
                let c = CGRect(x: p, y: p + split + gap, width: W - 2 * p, height: H - 2 * p - split - gap)
                return LayoutTarget(screen: fit(screenSize, in: s), cell: s, camera: c, cameraOpacity: 1, cameraRound: 0.06)
            }
        }
    }

    /// The screen rect the zoom camera is heading for, and whether to cut there instantly.
    private func zoomTarget(at t: Double) -> (CGRect, Bool) {
        let lt = layoutTarget(at: t)
        let frame = lt.screen
        // An instant zoom cuts in at its start and out at its end.
        let instant = zooms.contains { $0.instant && ((t >= $0.start && t < $0.end) || (t >= $0.end && t < $0.end + 0.05)) }
        guard let seg = zoom(at: t), seg.level > 1.001, layout(at: t) != .cameraOnly else { return (frame, instant) }
        let f = framing.focus(seg, at: t)
        let fx = f.x / max(screenSize.width, 1), fy = f.y / max(screenSize.height, 1)
        let area = lt.cell.union(frame)
        // Zoomed in, the screen fills the whole padded area, even when its shape doesn't match the output's
        // (a landscape screen in a vertical video zooms further, rather than leaving bands of background).
        let fill = max(area.width / max(frame.width, 1), area.height / max(frame.height, 1))
        let level = max(CGFloat(seg.level), fill)
        let w = frame.width * level, h = frame.height * level
        let x = Self.clamp(area.midX - fx * w, size: w, frame: frame, area: area, horizontal: true)
        let y = Self.clamp(area.midY - fy * h, size: h, frame: frame, area: area, horizontal: false)
        return (CGRect(x: x, y: y, width: w, height: h), instant)
    }

    /// Position a zoomed screen's edge so it never shows past the screen: it covers the padded area along an axis
    /// when it's big enough to, and always covers its own frame.
    static func clamp(_ v: CGFloat, size: CGFloat, frame: CGRect, area: CGRect, horizontal: Bool) -> CGFloat {
        let (aMin, aMax) = horizontal ? (area.minX, area.maxX) : (area.minY, area.maxY)
        let (fMin, fMax) = horizontal ? (frame.minX, frame.maxX) : (frame.minY, frame.maxY)
        if size >= aMax - aMin { return min(max(v, aMax - size), aMin) }
        return min(max(v, fMax - size), fMin)
    }
}
