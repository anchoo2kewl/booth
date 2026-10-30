import CoreGraphics
import Foundation

// The cursor as it should be redrawn, worked out from the recording's event log: cleaned of shakes, smoothed by a
// spring that runs slightly ahead of the recording so it lands on clicks on time, hidden when idle or while typing,
// pressed on click. Everything is a pure function of time (see Spring.swift), so frames render the same in any order.

struct CursorSettings: Codable, Hashable {
    enum Smoothing: String, Codable, CaseIterable { case none, rapid, medium, smooth }
    enum ClickEffect: String, Codable, CaseIterable { case none, ring, ripple }

    var hidden = false
    /// Glyph height relative to a standard 24-point pointer at the recording's scale.
    var scale = 1.6
    var smoothing = Smoothing.medium
    /// How far ahead of the recording the smoothed cursor aims, so it arrives on clicks instead of trailing them.
    var lead = 0.09
    /// A single sample that jumps further than this (pixels, Manhattan) and comes straight back is dropped. 0 = off.
    var shakeThreshold = 500.0
    /// Hide after this long without movement. nil = never.
    var hideWhenIdle: Double? = 2.0
    var hideWhileTyping = true
    /// Scale while the button is down.
    var pressScale = 0.9
    var clickEffect = ClickEffect.ring
    /// A soft click on the soundtrack at each press. nil = off.
    var clickSound: Bool?
    /// Trail on fast moves, 0…1.
    var motionBlur = 0.6
    /// Draw our own high-resolution version of system cursors (otherwise the recorded image).
    var redrawSystemCursors = true

    var spring: SpringConfig? {
        switch smoothing {
        case .none: nil
        case .rapid: .cursorRapid
        case .medium: .cursorMedium
        case .smooth: .cursorSmooth
        }
    }
}

struct CursorState {
    /// Position in pixels of the screen recording (top-left origin).
    var position: CGPoint
    var opacity: Double
    var scale: Double
    var cursorID: String
    /// Clicks still animating: (seconds since the press, position).
    var clicks: [(age: Double, position: CGPoint)]
}

final class CursorTrack: @unchecked Sendable {
    let settings: CursorSettings
    private struct Sample { var t: Double; var p: CGPoint; var cursor: String }
    private let samples: [Sample]
    private let downs: [EventLog.Click]
    private let ups: [EventLog.Click]
    private let keyDowns: [Double]
    private let mouseTimes: [Double]
    private let position: SpringSimulation?
    private let opacity: SpringSimulation
    private let press: SpringSimulation
    let duration: Double

    /// How long a click ring plays.
    static let ringDuration = 0.45

    init(events: EventLog, duration: Double, settings: CursorSettings) {
        self.settings = settings
        self.duration = duration
        var s = events.moves.map { Sample(t: $0.t, p: CGPoint(x: $0.x, y: $0.y), cursor: $0.cursor) }
        s += events.clicks.map { c in
            Sample(t: c.t, p: CGPoint(x: c.x, y: c.y),
                   cursor: events.moves.last(where: { $0.t <= c.t })?.cursor ?? events.moves.first?.cursor ?? "")
        }
        s.sort { $0.t < $1.t }
        if settings.shakeThreshold > 0 { s = Self.removeShakes(s, threshold: settings.shakeThreshold) }
        samples = s
        let downs = events.clicks.filter(\.isDown), ups = events.clicks.filter { !$0.isDown }
        let keyDowns = events.keys.filter(\.isDown).map(\.t)
        self.downs = downs
        self.ups = ups
        self.keyDowns = keyDowns
        mouseTimes = s.map(\.t)

        let lead = settings.lead
        let raw: (Double) -> CGPoint = { [s] t in Self.path(s, at: t) }
        if let cfg = settings.spring, !s.isEmpty {
            position = SpringSimulation(config: cfg, dims: 2, end: duration) { t in
                let p = raw(t + lead)
                return SpringTarget(values: [p.x, p.y])
            }
        } else {
            position = nil
        }
        // Visibility and press are worked out from the log; springs give them soft edges.
        let visible = Self.visibility(samples: s, keyDowns: keyDowns, settings: settings)
        opacity = SpringSimulation(config: .fade, dims: 1, end: duration) { t in SpringTarget(values: [visible(t) ? 1 : 0]) }
        // Press intervals: from each down to its matching up (at least 0.1 s, so quick clicks still show).
        let presses: [(Double, Double)] = downs.map { d in
            let up = ups.first(where: { $0.t >= d.t && $0.button == d.button })?.t ?? d.t + 0.12
            return (d.t, max(up, d.t + 0.1))
        }
        let starts = presses.map(\.0), pressScale = settings.pressScale
        press = SpringSimulation(config: .press, dims: 1, end: duration) { t in
            let i = Self.upperBoundIndex(starts, t + lead) - 1
            return SpringTarget(values: [i >= 0 && t + lead <= presses[i].1 ? pressScale : 1])
        }
    }

    var isEmpty: Bool { samples.isEmpty }

    func state(at t: Double) -> CursorState? {
        guard !samples.isEmpty, !settings.hidden else { return nil }
        let p: CGPoint
        if let position {
            let v = position.value(at: t)
            p = CGPoint(x: v[0], y: v[1])
        } else {
            p = Self.path(samples, at: t)
        }
        let id = samples.last(where: { $0.t <= t + settings.lead })?.cursor ?? samples[0].cursor
        var clicks: [(Double, CGPoint)] = []
        if settings.clickEffect != .none {
            for d in downs where d.t <= t && t - d.t < Self.ringDuration && d.button != "other" {
                clicks.append((t - d.t, CGPoint(x: d.x, y: d.y)))
            }
        }
        return CursorState(position: p, opacity: max(0, min(1, opacity.value1(at: t))),
                           scale: press.value1(at: t), cursorID: id, clicks: Array(clicks.suffix(3)))
    }

    /// The raw recorded position at `t`: interpolated between samples up to 40 ms apart, otherwise held.
    func rawPosition(at t: Double) -> CGPoint? { samples.isEmpty ? nil : Self.path(samples, at: t) }

    // MARK: Pieces

    private static func path(_ s: [Sample], at t: Double) -> CGPoint {
        guard let first = s.first else { return .zero }
        if t <= first.t { return first.p }
        var lo = 0, hi = s.count - 1
        if t >= s[hi].t { return s[hi].p }
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if s[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = s[lo], b = s[hi]
        let gap = b.t - a.t
        guard gap > 0, gap <= 0.04 else { return a.p }
        let u = (t - a.t) / gap
        return CGPoint(x: a.p.x + (b.p.x - a.p.x) * u, y: a.p.y + (b.p.y - a.p.y) * u)
    }

    /// Drop a sample when both of the next two are more than `threshold` away from it: a one-sample spike.
    private static func removeShakes(_ s: [Sample], threshold: Double) -> [Sample] {
        guard s.count > 3 else { return s }
        func far(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) + abs(a.y - b.y) > threshold }
        var out: [Sample] = []
        out.reserveCapacity(s.count)
        for i in s.indices {
            if i + 2 < s.count, i > 0, far(s[i].p, s[i + 1].p), far(s[i].p, s[i + 2].p), far(s[i].p, s[i - 1].p) { continue }
            out.append(s[i])
        }
        return out
    }

    /// Number of elements ≤ x in a sorted array.
    static func upperBoundIndex(_ a: [Double], _ x: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if a[mid] <= x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private static func visibility(samples s: [Sample], keyDowns: [Double], settings: CursorSettings) -> (Double) -> Bool {
        let times = s.map(\.t)
        func upperBound(_ a: [Double], _ x: Double) -> Int { upperBoundIndex(a, x) }
        return { t in
            // Index of the last mouse sample at or before t.
            var lo = 0, hi = times.count - 1
            guard !times.isEmpty, t >= times[0] else { return false }
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if times[mid] <= t { lo = mid } else { hi = mid - 1 }
            }
            let lastMove = times[lo]
            // Samples that didn't move don't count as activity.
            var active = lastMove
            var j = lo
            while j > 0, s[j].p == s[j - 1].p { j -= 1 }
            active = times[j]
            if let idle = settings.hideWhenIdle, t - active > idle { return false }
            if settings.hideWhileTyping {
                // Key-downs in (t − 1.8, t]: three or more with no mouse activity since the first of them.
                let hiK = upperBound(keyDowns, t), loK = upperBound(keyDowns, t - 1.8)
                if hiK - loK >= 3, active < keyDowns[loK] { return false }
            }
            return true
        }
    }
}
