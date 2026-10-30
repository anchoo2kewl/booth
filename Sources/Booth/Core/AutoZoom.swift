import CoreGraphics
import Foundation

// Zoom segments: spans of the timeline where the picture zooms in on the action. Auto-zoom makes them from the
// recording's clicks and typing; each can be edited, disabled or switched to a fixed target. They live as clips on
// an effect track (role "zoom"), so every mode sees and can edit the same zooms.

struct ZoomSegment: Codable, Hashable, Identifiable {
    enum Mode: String, Codable, CaseIterable { case auto, manual }

    var id: String
    var start: Double
    var end: Double
    /// 1 = no zoom, 2 = twice as close.
    var level: Double = 2
    var mode = Mode.auto
    /// Manual target, 0…1 across the recording (top-left origin).
    var target = CGPoint(x: 0.5, y: 0.5)
    /// Cut straight in and out instead of easing.
    var instant = false
    var enabled = true

    static let minimumLength = 0.1

    // MARK: As timeline clips

    static let trackRole = "zoom"

    var clip: Clip {
        Clip(id: id, start: start, end: end, enabled: enabled, label: "Zoom \(String(format: "%.1f", level))×", role: "zoom",
             params: ["level": .number(level), "mode": .string(mode.rawValue), "x": .number(target.x), "y": .number(target.y),
                      "instant": .bool(instant)])
    }

    init(id: String = UUID().uuidString, start: Double, end: Double, level: Double = 2, mode: Mode = .auto,
         target: CGPoint = CGPoint(x: 0.5, y: 0.5), instant: Bool = false, enabled: Bool = true) {
        self.id = id; self.start = start; self.end = end; self.level = level; self.mode = mode
        self.target = target; self.instant = instant; self.enabled = enabled
    }

    init(clip c: Clip) {
        let p = c.params ?? [:]
        self.init(id: c.id, start: c.start, end: c.end, level: p["level"]?.double ?? 2,
                  mode: Mode(rawValue: p["mode"]?.string ?? "auto") ?? .auto,
                  target: CGPoint(x: p["x"]?.double ?? 0.5, y: p["y"]?.double ?? 0.5),
                  instant: p["instant"]?.bool ?? false, enabled: c.enabled)
    }
}

enum AutoZoom {
    /// Lead-in before a click, and how long the zoom holds after it.
    static let before = 0.3, after = 2.5
    /// Segments closer than this merge into one.
    static let mergeGap = 2.5
    /// Typing: key-downs this close together form a burst; a burst needs this many keys.
    static let typingGap = 1.5, typingMinKeys = 3, typingHold = 1.5

    /// Zoom segments from the recording's clicks and typing bursts.
    static func segments(events: RecordingEvents, duration: Double, level: Double = 2, includeTyping: Bool = true) -> [ZoomSegment] {
        let lastStart = duration - 1.0, lastEnd = duration - 0.8
        var ranges: [(Double, Double)] = []
        for c in events.clicks where c.down && c.t <= lastStart {
            ranges.append((max(c.t - before, 0.001), min(c.t + after, lastEnd)))
        }
        if includeTyping {
            let downs = events.keys.filter { $0.down && !$0.chars.isEmpty }.map(\.t)
            var burst: [Double] = []
            func flush() {
                if burst.count >= typingMinKeys, let a = burst.first, let b = burst.last, a <= lastStart {
                    ranges.append((max(a - before, 0.001), min(b + typingHold, lastEnd)))
                }
                burst = []
            }
            for t in downs {
                if let last = burst.last, t - last > typingGap { flush() }
                burst.append(t)
            }
            flush()
        }
        ranges = ranges.filter { $0.1 - $0.0 >= ZoomSegment.minimumLength }.sorted { $0.0 < $1.0 }
        var merged: [(Double, Double)] = []
        for r in ranges {
            if let last = merged.last, r.0 <= last.1 + mergeGap {
                merged[merged.count - 1].1 = max(last.1, r.1)
            } else {
                merged.append(r)
            }
        }
        return merged.enumerated().map { i, r in ZoomSegment(id: "auto-\(i + 1)", start: r.0, end: r.1, level: level) }
    }
}

/// Where the camera points inside a zoom segment. It doesn't chase the cursor: activity is grouped into regions
/// that fit comfortably in the zoomed view, and the camera holds on a region until the action moves out of it.
struct ZoomFraming {
    struct Group { var start: Double; var center: CGPoint }
    private let groups: [String: [Group]]
    private let fallback: [String: CGPoint]
    let screen: CGSize

    init(segments: [ZoomSegment], events: RecordingEvents, screen: CGSize) {
        self.screen = screen
        struct P { var t: Double; var p: CGPoint; var click: Bool }
        let all = (events.moves.map { P(t: $0.t, p: CGPoint(x: $0.x, y: $0.y), click: false) }
                   + events.clicks.filter(\.down).map { P(t: $0.t, p: CGPoint(x: $0.x, y: $0.y), click: true) })
            .sorted { $0.t < $1.t }
        var groups: [String: [Group]] = [:], fallback: [String: CGPoint] = [:]
        for seg in segments where seg.mode == .auto {
            // Points inside the segment, plus the one just before it (where the cursor already was).
            var pts = all.filter { $0.t >= seg.start && $0.t <= seg.end }
            if let before = all.last(where: { $0.t < seg.start }) { pts.insert(before, at: 0) }
            // Thin: keep clicks, and moves at least 10 px from the last kept point.
            var kept: [P] = []
            for p in pts {
                if p.click || kept.last.map({ hypot($0.p.x - p.p.x, $0.p.y - p.p.y) >= 10 }) ?? true { kept.append(p) }
            }
            guard !kept.isEmpty else {
                fallback[seg.id] = CGPoint(x: screen.width / 2, y: screen.height / 2)
                continue
            }
            // Group while the bounding box stays within half the zoomed view on each axis.
            let maxW = screen.width / max(seg.level, 1) / 2, maxH = screen.height / max(seg.level, 1) / 2
            var runs: [[P]] = [[kept[0]]]
            var box = CGRect(origin: kept[0].p, size: .zero)
            for p in kept.dropFirst() {
                let grown = box.union(CGRect(origin: p.p, size: .zero))
                if grown.width <= maxW, grown.height <= maxH {
                    runs[runs.count - 1].append(p); box = grown
                } else {
                    runs.append([p]); box = CGRect(origin: p.p, size: .zero)
                }
            }
            // Each group aims at its time-weighted centre (a point counts for as long as the cursor stayed there).
            var out: [Group] = []
            for (i, run) in runs.enumerated() {
                let endT = i + 1 < runs.count ? runs[i + 1][0].t : min(seg.end, run.last!.t + 0.1)
                var sx = 0.0, sy = 0.0, sw = 0.0
                for (j, p) in run.enumerated() {
                    let next = j + 1 < run.count ? run[j + 1].t : endT
                    let w = max(next - max(p.t, seg.start), 0.001)
                    sx += p.p.x * w; sy += p.p.y * w; sw += w
                }
                out.append(Group(start: i == 0 ? seg.start : run[0].t, center: CGPoint(x: sx / sw, y: sy / sw)))
            }
            groups[seg.id] = out
        }
        self.groups = groups
        self.fallback = fallback
    }

    /// The point (pixels of the recording) the camera aims at during `seg` at time `t`.
    func focus(_ seg: ZoomSegment, at t: Double) -> CGPoint {
        if seg.mode == .manual { return CGPoint(x: seg.target.x * screen.width, y: seg.target.y * screen.height) }
        guard let g = groups[seg.id], !g.isEmpty else {
            return fallback[seg.id] ?? CGPoint(x: screen.width / 2, y: screen.height / 2)
        }
        return (g.last(where: { $0.start <= t }) ?? g[0]).center
    }
}
