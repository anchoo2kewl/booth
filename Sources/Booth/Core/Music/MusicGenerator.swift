import Accelerate
import CryptoKit
import Foundation

// Background music made here, so it's ours to use anywhere: light underscore beds for explainers, rendered offline
// from a seed. A bed is a chord progression for its mood, voiced smoothly, played by a few soft layers (pad, keys or
// guitar, bass, arpeggio, light percussion) whose density follows an intensity curve: a sparse intro, a swell at each
// section change, a little less under speech, and a real ending on the tonic that fades out exactly at the length.
// The same spec always renders the same samples.

/// Stereo audio, channels kept separate.
struct StereoBuffer {
    var left: [Float]
    var right: [Float]
    var sampleRate: Double

    var count: Int { left.count }
    var duration: Double { Double(left.count) / sampleRate }

    init(left: [Float], right: [Float], sampleRate: Double) {
        self.left = left; self.right = right; self.sampleRate = sampleRate
    }

    init(mono: AudioBuffer) { self.init(left: mono.samples, right: mono.samples, sampleRate: mono.sampleRate) }

    init(silence frames: Int, sampleRate: Double) {
        self.init(left: [Float](repeating: 0, count: frames), right: [Float](repeating: 0, count: frames), sampleRate: sampleRate)
    }

    var mono: [Float] { zip(left, right).map { ($0 + $1) * 0.5 } }

    var interleaved: [Float] {
        var out = [Float](repeating: 0, count: count * 2)
        for i in 0..<count { out[2 * i] = left[i]; out[2 * i + 1] = right[i] }
        return out
    }

    mutating func applyGain(db: Double) { DSP.applyGain(&left, db: db); DSP.applyGain(&right, db: db) }
}

enum MusicMood: String, Codable, CaseIterable, Identifiable {
    case calm, uplifting, tech, warm, pulse
    case ambient, piano, cinematic, inspiring, corporate, playful, lofi, chill, synthwave, darktech, suspense, news
    case drive
    var id: String { rawValue }
    var title: String {
        switch self {
        case .calm: "Calm"
        case .uplifting: "Hopeful"
        case .tech: "Focused tech"
        case .warm: "Warm acoustic"
        case .pulse: "Minimal pulse"
        case .ambient: "Ambient drift"
        case .piano: "Soft piano"
        case .cinematic: "Cinematic"
        case .inspiring: "Inspiring"
        case .corporate: "Bright corporate"
        case .playful: "Playful"
        case .lofi: "Lo-fi"
        case .chill: "Chill groove"
        case .synthwave: "Synthwave"
        case .darktech: "Dark tech"
        case .suspense: "Suspense"
        case .news: "Newsroom"
        case .drive: "Upbeat drive"
        }
    }
    /// The instruments and arrangement a style plays with (the first five are their own); the style itself sets the
    /// tempo, key, mode, drums and progressions.
    var recipe: MusicRecipe {
        switch self {
        case .calm, .ambient, .piano: .calm
        case .uplifting, .inspiring, .corporate, .playful: .uplifting
        case .tech, .synthwave, .darktech: .tech
        case .warm, .cinematic, .lofi, .chill: .warm
        case .pulse, .suspense, .news: .pulse
        case .drive: .drive
        }
    }
}

/// The arrangements the generator knows (see MusicMood.recipe).
enum MusicRecipe { case calm, uplifting, tech, warm, pulse, drive }

/// Everything that decides a generated bed. Optional fields fall back to the mood's defaults.
struct MusicSpec: Codable, Hashable {
    var mood = MusicMood.calm
    /// Beats per minute.
    var tempo: Double?
    /// Root pitch class, 0 = C … 11 = B.
    var key: Int?
    var minor: Bool?
    var seed: UInt64 = 1
    /// Seconds. The bed is exactly this long and ends on the tonic.
    var length = 60.0
    /// Overall density, 0…1.
    var intensity = 0.6
    /// Section starts (seconds): the music swells into each one.
    var sections: [Double] = []
    /// Speech ranges [start, end] (seconds): the arrangement thins a little under them.
    var speech: [[Double]] = []
    var drums: Bool?
    var targetLUFS = -16.0

    static let keyNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

    var resolved: Resolved {
        let d = MusicGenerator.defaults(mood)
        return Resolved(tempo: max(50, min(160, tempo ?? d.tempo)), key: ((key ?? d.key) % 12 + 12) % 12,
                        minor: minor ?? d.minor, drums: drums ?? d.drums)
    }

    struct Resolved { var tempo: Double; var key: Int; var minor: Bool; var drums: Bool }

    var summary: String {
        let r = resolved
        return "\(mood.title), \(Int(r.tempo)) bpm, \(Self.keyNames[r.key]) \(r.minor ? "minor" : "major"), seed \(seed)"
    }

    /// A short stable hash, for cache file names.
    var hash: String {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        let data = (try? enc.encode(self)) ?? Data()
        return SHA256.hash(data: data).prefix(5).map { String(format: "%02x", $0) }.joined()
    }

    /// Sections and speech taken from timed lines: speech is each line's window; a section starts after any gap of
    /// at least `gap` seconds (a chapter change), and at the first line.
    /// When the lines are evenly spaced (no long gaps), the widest gaps become sections, about one per 18 s.
    static func cues(from lines: [(start: Double, finish: Double)], gap: Double = 1.2) -> (sections: [Double], speech: [[Double]]) {
        let sorted = lines.sorted { $0.start < $1.start }
        var sections: [Double] = []
        var gaps: [(gap: Double, at: Double)] = []
        var prevEnd: Double?
        for l in sorted {
            if let e = prevEnd { gaps.append((l.start - e, l.start)) }
            if prevEnd == nil || l.start - prevEnd! >= gap { sections.append(l.start) }
            prevEnd = max(prevEnd ?? 0, l.finish)
        }
        let span = (sorted.last?.finish ?? 0) - (sorted.first?.start ?? 0)
        let want = max(1, Int(span / 18))
        if sections.count < want {
            // Widest gaps first; on ties, the earliest, kept at least 10 s apart.
            for g in gaps.sorted(by: { $0.gap > $1.gap }) where g.gap >= 0.3 && sections.count < want + 1 {
                if sections.allSatisfy({ abs($0 - g.at) >= 10 }) { sections.append(g.at) }
            }
            sections.sort()
        }
        return (sections, sorted.map { [$0.start, $0.finish] })
    }
}

/// Deterministic random numbers (SplitMix64).
struct SeededRandom {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// 0 ..< 1
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func range(_ a: Double, _ b: Double) -> Double { a + (b - a) * unit() }
    mutating func chance(_ p: Double) -> Bool { unit() < p }
    mutating func pick<T>(_ xs: [T]) -> T { xs[Int(unit() * Double(xs.count)) % xs.count] }
    /// Uniform in ±1 (for noise).
    mutating func bipolar() -> Float { Float(unit() * 2 - 1) }
}

enum MusicGenerator {
    static let rate = 48000.0

    struct MoodDefaults {
        var tempo: Double
        var key: Int
        var minor: Bool
        var drums: Bool
        /// Progressions as scale degrees (0 = tonic), one chord per `barsPerChord` bars; one is picked per seed.
        var progressions: [[Int]]
        var barsPerChord: Int
    }

    static func defaults(_ mood: MusicMood) -> MoodDefaults {
        switch mood {
        case .calm: MoodDefaults(tempo: 76, key: 2, minor: false, drums: false,
                                 progressions: [[0, 4, 5, 3], [3, 0, 4, 5], [0, 5, 3, 4]], barsPerChord: 2)
        case .uplifting: MoodDefaults(tempo: 104, key: 7, minor: false, drums: true,
                                      progressions: [[5, 3, 0, 4], [0, 4, 5, 3], [3, 4, 5, 0]], barsPerChord: 1)
        case .tech: MoodDefaults(tempo: 96, key: 9, minor: true, drums: true,
                                 progressions: [[0, 5, 2, 6], [0, 6, 5, 6], [5, 6, 0, 0]], barsPerChord: 1)
        case .warm: MoodDefaults(tempo: 84, key: 0, minor: false, drums: false,
                                 progressions: [[0, 3, 5, 4], [0, 5, 3, 4], [0, 2, 3, 3]], barsPerChord: 1)
        case .pulse: MoodDefaults(tempo: 112, key: 4, minor: true, drums: true,
                                  progressions: [[0, 0, 5, 6], [0, 5, 0, 6], [0, 3, 5, 6]], barsPerChord: 1)
        case .ambient: MoodDefaults(tempo: 62, key: 5, minor: false, drums: false,
                                    progressions: [[0, 3, 0, 4], [0, 5, 3, 0], [3, 0, 4, 0]], barsPerChord: 4)
        case .piano: MoodDefaults(tempo: 70, key: 7, minor: false, drums: false,
                                  progressions: [[0, 5, 3, 4], [0, 2, 5, 4], [5, 3, 0, 4]], barsPerChord: 2)
        case .cinematic: MoodDefaults(tempo: 68, key: 2, minor: true, drums: false,
                                      progressions: [[0, 5, 2, 6], [0, 3, 5, 4], [5, 3, 0, 6]], barsPerChord: 2)
        case .inspiring: MoodDefaults(tempo: 96, key: 2, minor: false, drums: true,
                                      progressions: [[0, 4, 5, 3], [5, 3, 0, 4], [3, 0, 4, 5]], barsPerChord: 2)
        case .corporate: MoodDefaults(tempo: 112, key: 0, minor: false, drums: true,
                                      progressions: [[0, 4, 5, 3], [0, 3, 4, 4], [3, 4, 0, 0]], barsPerChord: 1)
        case .playful: MoodDefaults(tempo: 124, key: 5, minor: false, drums: true,
                                    progressions: [[0, 3, 4, 0], [0, 5, 3, 4], [0, 1, 4, 0]], barsPerChord: 1)
        case .lofi: MoodDefaults(tempo: 80, key: 3, minor: false, drums: true,
                                 progressions: [[1, 4, 0, 5], [3, 2, 1, 4], [0, 5, 1, 4]], barsPerChord: 1)
        case .chill: MoodDefaults(tempo: 90, key: 10, minor: false, drums: true,
                                  progressions: [[0, 2, 3, 4], [3, 4, 2, 5], [0, 3, 1, 4]], barsPerChord: 2)
        case .synthwave: MoodDefaults(tempo: 100, key: 4, minor: true, drums: true,
                                      progressions: [[0, 5, 3, 6], [0, 6, 5, 6], [5, 3, 0, 6]], barsPerChord: 1)
        case .darktech: MoodDefaults(tempo: 86, key: 11, minor: true, drums: true,
                                     progressions: [[0, 0, 6, 5], [0, 1, 0, 6], [0, 5, 6, 0]], barsPerChord: 2)
        case .suspense: MoodDefaults(tempo: 92, key: 1, minor: true, drums: true,
                                     progressions: [[0, 0, 1, 0], [0, 5, 0, 1], [0, 6, 5, 1]], barsPerChord: 2)
        case .news: MoodDefaults(tempo: 120, key: 9, minor: true, drums: true,
                                 progressions: [[0, 5, 6, 4], [0, 3, 6, 5], [5, 6, 0, 0]], barsPerChord: 1)
        // Upbeat pop for product films: four on the floor, claps, an off-beat bass and sixteenth plucks, all pumping
        // with the kick.
        case .drive: MoodDefaults(tempo: 120, key: 10, minor: false, drums: true,
                                  progressions: [[0, 4, 5, 3], [5, 3, 0, 4], [3, 0, 4, 5]], barsPerChord: 1)
        }
    }

    // MARK: Render

    static func render(_ spec: MusicSpec) -> StereoBuffer {
        var r = Renderer(spec: spec)
        return r.render()
    }

    /// The bed as a 48 kHz stereo float WAV in `dir`, rendered once per spec (cached by its hash).
    static func file(_ spec: MusicSpec, in dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("generated-\(spec.mood.rawValue)-\(spec.hash).wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let buf = render(spec)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).part")
        let w = try WavWriter(url: tmp, sampleRate: Int(rate), channels: 2, format: .float32)
        try w.write(buf.interleaved)
        try w.close()
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
        return url
    }

    // MARK: Theory

    static let majorScale = [0, 2, 4, 5, 7, 9, 11]
    static let minorScale = [0, 2, 3, 5, 7, 8, 10]

    /// Pitch classes of the chord on scale `degree`: triad plus a 7th (`seventh`) or a 9th (`ninth`).
    static func chord(degree: Int, key: Int, minor: Bool, seventh: Bool, ninth: Bool) -> [Int] {
        let sc = minor ? minorScale : majorScale
        func tone(_ i: Int) -> Int { (key + sc[(degree + i) % 7] + 12 * ((degree + i) / 7)) % 12 }
        var pcs = [tone(0), tone(2), tone(4)]
        if seventh { pcs.append(tone(6)) }
        if ninth { pcs.append(tone(8)) }
        return pcs
    }

    /// MIDI notes for `pcs` between `lo` and `lo + 18`, as close as possible to `previous` (smooth voice leading).
    static func voice(_ pcs: [Int], lo: Int, previous: [Int]?) -> [Int] {
        // Candidates: every inversion within the range.
        var best: [Int] = []
        var bestCost = Double.infinity
        for rot in 0..<pcs.count {
            var notes: [Int] = []
            var last = lo - 1
            for i in 0..<pcs.count {
                let pc = pcs[(rot + i) % pcs.count]
                var n = last + 1 + ((pc - (last + 1)) % 12 + 12) % 12
                if notes.isEmpty { n = lo + ((pc - lo) % 12 + 12) % 12 }
                notes.append(n)
                last = n
            }
            guard let prev = previous, prev.count == notes.count else {
                // No history: prefer the most compact, lowest voicing.
                let cost = Double(notes.last! - notes.first!) + Double(notes.first! - lo) * 0.1
                if cost < bestCost { bestCost = cost; best = notes }
                continue
            }
            let cost = zip(notes, prev).reduce(0.0) { $0 + Double(abs($1.0 - $1.1)) }
            if cost < bestCost { bestCost = cost; best = notes }
        }
        return best
    }

    static func hz(_ midi: Double) -> Double { 440 * pow(2, (midi - 69) / 12) }
}

// MARK: - Synthesis building blocks

/// Topology-preserving state-variable low-pass (stable under fast cutoff changes).
struct SVFLowPass {
    private var ic1 = 0.0, ic2 = 0.0
    private var g = 0.0, k = 1.4, a1 = 0.0, a2 = 0.0, a3 = 0.0

    mutating func set(cutoff: Double, q: Double, fs: Double) {
        g = tan(.pi * min(cutoff, fs * 0.45) / fs)
        k = 1 / q
        a1 = 1 / (1 + g * (g + k)); a2 = g * a1; a3 = g * a2
    }

    mutating func process(_ v0: Double) -> Double {
        let v3 = v0 - ic2
        let v1 = a1 * ic1 + a2 * v3
        let v2 = ic2 + a2 * ic1 + a3 * v3
        ic1 = 2 * v1 - ic1
        ic2 = 2 * v2 - ic2
        return v2
    }
}

/// Schroeder–Moorer style stereo reverb (eight damped combs and four allpasses per side, the right side detuned).
struct StereoReverb {
    private var combsL: [Comb], combsR: [Comb]
    private var apsL: [Allpass], apsR: [Allpass]

    init(fs: Double, room: Double = 0.84, damp: Double = 0.3) {
        let s = fs / 44100
        let combT = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
        let apT = [556, 441, 341, 225]
        let fb = Float(room * 0.28 + 0.7), d = Float(damp * 0.4)
        combsL = combT.map { Comb(Int(Double($0) * s), fb, d) }
        combsR = combT.map { Comb(Int(Double($0 + 23) * s), fb, d) }
        apsL = apT.map { Allpass(Int(Double($0) * s)) }
        apsR = apT.map { Allpass(Int(Double($0 + 23) * s)) }
    }

    struct Comb {
        var buf: [Float]; var i = 0; var store: Float = 0; let fb: Float; let damp: Float
        init(_ n: Int, _ fb: Float, _ damp: Float) { buf = [Float](repeating: 0, count: max(1, n)); self.fb = fb; self.damp = damp }
        mutating func run(_ x: Float) -> Float {
            let y = buf[i]
            store = y * (1 - damp) + store * damp
            buf[i] = x + store * fb
            i += 1; if i == buf.count { i = 0 }
            return y
        }
    }

    struct Allpass {
        var buf: [Float]; var i = 0
        init(_ n: Int) { buf = [Float](repeating: 0, count: max(1, n)) }
        mutating func run(_ x: Float) -> Float {
            let b = buf[i]
            buf[i] = x + b * 0.5
            i += 1; if i == buf.count { i = 0 }
            return b - x
        }
    }

    /// Wet only.
    mutating func process(left: [Float], right: [Float]) -> (l: [Float], r: [Float]) {
        let n = left.count
        var ol = [Float](repeating: 0, count: n), or = ol
        for t in 0..<n {
            let x = (left[t] + right[t]) * 0.015
            var a: Float = 0, b: Float = 0
            for c in combsL.indices { a += combsL[c].run(x); b += combsR[c].run(x) }
            for k in apsL.indices { a = apsL[k].run(a); b = apsR[k].run(b) }
            ol[t] = a; or[t] = b
        }
        return (ol, or)
    }
}

/// A note to render: when, how long, pitch (MIDI, fractional allowed), velocity 0…1, pan −1…1.
struct NoteEvent {
    var start: Double
    var length: Double
    var midi: Double
    var velocity: Double
    var pan: Double = 0
}

private func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = max(0, min(1, (x - a) / (b - a)))
    return t * t * (3 - 2 * t)
}

private func panGains(_ pan: Double) -> (Float, Float) {
    let a = (max(-1, min(1, pan)) + 1) * .pi / 4
    return (Float(cos(a)), Float(sin(a)))
}

// MARK: - The renderer

private struct Renderer {
    let spec: MusicSpec
    let fs = MusicGenerator.rate
    let n: Int
    let tempo: Double
    let key: Int
    let minor: Bool
    let drums: Bool
    let beat: Double
    let bar: Double
    var rng: SeededRandom
    /// When the final tonic chord begins (a bar line), and the fade at the end.
    let endBar: Int
    let finalStart: Double
    let fadeOut: Double

    init(spec: MusicSpec) {
        self.spec = spec
        let r = spec.resolved
        tempo = r.tempo; key = r.key; minor = r.minor; drums = r.drums
        n = max(1, Int((spec.length * fs).rounded()))
        beat = 60 / tempo
        bar = 4 * beat
        rng = SeededRandom(spec.seed)
        // The last bar line that leaves at least ~3 s (and at least one bar) for the final chord to ring out.
        let tail = max(3.0, bar)
        endBar = max(1, Int(floor((spec.length - tail) / bar)))
        finalStart = Double(endBar) * bar
        fadeOut = min(max(2.0, (spec.length - finalStart) * 0.7), spec.length * 0.4)
    }

    /// Arrangement density over time, 0…1.
    func intensity(_ t: Double) -> Double {
        var v = spec.intensity
        // Sparse intro, building over the first four bars.
        v *= 0.4 + 0.6 * smoothstep(0, 4 * bar, t)
        // Swell into each section start, settling over two bars.
        for s in spec.sections where s > bar {
            if t > s - bar && t <= s { v += 0.22 * smoothstep(s - bar, s, t) }
            else if t > s && t < s + 2 * bar { v += 0.22 * (1 - smoothstep(s, s + 2 * bar, t)) }
        }
        // A little less under speech.
        if spec.speech.contains(where: { $0.count == 2 && t >= $0[0] && t <= $0[1] }) { v -= 0.08 }
        // Thin out into the ending.
        if t >= finalStart { v *= 0.6 }
        return max(0, min(1, v))
    }

    mutating func render() -> StereoBuffer {
        let d = MusicGenerator.defaults(spec.mood)
        let prog = rng.pick(d.progressions)
        let bpc = d.barsPerChord

        // Chords per bar: the progression repeats; the final bar is the tonic.
        var chords: [(start: Double, end: Double, degree: Int)] = []
        var b = 0
        var i = 0
        while b < endBar {
            let len = min(bpc, endBar - b)
            chords.append((Double(b) * bar, Double(b + len) * bar, prog[i % prog.count]))
            b += len; i += 1
        }
        chords.append((finalStart, spec.length, 0))

        // Buses.
        var padL = [Float](repeating: 0, count: n), padR = padL
        var keysL = padL, keysR = padL
        var arpL = padL, arpR = padL
        var bassB = padL
        var drumL = padL, drumR = padL

        let mood = spec.mood.recipe
        let rich = mood == .calm || mood == .warm || mood == .tech
        var padPrev: [Int]?
        var keyPrev: [Int]?
        for (ci, c) in chords.enumerated() {
            let isFinal = ci == chords.count - 1
            let pcs = MusicGenerator.chord(degree: c.degree, key: key, minor: minor,
                                           seventh: rich && !isFinal, ninth: (mood == .uplifting || mood == .drive || isFinal) && c.degree == 0)
            // Pad: one long, overlapping note per chord tone.
            let padNotes = MusicGenerator.voice(pcs, lo: mood == .tech || mood == .pulse ? 50 : 52, previous: padPrev)
            padPrev = padNotes
            let padLen = (c.end - c.start) + (isFinal ? 0 : 0.6 * beat)
            for (k, m) in padNotes.enumerated() {
                let pan = padNotes.count > 1 ? -0.5 + Double(k) / Double(padNotes.count - 1) : 0
                renderPad(NoteEvent(start: c.start, length: padLen, midi: Double(m), velocity: 0.8, pan: pan),
                          attack: ci == 0 ? 2.5 : 1.1, release: isFinal ? max(0.5, spec.length - c.start - padLen) : 1.6,
                          l: &padL, r: &padR)
            }
            // Bass.
            let root = Double(36 + ((pcs[0] - 36) % 12 + 12) % 12)
            renderBassPattern(chordStart: c.start, chordEnd: c.end, root: root, fifth: root + 7, isFinal: isFinal, out: &bassB)
            // Keys / guitar / bells.
            let kn = MusicGenerator.voice(pcs, lo: mood == .warm ? 55 : 60, previous: keyPrev)
            keyPrev = kn
            renderKeysPattern(chordStart: c.start, chordEnd: c.end, notes: kn, isFinal: isFinal, l: &keysL, r: &keysR)
            // Arpeggio.
            if !isFinal { renderArp(chordStart: c.start, chordEnd: c.end, notes: kn, l: &arpL, r: &arpR) }
        }
        if drums { renderDrums(l: &drumL, r: &drumR) }

        // Pad: low-pass that opens with intensity, then a slow chorus.
        filterPad(&padL, &padR)
        chorus(&padL, &padR)
        // Arp: tempo-synced ping-pong echo.
        pingPong(&arpL, &arpR, delay: 0.75 * beat, feedback: 0.38, wet: 0.45)
        if mood == .uplifting || mood == .calm { pingPong(&keysL, &keysR, delay: 1.5 * beat, feedback: 0.25, wet: 0.22) }

        // Mix, with reverb sends.
        let lvl: (pad: Float, keys: Float, bass: Float, arp: Float, drum: Float) = {
            switch mood {
            case .calm: (0.60, 0.42, 0.42, 0.18, 0.0)
            case .uplifting: (0.48, 0.34, 0.48, 0.22, 0.42)
            case .tech: (0.46, 0.30, 0.50, 0.30, 0.40)
            case .warm: (0.42, 0.55, 0.44, 0.14, 0.32)
            case .pulse: (0.44, 0.26, 0.58, 0.26, 0.46)
            case .drive: (0.28, 0.40, 0.42, 0.40, 0.55)
            }
        }()
        var sendL = [Float](repeating: 0, count: n), sendR = sendL
        var outL = sendL, outR = sendL
        // The pad swells with the energy too (per 10 ms, smooth enough not to zip).
        var padGain = [Float](repeating: 1, count: n / 480 + 2)
        for k in padGain.indices { padGain[k] = Float(0.6 + 0.4 * intensity(Double(k) * 0.01)) }
        // Drive pumps everything but the drums with the kick: ducked on each beat, back up over most of it.
        let pumpDepth: Float = mood == .drive && drums ? 0.55 : 0
        let beatSamples = beat * fs
        for t in 0..<n {
            let pos = Float(t) / 480, k0 = Int(pos), fr = pos - Float(k0)
            var pump: Float = 1
            if pumpDepth > 0, Double(t) < finalStart * fs {
                let ph = Double(t).truncatingRemainder(dividingBy: beatSamples) / beatSamples
                pump = 1 - pumpDepth * Float(pow(1 - min(1, ph / 0.7), 2))
            }
            let pg = lvl.pad * (padGain[k0] * (1 - fr) + padGain[min(k0 + 1, padGain.count - 1)] * fr) * pump
            let pl = padL[t] * pg, pr = padR[t] * pg
            let kl = keysL[t] * lvl.keys * pump, kr = keysR[t] * lvl.keys * pump
            let al = arpL[t] * lvl.arp * pump, ar = arpR[t] * lvl.arp * pump
            let bs = bassB[t] * lvl.bass * (pumpDepth > 0 ? 0.35 + 0.65 * pump : 1)
            let dl = drumL[t] * lvl.drum, dr = drumR[t] * lvl.drum
            outL[t] = pl + kl + al + bs + dl
            outR[t] = pr + kr + ar + bs + dr
            sendL[t] = pl * 0.55 + kl * 0.5 + al * 0.6 + dl * 0.12
            sendR[t] = pr * 0.55 + kr * 0.5 + ar * 0.6 + dr * 0.12
        }
        var verb = StereoReverb(fs: fs, room: 0.86, damp: 0.2)
        var (wl, wr) = verb.process(left: sendL, right: sendR)
        // Keep the reverb out of the low end so the bed stays clear.
        Biquad.highPass(fs: fs, f: 220, q: 0.7).process(&wl)
        Biquad.highPass(fs: fs, f: 220, q: 0.7).process(&wr)
        let wet: Float = mood == .drive ? 0.45 : 0.9
        for t in 0..<n { outL[t] += wl[t] * wet; outR[t] += wr[t] * wet }

        // Master: clean the sub-lows and soften the top, end with a fade, then loudness and peak.
        for ch in [0, 1] {
            var x = ch == 0 ? outL : outR
            Biquad.highPass(fs: fs, f: 32, q: 0.7).process(&x)
            // A little air on top, a little less 300 Hz mud.
            Biquad.highShelf(fs: fs, f: 7000, gainDb: 2.5, q: 0.7).process(&x)
            Biquad.peak(fs: fs, f: 300, gainDb: mood == .drive ? -3.5 : -2, q: 0.8).process(&x)
            // Drive is crisp: presence where the plucks and claps snap.
            if mood == .drive { Biquad.peak(fs: fs, f: 3200, gainDb: 3.5, q: 0.7).process(&x) }
            if ch == 0 { outL = x } else { outR = x }
        }
        // Remove any DC offset.
        for ch in [0, 1] {
            var x = ch == 0 ? outL : outR
            var mean: Float = 0
            vDSP_meanv(x, 1, &mean, vDSP_Length(x.count))
            var neg = -mean
            vDSP_vsadd(x, 1, &neg, &x, 1, vDSP_Length(x.count))
            if ch == 0 { outL = x } else { outR = x }
        }
        // A short fade in (no click) and the fade out to silence exactly at the end.
        let fin = min(n, Int(0.02 * fs)), fo = min(n, Int(fadeOut * fs))
        for t in 0..<fin { let g = Float(t) / Float(fin); outL[t] *= g; outR[t] *= g }
        for k in 0..<fo {
            let g = Float(0.5 - 0.5 * cos(.pi * Double(k) / Double(fo)))
            outL[n - 1 - k] *= g; outR[n - 1 - k] *= g
        }
        var buf = StereoBuffer(left: outL, right: outR, sampleRate: fs)
        MusicLevels.normalize(&buf, lufs: spec.targetLUFS, ceilingDbTP: -1)
        return buf
    }

    // MARK: Layers

    /// Three detuned band-limited saws per note, panned apart.
    mutating func renderPad(_ e: NoteEvent, attack: Double, release: Double, l: inout [Float], r: inout [Float]) {
        let f = MusicGenerator.hz(e.midi)
        let detunes = [-9.0, 0.0, 8.0]
        let pans = [e.pan - 0.35, e.pan, e.pan + 0.35]
        let s0 = Int(e.start * fs)
        let total = Int((e.length + release) * fs)
        let a = max(1, Int(attack * fs)), relStart = Int(e.length * fs), rel = max(1, Int(release * fs))
        for (k, cents) in detunes.enumerated() {
            let inc = f * pow(2, cents / 1200) / fs
            var ph = rng.unit()
            let (gl, gr) = panGains(pans[k])
            let amp = Float(0.22 * e.velocity)
            for i in 0..<total {
                let idx = s0 + i
                if idx >= n { break }
                // Envelope: smooth attack, sustain, smooth release.
                var env = 1.0
                if i < a { env = 0.5 - 0.5 * cos(.pi * Double(i) / Double(a)) }
                if i >= relStart { env *= max(0, 0.5 + 0.5 * cos(.pi * min(1, Double(i - relStart) / Double(rel)))) }
                ph += inc
                if ph >= 1 { ph -= 1 }
                var s = 2 * ph - 1
                // PolyBLEP to keep the saw free of aliasing.
                if ph < inc { let x = ph / inc; s -= x + x - x * x - 1 } else if ph > 1 - inc { let x = (ph - 1) / inc; s -= x * x + x + x + 1 }
                let v = Float(s * env) * amp
                l[idx] += v * gl; r[idx] += v * gr
            }
        }
    }

    mutating func filterPad(_ l: inout [Float], _ r: inout [Float]) {
        var fl = SVFLowPass(), fr = SVFLowPass()
        let block = 32
        var t = 0
        let lfoPhase = rng.unit()
        while t < n {
            let sec = Double(t) / fs
            let lfo = sin(2 * .pi * (0.06 * sec + lfoPhase))
            let base: Double = spec.mood.recipe == .tech || spec.mood.recipe == .pulse ? 1000 : 1300
            let cutoff = base + 2800 * intensity(sec) + 300 * lfo
            fl.set(cutoff: cutoff, q: 0.7, fs: fs)
            fr.set(cutoff: cutoff * 1.04, q: 0.7, fs: fs)
            for i in t..<min(n, t + block) {
                l[i] = Float(fl.process(Double(l[i])))
                r[i] = Float(fr.process(Double(r[i])))
            }
            t += block
        }
    }

    func chorus(_ l: inout [Float], _ r: inout [Float]) {
        let base = 0.018 * fs, depth = 0.0035 * fs
        let maxD = Int(base + depth) + 4
        var bl = [Float](repeating: 0, count: maxD + 1), br = bl
        var w = 0
        let inL = l, inR = r
        for t in 0..<n {
            bl[w] = inL[t]; br[w] = inR[t]
            let sec = Double(t) / fs
            let dl = base + depth * sin(2 * .pi * 0.23 * sec)
            let dr = base + depth * sin(2 * .pi * 0.23 * sec + .pi / 2)
            func tap(_ buf: [Float], _ d: Double) -> Float {
                let pos = Double(w) - d
                var p = pos.truncatingRemainder(dividingBy: Double(buf.count))
                if p < 0 { p += Double(buf.count) }
                let i0 = Int(p), i1 = (i0 + 1) % buf.count
                let f = Float(p - Double(i0))
                return buf[i0] * (1 - f) + buf[i1] * f
            }
            l[t] = inL[t] * 0.7 + tap(bl, dl) * 0.45
            r[t] = inR[t] * 0.7 + tap(br, dr) * 0.45
            w += 1; if w > maxD { w = 0 }
        }
    }

    /// Ping-pong echo: the left line feeds the right, the right feeds back into the left; input darkened.
    func pingPong(_ l: inout [Float], _ r: inout [Float], delay: Double, feedback: Float, wet: Float) {
        let d = max(1, Int(delay * fs))
        var bl = [Float](repeating: 0, count: d), br = bl
        var i = 0
        var lp: Float = 0
        for t in 0..<n {
            let el = bl[i], er = br[i]
            lp = lp * 0.5 + (l[t] + r[t]) * 0.25
            bl[i] = lp + er * feedback
            br[i] = el * 0.92
            l[t] += el * wet; r[t] += er * wet
            i += 1; if i == d { i = 0 }
        }
    }

    /// Sine with a touch of second harmonic, gently saturated; mono.
    mutating func renderBassPattern(chordStart: Double, chordEnd: Double, root: Double, fifth: Double, isFinal: Bool, out: inout [Float]) {
        var hits: [(Double, Double, Double, Double)] = []  // start, length, midi, velocity
        let len = chordEnd - chordStart
        switch spec.mood.recipe {
        case .calm:
            hits = [(chordStart, len, root, 0.8)]
        case .warm:
            var t = chordStart
            while t < chordEnd - 0.01 {
                hits.append((t, 2 * beat * 0.95, root, 0.8))
                if t + 3 * beat < chordEnd && !isFinal { hits.append((t + 3 * beat, beat * 0.9, fifth - 12, 0.55)) }
                t += bar
            }
            if isFinal { hits = [(chordStart, len, root, 0.8)] }
        case .uplifting:
            var t = chordStart
            while t < chordEnd - 0.01 {
                hits.append((t, 1.4 * beat, root, 0.85))
                hits.append((t + 1.5 * beat, 0.9 * beat, root, 0.55))
                hits.append((t + 2.5 * beat, 1.4 * beat, root, 0.7))
                t += bar
            }
            if isFinal { hits = [(chordStart, len, root, 0.8)] }
        case .tech, .pulse:
            var t = chordStart
            var k = 0
            while t < chordEnd - 0.01 {
                let acc = k % 4 == 0 ? 0.85 : (k % 2 == 0 ? 0.62 : 0.5)
                hits.append((t, beat * 0.42, root, acc))
                t += beat / 2; k += 1
            }
            if isFinal { hits = [(chordStart, len, root, 0.8)] }
        case .drive:
            // Off the beat, between the kicks, an octave jump at the end of the bar.
            var t = chordStart
            while t < chordEnd - 0.01 {
                for k in 0..<4 { hits.append((t + (Double(k) + 0.5) * beat, beat * 0.4, k == 3 ? root + 12 : root, k == 0 ? 0.9 : 0.75)) }
                t += bar
            }
            if isFinal { hits = [(chordStart, len, root, 0.8)] }
        }
        for h in hits {
            let g = smoothstep(0.22, 0.38, intensity(h.0))
            if g < 0.01 { continue }
            let f = MusicGenerator.hz(h.2)
            let s0 = Int(h.0 * fs), dur = Int(h.1 * fs), rel = Int(0.09 * fs), a = Int(0.012 * fs)
            var ph = 0.0
            let inc = f / fs
            let amp = 0.55 * h.3 * g
            for i in 0..<(dur + rel) {
                let idx = s0 + i
                if idx >= n { break }
                var env = i < a ? Double(i) / Double(a) : 1
                if i >= dur { env *= 1 - Double(i - dur) / Double(rel) }
                // A slight decay keeps notes from droning.
                env *= 0.75 + 0.25 * exp(-Double(i) / fs / 0.6)
                ph += inc; if ph >= 1 { ph -= 1 }
                let s = sin(2 * .pi * ph) + 0.22 * sin(4 * .pi * ph)
                out[idx] += Float(tanh(1.3 * s * env) / 1.3 * amp)
            }
        }
    }

    mutating func renderKeysPattern(chordStart: Double, chordEnd: Double, notes: [Int], isFinal: Bool,
                                    l: inout [Float], r: inout [Float]) {
        var evs: [NoteEvent] = []
        let up = notes.map { Double($0) }
        let top = (up.last ?? 64) + 12
        func jitter() -> Double { rng.range(-0.008, 0.008) }
        switch spec.mood.recipe {
        case .calm:
            // A gentle rolled chord at the start of each chord, sometimes a high answer on beat 3.
            for (k, m) in up.prefix(4).enumerated() {
                evs.append(NoteEvent(start: chordStart + Double(k) * 0.045 + jitter(), length: 2.5 * beat, midi: m,
                                     velocity: 0.42 + rng.range(-0.05, 0.05), pan: -0.3 + 0.2 * Double(k)))
            }
            if !isFinal && rng.chance(0.6) {
                evs.append(NoteEvent(start: chordStart + 2 * beat + jitter(), length: 1.5 * beat,
                                     midi: rng.pick(Array(up.suffix(2))) + 12, velocity: 0.32, pan: 0.35))
            }
        case .uplifting:
            // Broken chord in eighths.
            let order = [0, 2, 1, 2, 3, 2, 1, 2].map { min($0, up.count - 1) }
            var t = chordStart, k = 0
            while t < chordEnd - 0.01 && !isFinal {
                let acc = k % 4 == 0 ? 0.45 : 0.3
                evs.append(NoteEvent(start: t + jitter(), length: beat * 0.9, midi: up[order[k % order.count]],
                                     velocity: acc + rng.range(-0.04, 0.04), pan: k % 2 == 0 ? -0.25 : 0.25))
                t += beat / 2; k += 1
            }
            if isFinal { for m in up { evs.append(NoteEvent(start: chordStart, length: 3 * beat, midi: m, velocity: 0.4)) } }
        case .tech:
            // A sparse bell motif: one or two notes per bar.
            var t = chordStart
            while t < chordEnd - 0.01 {
                evs.append(NoteEvent(start: t + jitter(), length: beat, midi: top, velocity: 0.3, pan: 0.3))
                if rng.chance(0.55) && !isFinal {
                    evs.append(NoteEvent(start: t + 2.5 * beat + jitter(), length: beat, midi: rng.pick(up) + 12, velocity: 0.24, pan: -0.3))
                }
                t += bar
            }
        case .warm:
            // Fingerpicked guitar: bass then a rolling pattern.
            let pattern: [(Double, Int)] = [(0, 0), (1, 2), (1.5, 3), (2, 1), (2.5, 3), (3, 2), (3.5, 1)]
            var t = chordStart
            while t < chordEnd - 0.01 {
                for (bt, idx) in pattern where !isFinal || bt == 0 {
                    let m = up[min(idx, up.count - 1)]
                    evs.append(NoteEvent(start: t + bt * beat + jitter(), length: 1.6 * beat, midi: m,
                                         velocity: (bt == 0 ? 0.62 : 0.45) + rng.range(-0.06, 0.06), pan: -0.2 + 0.1 * Double(idx)))
                }
                if isFinal { for m in up.dropFirst() { evs.append(NoteEvent(start: t + 0.06, length: 3 * beat, midi: m, velocity: 0.42)) } }
                t += bar
            }
        case .drive:
            // Short chord stabs on the and-of-two and the four, a pushed one into the next bar.
            var t = chordStart
            while t < chordEnd - 0.01 {
                let hitsAt: [Double] = isFinal ? [0] : [0, 1.5, 3, 3.75]
                for bt in hitsAt {
                    for (k, m) in up.prefix(4).enumerated() {
                        evs.append(NoteEvent(start: t + bt * beat + jitter(), length: isFinal ? 3 * beat : 0.35 * beat, midi: m,
                                             velocity: (bt == 0 ? 0.42 : 0.34) + rng.range(-0.03, 0.03), pan: -0.3 + 0.2 * Double(k)))
                    }
                }
                t += bar
            }
        case .pulse:
            var t = chordStart
            while t < chordEnd - 0.01 {
                if rng.chance(0.5) || isFinal {
                    evs.append(NoteEvent(start: t + beat * 1.5 + jitter(), length: beat * 0.5, midi: rng.pick(up) + 12, velocity: 0.26, pan: 0.2))
                }
                t += bar
            }
        }
        for e in evs {
            let g = isFinal ? 1 : smoothstep(0.32, 0.48, intensity(e.start))
            if g < 0.01 { continue }
            var e2 = e
            e2.velocity *= g
            switch spec.mood.recipe {
            case .warm: renderPluck(e2, l: &l, r: &r)
            case .tech, .pulse: renderFM(e2, ratio: 3.5, index: 1.6, indexDecay: 0.35, decay: 1.4, l: &l, r: &r)
            // Crisp electric-piano stabs: a bright attack that closes fast.
            case .drive: renderFM(e2, ratio: 1, index: 3.4, indexDecay: 0.09, decay: 0.45, l: &l, r: &r)
            default: renderFM(e2, ratio: 1, index: 2.0, indexDecay: 0.5, decay: 1.3, l: &l, r: &r)
            }
        }
    }

    /// Two-operator FM: an electric-piano (ratio 1) or a soft bell (ratio 3.5).
    func renderFM(_ e: NoteEvent, ratio: Double, index: Double, indexDecay: Double, decay: Double,
                  l: inout [Float], r: inout [Float]) {
        let f = MusicGenerator.hz(e.midi)
        let s0 = Int(e.start * fs)
        let rel = 0.35
        let total = Int((e.length + rel) * fs)
        let a = max(1, Int(0.004 * fs))
        let (gl, gr) = panGains(e.pan)
        let amp = 0.3 * e.velocity
        // Higher notes are a little quieter and shorter.
        let tilt = pow(2, -(e.midi - 60) / 36)
        var pc = 0.0, pm = 0.0
        let ic = f / fs, im = f * ratio / fs
        let relStart = Int(e.length * fs)
        for i in 0..<total {
            let idx = s0 + i
            if idx < 0 { continue }
            if idx >= n { break }
            let ts = Double(i) / fs
            var env = (i < a ? Double(i) / Double(a) : 1) * exp(-ts / (decay * tilt))
            if i >= relStart { env *= max(0, 1 - Double(i - relStart) / (rel * fs)) }
            let idxNow = index * (0.15 + 0.85 * exp(-ts / indexDecay)) * e.velocity
            pm += im; if pm >= 1 { pm -= 1 }
            pc += ic; if pc >= 1 { pc -= 1 }
            let s = sin(2 * .pi * pc + idxNow * sin(2 * .pi * pm))
            let v = Float(s * env * amp * tilt)
            l[idx] += v * gl; r[idx] += v * gr
        }
    }

    /// Karplus–Strong plucked string with a soft, low-passed excitation and fractional-delay tuning.
    mutating func renderPluck(_ e: NoteEvent, l: inout [Float], r: inout [Float]) {
        let f = MusicGenerator.hz(e.midi)
        let period = fs / f
        let size = Int(period) + 3
        // The delay line starts full of excitation: noise through a one-pole low-pass (a fingertip, not a pick).
        var line = [Double](repeating: 0, count: size)
        var lp = 0.0
        for i in 0..<size { lp = lp * 0.62 + Double(rng.bipolar()) * 0.38; line[i] = lp }
        let s0 = Int(e.start * fs)
        let total = Int((e.length + 0.4) * fs)
        let (gl, gr) = panGains(e.pan)
        let amp = 0.6 * e.velocity
        let relStart = Int(e.length * fs)
        var w = 0
        var prevRead = 0.0
        for i in 0..<total {
            let idx = s0 + i
            if idx >= n { break }
            // y[t] = loss · average of y[t − period] and the sample before it (read with linear interpolation).
            var p = Double(w) - period
            if p < 0 { p += Double(size) }
            let i0 = Int(p) % size, i1 = (i0 + 1) % size
            let fr = p - floor(p)
            let read = line[i0] * (1 - fr) + line[i1] * fr
            let y = 0.997 * 0.5 * (read + prevRead)
            prevRead = read
            line[w] = y
            w += 1; if w == size { w = 0 }
            var env = min(1, Double(i) / (0.002 * fs))
            if i >= relStart { env *= max(0, 1 - Double(i - relStart) / (0.4 * fs)) }
            let v = Float(y * env * amp)
            l[idx] += v * gl; r[idx] += v * gr
        }
    }

    mutating func renderArp(chordStart: Double, chordEnd: Double, notes: [Int], l: inout [Float], r: inout [Float]) {
        let step: Double
        switch spec.mood.recipe {
        case .tech, .drive: step = beat / 4
        case .pulse: step = beat / 2
        default: step = beat / 2
        }
        let pool = notes.map { Double($0) + 12 } + notes.prefix(2).map { Double($0) + 24 }
        let pattern = [0, 1, 2, 3, 4, 3, 2, 1].map { min($0, pool.count - 1) }
        var t = chordStart, k = 0
        while t < chordEnd - 0.01 {
            let g = spec.mood.recipe == .drive ? smoothstep(0.3, 0.45, intensity(t)) : smoothstep(0.48, 0.66, intensity(t))
            if g > 0.01 {
                let acc = k % 4 == 0 ? 1.0 : 0.7
                let e = NoteEvent(start: t, length: step * 0.8, midi: pool[pattern[k % pattern.count]],
                                  velocity: 0.35 * acc * g, pan: k % 2 == 0 ? -0.15 : 0.15)
                // Drive's plucks are short and glassy (FM at a 2:1 ratio); the rest use the soft mallet.
                if spec.mood.recipe == .drive { renderFM(e, ratio: 2, index: 2.6, indexDecay: 0.05, decay: 0.16, l: &l, r: &r) }
                else { renderSoftPluck(e, l: &l, r: &r) }
            }
            t += step; k += 1
        }
    }

    /// Sine plus a little third harmonic, fast attack, short decay.
    func renderSoftPluck(_ e: NoteEvent, l: inout [Float], r: inout [Float]) {
        let f = MusicGenerator.hz(e.midi)
        let s0 = Int(e.start * fs), total = Int((e.length + 0.25) * fs)
        let (gl, gr) = panGains(e.pan)
        let a = max(1, Int(0.003 * fs))
        var ph = 0.0
        let inc = f / fs
        for i in 0..<total {
            let idx = s0 + i
            if idx >= n { break }
            let ts = Double(i) / fs
            let env = (i < a ? Double(i) / Double(a) : 1) * exp(-ts / 0.22)
            ph += inc; if ph >= 1 { ph -= 1 }
            // Odd harmonics fading faster than the fundamental: a soft mallet.
            let bright = exp(-ts / 0.08)
            let s = sin(2 * .pi * ph) + (0.3 * sin(6 * .pi * ph) + 0.15 * sin(10 * .pi * ph)) * bright
            let v = Float(s * env * 0.3 * e.velocity)
            l[idx] += v * gl; r[idx] += v * gr
        }
    }

    mutating func renderDrums(l: inout [Float], r: inout [Float]) {
        let mood = spec.mood.recipe
        var kick = [Float](repeating: 0, count: n)
        var shaker = [Float](repeating: 0, count: n)
        var clap = [Float](repeating: 0, count: n)
        var t = 0.0
        var b = 0
        while t < finalStart - 0.01 {
            let g = mood == .drive ? smoothstep(0.3, 0.42, intensity(t)) : smoothstep(0.52, 0.7, intensity(t))
            if g > 0.01 && mood == .drive {
                // Four on the floor, claps on two and four, open hats off the beat, quiet closed sixteenths.
                for k in 0..<4 { addKick(at: t + Double(k) * beat, velocity: 0.95 * g, punch: true, into: &kick) }
                if intensity(t) > 0.45 { for k in [1.0, 3.0] { addClap(at: t + k * beat, velocity: 0.8 * g, into: &clap) } }
                for s in 0..<16 {
                    let pos = t + Double(s) * beat / 4 + rng.range(-0.003, 0.003)
                    if s % 4 == 2 { addShaker(at: pos, velocity: 0.75 * g, short: false, into: &shaker) }
                    else if s % 4 != 0 { addShaker(at: pos, velocity: (0.28 + rng.range(-0.04, 0.04)) * g, short: true, into: &shaker) }
                }
            } else if g > 0.01 {
                // Kick: soft, on the beats the mood wants.
                let kicks: [Double] = mood == .pulse ? [0, 1, 2, 3] : (mood == .uplifting ? [0, 2] : [0, 2.5])
                for k in kicks { addKick(at: t + k * beat, velocity: 0.75 * g, into: &kick) }
                // Shaker / hats in eighths (sixteenths for tech), accented off the beat.
                let sub = mood == .tech ? 4 : 2
                for s in 0..<(4 * sub) {
                    let pos = t + Double(s) * beat / Double(sub)
                    let off = s % sub != 0
                    let v = (off ? 0.55 : 0.32) * g + rng.range(-0.05, 0.05)
                    addShaker(at: pos + rng.range(-0.004, 0.004), velocity: max(0, v), short: mood == .tech || mood == .pulse, into: &shaker)
                }
            }
            t += bar; b += 1
        }
        Biquad.highPass(fs: fs, f: 5500, q: 0.7).process(&shaker)
        Biquad.lowPass(fs: fs, f: 11000, q: 0.7).process(&shaker)
        if mood == .drive {
            Biquad.highPass(fs: fs, f: 700, q: 0.7).process(&clap)
            Biquad.peak(fs: fs, f: 2200, gainDb: 5, q: 0.9).process(&clap)
            Biquad.lowPass(fs: fs, f: 8000, q: 0.7).process(&clap)
            Biquad.lowPass(fs: fs, f: 12000, q: 0.7).process(&shaker)
        }
        let hat: Float = mood == .drive ? 0.6 : 1
        for i in 0..<n {
            l[i] += kick[i] + shaker[i] * 0.85 * hat + clap[i] * 0.95
            r[i] += kick[i] + shaker[i] * hat + clap[i] * 1.0
        }
    }

    /// A clap: three quick noise bursts and a short tail.
    mutating func addClap(at start: Double, velocity: Double, into out: inout [Float]) {
        let s0 = Int(start * fs), total = Int(0.22 * fs)
        for i in 0..<total {
            let idx = s0 + i
            if idx < 0 { continue }
            if idx >= n { break }
            let ts = Double(i) / fs
            var env = exp(-ts / 0.055)
            for b in [0.0, 0.011, 0.022] where ts >= b { env += 0.8 * exp(-(ts - b) / 0.004) }
            out[idx] += rng.bipolar() * Float(env * 0.2 * velocity)
        }
    }

    func addKick(at start: Double, velocity: Double, punch: Bool = false, into out: inout [Float]) {
        let s0 = Int(start * fs), total = Int(0.4 * fs)
        var ph = 0.0
        for i in 0..<total {
            let idx = s0 + i
            if idx < 0 { continue }
            if idx >= n { break }
            let ts = Double(i) / fs
            let f = punch ? 50 + 110 * exp(-ts / 0.022) : 46 + 70 * exp(-ts / 0.028)
            ph += f / fs
            let env = min(1, ts / 0.002) * exp(-ts / (punch ? 0.2 : 0.16))
            // A punchy kick is driven into a soft clip, with a short click on top.
            let body = punch ? tanh(1.8 * sin(2 * .pi * ph)) / tanh(1.8) : sin(2 * .pi * ph)
            let click = punch ? exp(-ts / 0.0015) * 0.35 : 0
            out[idx] += Float((body * env + click) * 0.5 * velocity)
        }
    }

    mutating func addShaker(at start: Double, velocity: Double, short: Bool, into out: inout [Float]) {
        let s0 = Int(start * fs), total = Int((short ? 0.05 : 0.09) * fs)
        let decay = short ? 0.012 : 0.03
        for i in 0..<total {
            let idx = s0 + i
            if idx < 0 { continue }
            if idx >= n { break }
            let ts = Double(i) / fs
            let env = min(1, ts / 0.004) * exp(-ts / decay)
            out[idx] += rng.bipolar() * Float(env * 0.22 * velocity)
        }
    }
}

// MARK: - Levels

enum MusicLevels {
    /// ITU-R BS.1770 integrated loudness of a stereo pair (channel energies summed), LUFS.
    static func integrated(_ l: [Float], _ r: [Float], fs: Double) -> Double {
        let block = Int(0.4 * fs), hop = Int(0.1 * fs)
        guard l.count >= block, l.count == r.count else { return -.infinity }
        func kweight(_ x: [Float]) -> [Float] {
            var y = x
            Biquad.highShelf(fs: fs, f: 1681.9744509555319, gainDb: 3.99984385397, q: 0.7071752369554193).process(&y)
            Biquad.highPass(fs: fs, f: 38.13547087613982, q: 0.5003270373253953).process(&y)
            return y
        }
        let yl = kweight(l), yr = kweight(r)
        var z: [Double] = []
        var start = 0
        while start + block <= yl.count {
            var a: Float = 0, b: Float = 0
            yl.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + start, 1, &a, vDSP_Length(block)) }
            yr.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + start, 1, &b, vDSP_Length(block)) }
            z.append(Double(a + b))
            start += hop
        }
        func lufs(_ v: Double) -> Double { -0.691 + 10 * log10(max(v, 1e-20)) }
        let abs = z.filter { lufs($0) > -70 }
        guard !abs.isEmpty else { return -.infinity }
        let rel = lufs(abs.reduce(0, +) / Double(abs.count)) - 10
        let gated = abs.filter { lufs($0) > rel }
        guard !gated.isEmpty else { return -.infinity }
        return lufs(gated.reduce(0, +) / Double(gated.count))
    }

    static func truePeak(_ b: StereoBuffer) -> Double { max(DSP.truePeakDb(b.left), DSP.truePeakDb(b.right)) }

    /// Bring a stereo buffer to `lufs`, then hold true peaks under `ceilingDbTP` with a linked limiter.
    static func normalize(_ b: inout StereoBuffer, lufs: Double, ceilingDbTP: Double) {
        let now = integrated(b.left, b.right, fs: b.sampleRate)
        if now.isFinite { b.applyGain(db: lufs - now) }
        limit(&b, ceilingDb: ceilingDbTP - 0.3)
        // Inter-sample peaks can still poke over: take the last fraction of a dB off the whole bed.
        let tp = truePeak(b)
        if tp > ceilingDbTP { b.applyGain(db: ceilingDbTP - tp - 0.05) }
    }

    /// Linked look-ahead limiter: one gain for both channels, so the image doesn't shift.
    static func limit(_ b: inout StereoBuffer, ceilingDb: Double, lookaheadMs: Double = 5, releaseMs: Double = 120) {
        guard max(DSP.peak(b.left), DSP.peak(b.right)) > DSP.dbToGain(ceilingDb) else { return }
        let n = b.count
        let L = max(1, Int(lookaheadMs * 0.001 * b.sampleRate))
        let ceilG = DSP.dbToGain(ceilingDb)
        var absx = [Float](repeating: 0, count: n + L)
        for i in 0..<n { absx[i] = max(abs(b.left[i]), abs(b.right[i])) }
        var env = [Float](repeating: 0, count: n)
        vDSP_vswmax(absx, 1, &env, 1, vDSP_Length(n), vDSP_Length(L))
        let rc = DSP.coef(releaseMs, b.sampleRate)
        var g = [Float](repeating: 1, count: n)
        var prev: Float = 1
        for i in 0..<n {
            let need = env[i] > ceilG ? ceilG / env[i] : 1
            prev = min(need, 1 - (1 - prev) * rc)
            g[i] = prev
        }
        var acc = Double(L)
        var hist = [Float](repeating: 1, count: L)
        for i in 0..<n {
            acc += Double(g[i]) - Double(hist[i % L])
            hist[i % L] = g[i]
            let avg = Float(acc / Double(L))
            b.left[i] = max(-ceilG, min(ceilG, b.left[i] * avg))
            b.right[i] = max(-ceilG, min(ceilG, b.right[i] * avg))
        }
    }
}
