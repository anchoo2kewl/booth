import CoreGraphics
import Foundation

/// A value that can change over time: a constant, or keyframes with easing between them.
/// Effects read their settings through `Param`s, so any setting can be animated without the effect knowing.
struct Param<T: Interpolatable>: Codable, Hashable {
    var keyframes: [Keyframe<T>]

    init(_ constant: T) { keyframes = [Keyframe(t: 0, value: constant)] }
    init(keyframes: [Keyframe<T>]) { self.keyframes = keyframes.sorted { $0.t < $1.t } }

    var isAnimated: Bool { keyframes.count > 1 }

    /// The value at `t` (seconds, in whatever clock the owner uses: usually time since the clip started).
    /// Before the first keyframe and after the last, the value holds. Each keyframe's easing shapes the move
    /// *into* it from the previous one.
    func value(at t: Double) -> T {
        guard let first = keyframes.first else { fatalError("Param with no keyframes") }
        if t <= first.t || keyframes.count == 1 { return first.value }
        guard let i = keyframes.firstIndex(where: { $0.t > t }) else { return keyframes.last!.value }
        let a = keyframes[i - 1], b = keyframes[i]
        let span = b.t - a.t
        let u = span > 0 ? (t - a.t) / span : 1
        return T.lerp(a.value, b.value, b.easing.apply(u))
    }

    /// Set (or add) the keyframe at `t`.
    mutating func set(_ value: T, at t: Double, easing: Easing = .easeInOut) {
        if let i = keyframes.firstIndex(where: { abs($0.t - t) < 1e-6 }) {
            keyframes[i].value = value
            keyframes[i].easing = easing
        } else {
            keyframes.append(Keyframe(t: t, value: value, easing: easing))
            keyframes.sort { $0.t < $1.t }
        }
    }
}

struct Keyframe<T: Interpolatable>: Codable, Hashable {
    var t: Double
    var value: T
    var easing: Easing = .easeInOut
}

/// How a value moves between two keyframes. `u` runs 0…1 over the span.
enum Easing: Codable, Hashable {
    case linear
    case easeIn
    case easeOut
    case easeInOut
    /// Jump at the end of the span.
    case hold
    /// Cubic Bézier through (x1, y1) and (x2, y2), like CSS cubic-bezier().
    case cubic(Double, Double, Double, Double)
    /// A critically damped or springy settle; `damping` 1 = no overshoot, lower overshoots.
    case spring(damping: Double, response: Double)

    func apply(_ u: Double) -> Double {
        let u = min(max(u, 0), 1)
        switch self {
        case .linear: return u
        case .easeIn: return u * u * u
        case .easeOut: let v = 1 - u; return 1 - v * v * v
        case .easeInOut: return u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
        case .hold: return u >= 1 ? 1 : 0
        case let .cubic(x1, y1, x2, y2): return Self.bezier(u, x1, y1, x2, y2)
        case let .spring(damping, response):
            // Normalised spring step response, scaled so the span covers ~`response` periods.
            let w = 2 * Double.pi / max(response, 0.05)
            let z = min(max(damping, 0.05), 1)
            if z >= 1 { return 1 - (1 + w * u) * exp(-w * u) }
            let wd = w * sqrt(1 - z * z)
            return 1 - exp(-z * w * u) * (cos(wd * u) + z * w / wd * sin(wd * u))
        }
    }

    /// Solve x(s) = u for s by Newton steps, then return y(s).
    private static func bezier(_ u: Double, _ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> Double {
        func c(_ s: Double, _ p1: Double, _ p2: Double) -> Double {
            let v = 1 - s
            return 3 * v * v * s * p1 + 3 * v * s * s * p2 + s * s * s
        }
        func dc(_ s: Double, _ p1: Double, _ p2: Double) -> Double {
            let v = 1 - s
            return 3 * v * v * p1 + 6 * v * s * (p2 - p1) + 3 * s * s * (1 - p2)
        }
        var s = u
        for _ in 0..<8 {
            let d = dc(s, x1, x2)
            if abs(d) < 1e-9 { break }
            s -= (c(s, x1, x2) - u) / d
            s = min(max(s, 0), 1)
        }
        return c(s, y1, y2)
    }
}

/// Values a Param can animate.
protocol Interpolatable: Codable, Hashable {
    static func lerp(_ a: Self, _ b: Self, _ u: Double) -> Self
}

extension Double: Interpolatable {
    static func lerp(_ a: Double, _ b: Double, _ u: Double) -> Double { a + (b - a) * u }
}

/// A 2-D point or size in normalised or pixel units.
struct Vec2: Interpolatable {
    var x: Double
    var y: Double
    static func lerp(_ a: Vec2, _ b: Vec2, _ u: Double) -> Vec2 { Vec2(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u) }
    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

/// A rectangle (e.g. a zoom region in normalised 0…1 coordinates).
struct Rect: Interpolatable {
    var x: Double, y: Double, w: Double, h: Double
    static func lerp(_ a: Rect, _ b: Rect, _ u: Double) -> Rect {
        Rect(x: .lerp(a.x, b.x, u), y: .lerp(a.y, b.y, u), w: .lerp(a.w, b.w, u), h: .lerp(a.h, b.h, u))
    }
    var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}
