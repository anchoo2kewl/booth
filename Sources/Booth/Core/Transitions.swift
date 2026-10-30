import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// A transition into a clip from the clip before it on the same track. It's stored on the incoming clip
/// (`params.transition`) and spans `duration` centred on the cut: the outgoing clip runs on past its end and the
/// incoming one starts early, using the source on either side of the cut ("handles"). Where a source has no handle
/// the transition shortens on that side.
struct Transition: Codable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case dissolve, fadeThroughBlack, slideLeft, slideUp, zoom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .dissolve: "Dissolve"
            case .fadeThroughBlack: "Fade through black"
            case .slideLeft: "Slide left"
            case .slideUp: "Slide up"
            case .zoom: "Zoom"
            }
        }
    }

    var kind: Kind = .dissolve
    var duration: Double = 0.5
    var easing: Easing = .easeInOut

    static let key = "transition"

    init(kind: Kind = .dissolve, duration: Double = 0.5, easing: Easing = .easeInOut) {
        self.kind = kind; self.duration = duration; self.easing = easing
    }

    init?(clip: Clip) {
        guard let v = clip.params?[Self.key], let t = try? v.decode(Transition.self) else { return nil }
        self = t
    }

    static func set(_ t: Transition?, on clip: inout Clip) {
        var p = clip.params ?? [:]
        p[key] = t.flatMap { try? JSONValue(encoding: $0) }
        clip.params = p.isEmpty ? nil : p
    }

    /// The two frames mixed at progress `u` (0 = all outgoing, 1 = all incoming), both already fitted to `size`.
    func render(from a: CIImage, to b: CIImage, u rawU: Double, size: CGSize) -> CIImage {
        let canvas = CGRect(origin: .zero, size: size)
        let u = easing.apply(rawU)
        let black = CIImage(color: .black).cropped(to: canvas)
        switch kind {
        case .dissolve:
            return Self.fade(b, u).composited(over: Self.fade(a, 1 - u)).composited(over: black).cropped(to: canvas)
        case .fadeThroughBlack:
            let img = u < 0.5 ? Self.fade(a, 1 - u * 2) : Self.fade(b, u * 2 - 1)
            return img.composited(over: black).cropped(to: canvas)
        case .slideLeft:
            let dx = CGFloat(u) * size.width
            return b.transformed(by: CGAffineTransform(translationX: size.width - dx, y: 0))
                .composited(over: a.transformed(by: CGAffineTransform(translationX: -dx, y: 0)))
                .composited(over: black).cropped(to: canvas)
        case .slideUp:
            let dy = CGFloat(u) * size.height
            return b.transformed(by: CGAffineTransform(translationX: 0, y: -size.height + dy))
                .composited(over: a.transformed(by: CGAffineTransform(translationX: 0, y: dy)))
                .composited(over: black).cropped(to: canvas)
        case .zoom:
            // The outgoing frame pushes in and fades while the incoming one settles from slightly large.
            let sa = 1 + 0.25 * u, sb = 1.15 - 0.15 * u
            return Self.fade(Self.scale(b, sb, size), u).composited(over: Self.fade(Self.scale(a, sa, size), 1 - u * 0.6))
                .composited(over: black).cropped(to: canvas)
        }
    }

    static func fade(_ img: CIImage, _ alpha: Double) -> CIImage {
        img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(0, min(1, alpha))))])
    }

    static func scale(_ img: CIImage, _ s: Double, _ size: CGSize) -> CIImage {
        img.transformed(by: CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: size.width / 2, y: size.height / 2)))
    }
}

/// How each clip of a track is laid into the composition: which composition track (A or B, so a transition can
/// show two clips at once) and how much handle it gets before and after.
struct ClipPlacement {
    var clip: Clip
    /// Seconds (timeline) the clip starts early / runs on for a transition.
    var pre: Double
    var post: Double
    var lane: Int
}

enum TransitionPlan {
    /// Placements for one video track's clips. Clips alternate between two lanes only when the track has a
    /// transition; otherwise everything is on lane 0.
    static func place(_ track: Track, sources: (String?) -> MediaSource?) -> [ClipPlacement] {
        let clips = track.clips.filter(\.enabled).sorted { $0.start < $1.start }
        let anyTransition = clips.contains { Transition(clip: $0) != nil }
        var out = clips.enumerated().map { ClipPlacement(clip: $1, pre: 0, post: 0, lane: anyTransition ? $0 % 2 : 0) }
        guard anyTransition, clips.count > 1 else { return out }
        for k in 1..<out.count {
            let a = out[k - 1].clip, b = out[k].clip
            guard let t = Transition(clip: b), abs(a.end - b.start) < 1.0 / 30, !a.isFreeze || !b.isFreeze else { continue }
            let half = t.duration / 2
            // Handles: how far each source reaches past the cut.
            let bPre = b.isFreeze ? half : min(half, b.sourceIn / max(b.speed, 1e-6))
            let aPost: Double
            if a.isFreeze { aPost = half } else if let d = sources(a.source)?.duration { aPost = min(half, max(0, (d - a.sourceOut) / a.speed)) } else { aPost = 0 }
            out[k].pre = max(0, bPre)
            out[k - 1].post = max(0, aPost)
        }
        return out
    }

    /// The transition in progress at `t` on a track: outgoing and incoming placements and progress 0…1.
    static func active(_ placements: [ClipPlacement], at t: TimelineTime) -> (from: ClipPlacement, to: ClipPlacement, u: Double, transition: Transition)? {
        guard placements.count > 1 else { return nil }
        for k in 1..<placements.count {
            let b = placements[k], a = placements[k - 1]
            guard let tr = Transition(clip: b.clip) else { continue }
            let lo = b.clip.start - b.pre, hi = b.clip.start + a.post
            guard hi - lo > 0.02, t >= lo, t < hi else { continue }
            return (a, b, (t - lo) / (hi - lo), tr)
        }
        return nil
    }
}
