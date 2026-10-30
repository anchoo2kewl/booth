import Foundation

// Springs for motion that should feel physical (a smoothed cursor, a zooming camera, a layout change), evaluated
// deterministically: the simulation always runs forward from time 0 in fixed 1 ms steps, and checkpoints are cached
// as it goes. So the value at t is the same whether a frame is reached by playing, scrubbing backwards or exporting,
// and seeking costs at most one checkpoint interval of steps.

struct SpringConfig: Codable, Hashable {
    var stiffness: Double
    var damping: Double
    var mass: Double
    /// Raise damping to critical while closing in on the target fast enough to overshoot. Lets a lively, lightly
    /// damped spring arrive quickly without wobbling past.
    var clamp = true

    /// A spring with no mass moves instantly.
    var isInstant: Bool { mass <= 0 }

    static let instant = SpringConfig(stiffness: 1, damping: 1, mass: 0)
    // Cursor smoothing.
    static let cursorSmooth = SpringConfig(stiffness: 470, damping: 70, mass: 3)
    static let cursorMedium = SpringConfig(stiffness: 340, damping: 60, mass: 3)
    static let cursorRapid = SpringConfig(stiffness: 530, damping: 40, mass: 1)
    // Camera (zoom/pan) and layout moves.
    static let camera = SpringConfig(stiffness: 125, damping: 12, mass: 1.5)
    static let cameraFocused = SpringConfig(stiffness: 250, damping: 40, mass: 2.25)
    static let cameraGentle = SpringConfig(stiffness: 170, damping: 50, mass: 3)
    // Small things: opacity, press scale.
    static let fade = SpringConfig(stiffness: 340, damping: 60, mass: 3)
    static let press = SpringConfig(stiffness: 700, damping: 45, mass: 1)
}

/// What a simulated value is chasing at a given time.
struct SpringTarget {
    var values: [Double]
    /// Jump straight to the target (a cut, an "instant" zoom).
    var instant = false
}

/// A vector of values, each driven by the same spring toward a target that changes over time.
/// `target` must be a pure function of time: it's re-evaluated during replays.
final class SpringSimulation: @unchecked Sendable {
    let config: SpringConfig
    let dims: Int
    let start: Double
    let end: Double
    private let target: (Double) -> SpringTarget
    private static let dt = 0.001
    private static let stepsPerCheckpoint = 250        // a checkpoint every 0.25 s
    private var checkpoints: [[Double]] = []            // position then velocity, at start + k × 0.25 s
    private let lock = NSLock()

    init(config: SpringConfig, dims: Int, start: Double = 0, end: Double, target: @escaping (Double) -> SpringTarget) {
        self.config = config
        self.dims = dims
        self.start = start
        self.end = max(end, start)
        self.target = target
        let x0 = target(start).values
        checkpoints = [x0 + [Double](repeating: 0, count: dims)]
    }

    /// The simulated values at `t` (clamped to the simulation's range).
    func value(at t: Double) -> [Double] {
        let t = min(max(t, start), end)
        let steps = Int(((t - start) / Self.dt).rounded(.down))
        let k = steps / Self.stepsPerCheckpoint
        lock.lock()
        while checkpoints.count <= k {
            var s = checkpoints[checkpoints.count - 1]
            let base = (checkpoints.count - 1) * Self.stepsPerCheckpoint
            for i in 0..<Self.stepsPerCheckpoint { step(&s, at: start + Double(base + i) * Self.dt) }
            checkpoints.append(s)
        }
        var s = checkpoints[k]
        lock.unlock()
        let from = k * Self.stepsPerCheckpoint
        for i in from..<steps { step(&s, at: start + Double(i) * Self.dt) }
        // The exact remainder inside the last millisecond.
        let rem = (t - start) - Double(steps) * Self.dt
        if rem > 1e-9 { step(&s, at: start + Double(steps) * Self.dt, dt: rem) }
        return Array(s[0..<dims])
    }

    func value1(at t: Double) -> Double { value(at: t)[0] }

    /// One semi-implicit Euler step: velocity first, then position from the new velocity.
    private func step(_ s: inout [Double], at t: Double, dt: Double = SpringSimulation.dt) {
        let tg = target(t + dt)
        if tg.instant || config.isInstant {
            for d in 0..<dims { s[d] = tg.values[d]; s[dims + d] = 0 }
            return
        }
        let k = config.stiffness, m = config.mass
        let critical = 2 * (m * k).squareRoot()
        let omega = (k / m).squareRoot()
        for d in 0..<dims {
            let x = s[d], v = s[dims + d]
            let disp = x - tg.values[d]
            var c = config.damping
            // Closing in faster than the spring could stop without passing the target: damp critically.
            if config.clamp, disp * v < 0, abs(v) > abs(disp) * omega { c = max(c, critical) }
            let a = (-k * disp - c * v) / m
            let nv = v + a * dt
            s[dims + d] = nv
            s[d] = x + nv * dt
        }
    }
}
