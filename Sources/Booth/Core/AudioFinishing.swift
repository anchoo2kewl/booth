import Accelerate
import Foundation

// Finishing the soundtrack, shared by every mode: a slow leveler that evens out loud and quiet stretches, fades,
// background music looped to length and ducked under the voice, and a final peak guard. Noise removal and the
// loudness target stay in the voice chain (Processor), which runs before this. The settings live in the project's
// "finish" document with the caption style and export choices.

struct LevelerSettings: Codable, Hashable {
    var enabled = false
    /// Short-term level (RMS over `windowMs`) the leveler steers toward, dBFS.
    var targetDb = -20.0
    var maxGainDb = 12.0
    var maxCutDb = 12.0
    var windowMs = 400.0
    /// Seconds to pull a loud stretch down / bring a quiet one up (10→90%).
    var attack = 0.6
    var release = 2.0
    /// Below this the leveler holds its gain (pauses aren't pumped up).
    var gateDb = -50.0
}

struct DuckSettings: Codable, Hashable {
    var enabled = true
    /// How much louder the music is when nobody speaks (it sits at its balance under the voice and rises by this in pauses).
    var depthDb = 3.0
    /// Seconds to duck once the voice starts / to recover once it stops (10→90%).
    var attack = 0.15
    var release = 0.8
    /// The duck holds this long after the voice stops, so short pauses don't pump the music.
    var hold = 0.35
    /// While the voice speaks, the music's speech band (300 Hz–4 kHz) goes down this much more, dB, so the music
    /// can stay full (its lows and highs) without covering words; 0 = off.
    var speechBandDb = 6.0

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let z = DuckSettings()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? z.enabled
        depthDb = try c.decodeIfPresent(Double.self, forKey: .depthDb) ?? z.depthDb
        attack = try c.decodeIfPresent(Double.self, forKey: .attack) ?? z.attack
        release = try c.decodeIfPresent(Double.self, forKey: .release) ?? z.release
        hold = try c.decodeIfPresent(Double.self, forKey: .hold) ?? z.hold
        speechBandDb = try c.decodeIfPresent(Double.self, forKey: .speechBandDb) ?? z.speechBandDb
    }
}

struct MusicSettings: Codable, Hashable {
    /// The MediaSource on the timeline's music track, if any.
    var sourceID: String?
    /// Gain on the music file, dB, when `autoBalance` is off.
    var gainDb = -20.0
    /// Set the bed from the voice (MusicMix): while the voice speaks, the music as heard (ducked) sits `bedDb` LU
    /// under it; in the pauses it comes back up by the duck's depth. Stored as "underVoiceDb": an older project's
    /// "bedDb" meant the bed before ducking, so it isn't read (it gets this default, a level people find balanced).
    var autoBalance = true
    var bedDb = -12.0
    /// A gentle dip on the music in the voice's presence band (around 3 kHz), dB; 0 = off.
    var voiceDipDb = -3.0
    /// Seconds into the music file to start from.
    var startOffset = 0.0
    var loop = true
    var fadeIn = 1.0
    var fadeOut = 2.5
    var duck = DuckSettings()
    /// The generator spec, when the bed was made in Booth (so it can be re-rolled or follow edits).
    var generated: MusicSpec?
    /// Tempo, when known: loops are cut on whole bars.
    var bpm: Double?
    /// Seconds of the track to use from `startOffset` (that section loops); nil = to its end.
    var loopLength: Double?
    /// Crossfade where a loop wraps round, seconds (longer hides the seam on a snippet of a song).
    var loopCrossfade = 0.05
    /// Where in the film the music comes in and stops (it fades in and out there); nil end = the film's end.
    var startAt = 0.0
    var endAt: Double?
    /// Tone: a high shelf above about 5 kHz, dB (− darker, + brighter).
    var toneDb = 0.0
    /// Stereo width: 0 = mono, 1 = as recorded, up to 1.5 = wider.
    var width = 1.0
    /// Where a YouTube snippet came from (shown with the music and in credits).
    var youtube: YouTubeClip?

    enum CodingKeys: String, CodingKey {
        case sourceID, gainDb, autoBalance, bedDb = "underVoiceDb", voiceDipDb, startOffset, loop, fadeIn, fadeOut, duck, generated, bpm
        case loopLength, loopCrossfade, startAt, endAt, toneDb, width, youtube
    }

    init() {}
    // Projects saved before a setting existed keep working (each falls back to its default).
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let z = MusicSettings()
        sourceID = try c.decodeIfPresent(String.self, forKey: .sourceID)
        gainDb = try c.decodeIfPresent(Double.self, forKey: .gainDb) ?? z.gainDb
        autoBalance = try c.decodeIfPresent(Bool.self, forKey: .autoBalance) ?? z.autoBalance
        bedDb = try c.decodeIfPresent(Double.self, forKey: .bedDb) ?? z.bedDb
        voiceDipDb = try c.decodeIfPresent(Double.self, forKey: .voiceDipDb) ?? z.voiceDipDb
        startOffset = try c.decodeIfPresent(Double.self, forKey: .startOffset) ?? z.startOffset
        loop = try c.decodeIfPresent(Bool.self, forKey: .loop) ?? z.loop
        fadeIn = try c.decodeIfPresent(Double.self, forKey: .fadeIn) ?? z.fadeIn
        fadeOut = try c.decodeIfPresent(Double.self, forKey: .fadeOut) ?? z.fadeOut
        duck = try c.decodeIfPresent(DuckSettings.self, forKey: .duck) ?? z.duck
        generated = try c.decodeIfPresent(MusicSpec.self, forKey: .generated)
        bpm = try c.decodeIfPresent(Double.self, forKey: .bpm)
        loopLength = try c.decodeIfPresent(Double.self, forKey: .loopLength)
        loopCrossfade = try c.decodeIfPresent(Double.self, forKey: .loopCrossfade) ?? z.loopCrossfade
        startAt = try c.decodeIfPresent(Double.self, forKey: .startAt) ?? z.startAt
        endAt = try c.decodeIfPresent(Double.self, forKey: .endAt)
        toneDb = try c.decodeIfPresent(Double.self, forKey: .toneDb) ?? z.toneDb
        width = try c.decodeIfPresent(Double.self, forKey: .width) ?? z.width
        youtube = try c.decodeIfPresent(YouTubeClip.self, forKey: .youtube)
    }
}

/// A section of a YouTube video used as music: which video, from where, how long.
struct YouTubeClip: Codable, Hashable {
    var url: String
    var title: String
    var start: Double
    var length: Double
}

/// Per-project finishing: audio, captions and export choices. Stored in `documents["finish"]`.
struct FinishSettings: Codable, Hashable {
    var leveler = LevelerSettings()
    var fadeIn = 0.0
    var fadeOut = 0.0
    var music = MusicSettings()
    /// The finished mix's loudness, LUFS (−14 is what YouTube and most platforms play at); the peak guard keeps it
    /// under −1 dBTP.
    var masterLUFS = -14.0
    static let masterRange = -24.0 ... -9.0
    enum CaptionSource: String, Codable, CaseIterable { case script, transcript }
    var captionSource = CaptionSource.transcript
    var captionStyle = CaptionStyle()
    var export = ExportSettings()

    static let documentKey = "finish"


    static func of(_ p: Project) -> FinishSettings {
        Lenient.decode(p.documents?[documentKey], default: FinishSettings())
    }

    static func save(_ s: FinishSettings, to p: inout Project) { try? p.setDocument(documentKey, s) }
}

enum TrackRoles {
    /// Background music for finishing.
    static let music = "music"
}

// MARK: - Effects

/// Evens out loud and quiet stretches with a slowly moving gain toward a target level.
struct LevelerEffect: AudioEffect {
    var settings: LevelerSettings
    var name: String { "Leveler" }

    func process(_ input: AudioBuffer) throws -> AudioBuffer {
        var out = input
        out.samples = Self.gainCurve(input.samples, fs: input.sampleRate, s: settings).applied(to: input.samples)
        return out
    }

    /// Gain per 10 ms block, smoothed with separate attack and release.
    static func gainCurve(_ x: [Float], fs: Double, s: LevelerSettings) -> BlockGain {
        let hop = max(1, Int(0.01 * fs))
        let n = x.count / hop
        guard n > 0 else { return BlockGain(hop: hop, db: []) }
        // Energy per block, then a centred moving average over the window.
        var energy = [Double](repeating: 0, count: n)
        x.withUnsafeBufferPointer { p in
            for i in 0..<n {
                var ms: Float = 0
                vDSP_measqv(p.baseAddress! + i * hop, 1, &ms, vDSP_Length(hop))
                energy[i] = Double(ms)
            }
        }
        let w = max(1, Int(s.windowMs / 10)), half = w / 2
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + energy[i] }
        let att = DuckMath.coef(s.attack, blocksPerSecond: 100), rel = DuckMath.coef(s.release, blocksPerSecond: 100)
        var g = [Double](repeating: 0, count: n)
        var cur = 0.0
        var started = false
        for i in 0..<n {
            let a = max(0, i - half), b = min(n, i + half + 1)
            let level = 10 * log10(max((prefix[b] - prefix[a]) / Double(b - a), 1e-12))
            if level > s.gateDb {
                let want = max(-s.maxCutDb, min(s.maxGainDb, s.targetDb - level))
                if !started { cur = want; started = true }
                let c = want < cur ? att : rel
                cur = want + (cur - want) * c
            }
            g[i] = cur
        }
        // Before the first loud enough block, use the first gain found.
        if let first = g.firstIndex(where: { $0 != 0 }) { for i in 0..<first { g[i] = g[first] } }
        return BlockGain(hop: hop, db: g)
    }
}

/// A gain in dB per block of `hop` samples, applied with linear interpolation between block centres.
struct BlockGain {
    var hop: Int
    var db: [Double]

    func applied(to x: [Float]) -> [Float] {
        guard !db.isEmpty else { return x }
        var out = x
        let lin = db.map { Float(pow(10, $0 / 20)) }
        for i in 0..<x.count {
            let pos = (Double(i) - Double(hop) / 2) / Double(hop)
            let k = max(0, min(lin.count - 1, Int(pos.rounded(.down))))
            let k2 = min(lin.count - 1, k + 1)
            let f = Float(max(0, min(1, pos - Double(k))))
            out[i] *= lin[k] * (1 - f) + lin[k2] * f
        }
        return out
    }
}

/// Fade in from silence and out to silence (raised-cosine curves).
struct FadeEffect: AudioEffect {
    var fadeIn: Double
    var fadeOut: Double
    var name: String { "Fade" }

    func process(_ input: AudioBuffer) throws -> AudioBuffer {
        var out = input
        Self.apply(&out.samples, fs: input.sampleRate, fadeIn: fadeIn, fadeOut: fadeOut)
        return out
    }

    static func apply(_ x: inout [Float], fs: Double, fadeIn: Double, fadeOut: Double) {
        let a = min(x.count, Int(max(0, fadeIn) * fs)), b = min(x.count, Int(max(0, fadeOut) * fs))
        for i in 0..<a { x[i] *= Float(0.5 - 0.5 * cos(.pi * Double(i) / Double(a))) }
        for i in 0..<b { x[x.count - 1 - i] *= Float(0.5 - 0.5 * cos(.pi * Double(i) / Double(b))) }
    }
}

enum DuckMath {
    /// One-pole coefficient per block for a 10→90% rise of `seconds`.
    static func coef(_ seconds: Double, blocksPerSecond: Double) -> Double {
        guard seconds > 0 else { return 0 }
        let tau = seconds / 2.197
        return exp(-1 / (tau * blocksPerSecond))
    }
}

enum Ducker {
    /// Voice activity per 10 ms block: above the voice's own noise floor by 10 dB (and above −50 dBFS), held for
    /// `hold` seconds after it stops.
    static func activity(_ voice: [Float], fs: Double, hold: Double) -> [Bool] {
        let hop = max(1, Int(0.01 * fs))
        let env = Transcriber.envelope(voice, hop: hop).map { DSP.gainToDb($0) }
        guard !env.isEmpty else { return [] }
        let sorted = env.sorted()
        let floor = sorted[sorted.count / 10]
        let thr = max(floor + 10, -50)
        var out = env.map { $0 > thr }
        let h = Int(hold * 100)
        var last = -1_000_000
        for i in out.indices {
            if out[i] { last = i } else if i - last <= h { out[i] = true }
        }
        return out
    }

    /// Duck gain (dB per 10 ms block) for music under `voice`.
    static func gain(voice: [Float], fs: Double, s: DuckSettings, blocks: Int) -> BlockGain {
        let act = activity(voice, fs: fs, hold: s.hold)
        let att = DuckMath.coef(s.attack, blocksPerSecond: 100), rel = DuckMath.coef(s.release, blocksPerSecond: 100)
        var g = [Double](repeating: 0, count: blocks)
        var cur = 0.0
        for i in 0..<blocks {
            let want = i < act.count && act[i] ? -s.depthDb : 0
            cur = want + (cur - want) * (want < cur ? att : rel)
            g[i] = cur
        }
        return BlockGain(hop: max(1, Int(0.01 * fs)), db: g)
    }

    static func duck(music: [Float], voice: [Float], fs: Double, s: DuckSettings) -> [Float] {
        guard s.enabled else { return music }
        let hop = max(1, Int(0.01 * fs))
        return gain(voice: voice, fs: fs, s: s, blocks: music.count / hop + 1).applied(to: music)
    }
}

// MARK: - The finishing pass

enum AudioFinishing {
    /// Music from `source` at `fs`, looped (with a short crossfade at each seam) or trimmed to `length` samples.
    static func musicBed(_ src: [Float], length: Int, loop: Bool, fs: Double, crossfade: Double = 0.05) -> [Float] {
        guard !src.isEmpty, length > 0 else { return [Float](repeating: 0, count: max(0, length)) }
        if !loop || src.count >= length {
            var out = Array(src.prefix(length))
            if out.count < length { out += [Float](repeating: 0, count: length - out.count) }
            return out
        }
        // equal-power crossfade at each wrap (so a section of a song loops without a dip or a click)
        let xf = max(1, min(Int(crossfade * fs), src.count / 3))
        var out = [Float](repeating: 0, count: length)
        var pos = 0
        while pos < length {
            for i in 0..<src.count where pos + i < length {
                var v = src[i]
                if pos > 0 && i < xf { v *= Float(sin(Double(i) / Double(xf) * .pi / 2)) }
                if i >= src.count - xf { v *= Float(cos(Double(i - (src.count - xf)) / Double(xf) * .pi / 2)) }
                out[pos + i] += v
            }
            pos += src.count - xf
        }
        return out
    }

    /// The finished soundtrack, mono (see `mix` for the stereo version every export uses).
    static func finish(voice: AudioBuffer, music: [Float]?, settings s: FinishSettings) throws -> AudioBuffer {
        let m = music.map { StereoBuffer(left: $0, right: $0, sampleRate: voice.sampleRate) }
        return AudioBuffer(samples: try mix(voice: voice, music: m, settings: s).out.mono, sampleRate: voice.sampleRate)
    }

    /// The project's music bed source (mono at `rate`), if one is set.
    static func music(_ p: Project, settings s: FinishSettings, rate: Double) throws -> [Float]? {
        guard let id = s.music.sourceID, let src = p.timeline.source(id) else { return nil }
        return try AudioMixer.load(src, project: p, rate: rate)
    }

    /// Finish a project's soundtrack (no-op when nothing in its finish settings touches audio).
    static func finish(_ voice: AudioBuffer, project p: Project) throws -> AudioBuffer {
        let s = FinishSettings.of(p)
        return try finish(voice: voice, music: try music(p, settings: s, rate: voice.sampleRate), settings: s)
    }

    /// Add (or replace) the project's background music: a source on the music track spanning the timeline.
    static func setMusic(_ url: URL, in p: inout Project) async throws {
        let id = "music-\(UUID().uuidString.prefix(8))"
        var src = try await MediaSource.probe(url, id: id, relativeTo: p.dir)
        src.kind = .audio
        p.timeline.upsert(src)
        let dur = p.timeline.duration
        p.timeline.withTrack(role: TrackRoles.music, kind: .audio, name: "Music") { t in
            t.clips = [Clip(id: id, source: id, start: 0, end: dur, label: url.deletingPathExtension().lastPathComponent)]
            // The music track is mixed by AudioFinishing (looped and ducked), not as a plain track.
            t.muted = true
        }
        var s = FinishSettings.of(p)
        s.music.sourceID = id
        s.music.generated = nil
        s.music.startOffset = 0
        FinishSettings.save(s, to: &p)
        p.timeline.sources.removeAll { $0.id.hasPrefix("music-") && $0.id != id }
    }

    static func removeMusic(from p: inout Project) {
        p.timeline.tracks.removeAll { $0.role == TrackRoles.music }
        p.timeline.sources.removeAll { $0.id.hasPrefix("music-") }
        var s = FinishSettings.of(p)
        s.music.sourceID = nil
        s.music.generated = nil
        FinishSettings.save(s, to: &p)
        p.credits.removeAll { $0.role == "music" }
    }
}

// MARK: - Lenient decoding

/// Decode settings saved by an older build: the stored JSON is laid over the defaults, so fields added since are
/// filled in instead of failing the whole decode.
enum Lenient {
    static func decode<T: Codable>(_ stored: JSONValue?, default d: T) -> T {
        guard let stored, let base = try? JSONValue(encoding: d) else { return d }
        return (try? merge(base, stored).decode(T.self)) ?? d
    }

    static func merge(_ base: JSONValue, _ over: JSONValue) -> JSONValue {
        guard case let .object(b) = base, case let .object(o) = over else { return over }
        var out = b
        for (k, v) in o { out[k] = out[k].map { merge($0, v) } ?? v }
        return .object(out)
    }
}
