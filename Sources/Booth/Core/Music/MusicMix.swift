import Foundation

// Mixing music under a voice-over: the finished stereo soundtrack every export uses, auto-balance (the bed sits a
// set number of LU under the voice while it speaks), a dip in the voice's presence band so words stay clear, ducking,
// and a report that says how the two sit together, with a short preview to listen to.

/// The finished mix and its parts, at the final scale.
struct FinishedMix {
    var out: StereoBuffer
    /// The voice as mixed (levelled, final gain), mono (it sits in the centre).
    var voice: [Float]
    var musicL: [Float]
    var musicR: [Float]
    /// The gain put on the music before ducking, dB.
    var bedGainDb: Double
    /// The bed's loudness as mixed (after its gain, before fades and ducking), LUFS.
    var bedLUFS: Double?
}

extension AudioFinishing {
    /// The finished stereo soundtrack: `voice` levelled and centred, `music` (stereo) trimmed or looped to length,
    /// dipped around 3 kHz, faded, ducked (and its speech band ducked further while the voice speaks), set against
    /// the voice as heard (auto-balance or a fixed gain); the whole mix brought to the master loudness, master
    /// fades, and a −1 dBTP peak guard.
    static func mix(voice: AudioBuffer, music: StereoBuffer?, settings s: FinishSettings) throws -> FinishedMix {
        var v = voice
        let fs = voice.sampleRate
        let target = s.masterLUFS
        if s.leveler.enabled { v = try LevelerEffect(settings: s.leveler).process(v) }
        let n = v.samples.count
        var L = v.samples, R = v.samples
        var mL = [Float](repeating: 0, count: n), mR = mL
        var bedGain = 0.0
        var bedLUFS: Double?
        if let music, music.count > 0, n > 0 {
            let src = MusicMix.loopable(music, startOffset: s.music.startOffset, bpm: s.music.bpm, length: s.music.loopLength)
            // where it plays in the film: from startAt to endAt (fades happen at those ends)
            let a = max(0, min(n, Int(s.music.startAt * fs))), z = max(a, min(n, Int((s.music.endAt ?? Double(n) / fs) * fs)))
            var bl = musicBed(src.left, length: z - a, loop: s.music.loop, fs: fs, crossfade: s.music.loopCrossfade)
            var br = musicBed(src.right, length: z - a, loop: s.music.loop, fs: fs, crossfade: s.music.loopCrossfade)
            MusicMix.shape(&bl, &br, fs: fs, toneDb: s.music.toneDb, width: s.music.width)
            if z > a {
                FadeEffect.apply(&bl, fs: fs, fadeIn: s.music.fadeIn, fadeOut: s.music.fadeOut)
                FadeEffect.apply(&br, fs: fs, fadeIn: s.music.fadeIn, fadeOut: s.music.fadeOut)
            }
            mL = [Float](repeating: 0, count: a) + bl + [Float](repeating: 0, count: n - z)
            mR = [Float](repeating: 0, count: a) + br + [Float](repeating: 0, count: n - z)
            if s.music.voiceDipDb < -0.1 {
                Biquad.peak(fs: fs, f: 3000, gainDb: s.music.voiceDipDb, q: 0.9).process(&mL)
                Biquad.peak(fs: fs, f: 3000, gainDb: s.music.voiceDipDb, q: 0.9).process(&mR)
            }
            // the bed's own loudness before ducking (at unity; the gain is added below)
            let b0 = MusicLevels.integrated(mL, mR, fs: fs)
            if s.music.duck.enabled {
                let blocks = n / max(1, Int(0.01 * fs)) + 1
                let g = Ducker.gain(voice: v.samples, fs: fs, s: s.music.duck, blocks: blocks)
                mL = g.applied(to: mL); mR = g.applied(to: mR)
                if s.music.duck.speechBandDb > 0.1 {
                    var band = s.music.duck
                    band.depthDb = s.music.duck.speechBandDb
                    let gb = Ducker.gain(voice: v.samples, fs: fs, s: band, blocks: blocks)
                    MusicMix.duckSpeechBand(&mL, gain: gb, fs: fs)
                    MusicMix.duckSpeechBand(&mR, gain: gb, fs: fs)
                }
            }
            // ducking doesn't depend on the music's level, so the gain can be set from the music as it'll be heard
            bedGain = s.music.autoBalance ? MusicMix.autoGain(voice: v.samples, musicL: mL, musicR: mR, fs: fs, bedDb: s.music.bedDb)
                                          : s.music.gainDb
            DSP.applyGain(&mL, db: bedGain); DSP.applyGain(&mR, db: bedGain)
            bedLUFS = b0.isFinite ? b0 + bedGain : nil
            for i in 0..<n { L[i] += mL[i]; R[i] += mR[i] }
        }
        var vOut = v.samples
        if target.isFinite {
            let now = MusicLevels.integrated(L, R, fs: fs)
            if now.isFinite {
                let g = max(-24, min(24, target - now))
                DSP.applyGain(&L, db: g); DSP.applyGain(&R, db: g)
                DSP.applyGain(&mL, db: g); DSP.applyGain(&mR, db: g)
                DSP.applyGain(&vOut, db: g)
                bedGain += g
                bedLUFS = bedLUFS.map { $0 + g }
            }
        }
        FadeEffect.apply(&L, fs: fs, fadeIn: s.fadeIn, fadeOut: s.fadeOut)
        FadeEffect.apply(&R, fs: fs, fadeIn: s.fadeIn, fadeOut: s.fadeOut)
        var out = StereoBuffer(left: L, right: R, sampleRate: fs)
        if MusicLevels.truePeak(out) > -1 { MusicLevels.limit(&out, ceilingDb: -1.3, lookaheadMs: 5, releaseMs: 80) }
        return FinishedMix(out: out, voice: vOut, musicL: mL, musicR: mR, bedGainDb: bedGain, bedLUFS: bedLUFS)
    }

    /// The project's music as stereo at `rate`, if any is set.
    static func musicStereo(_ p: Project, settings s: FinishSettings, rate: Double) throws -> StereoBuffer? {
        guard let id = s.music.sourceID, let src = p.timeline.source(id) else { return nil }
        let url = src.url(in: p.dir)
        if let b = try? MusicIO.loadStereo(url, rate: rate) { return b }
        // Anything AVAudioFile can't open (audio inside a movie, say): the mono decode.
        let m = try AudioMixer.load(src, project: p, rate: rate)
        return StereoBuffer(left: m, right: m, sampleRate: rate)
    }

    /// Finish a project's soundtrack in stereo (the voice duplicated when finishing doesn't touch audio).
    static func finishStereo(_ voice: AudioBuffer, project p: Project) throws -> StereoBuffer {
        let s = FinishSettings.of(p)
        return try mix(voice: voice, music: try musicStereo(p, settings: s, rate: voice.sampleRate), settings: s).out
    }
}

/// How the voice and the music sit together.
struct MixReport: Codable {
    /// Voice loudness while speaking (as heard, both channels), LUFS.
    var voiceLUFS: Double?
    /// The music bed's own loudness after its gain, before ducking, LUFS.
    var musicBedLUFS: Double?
    var musicUnderSpeechLUFS: Double?
    var musicInGapsLUFS: Double?
    /// Music bed relative to the voice, LU (the auto-balance target is `bedDb`).
    var bedVsVoice: Double?
    /// Voice above the music while speaking, LU.
    var voiceOverMusic: Double?
    /// How far the music drops while speaking, against the bed as set, dB.
    var duckDb: Double?
    var mixLUFS: Double
    var truePeak: Double
    /// Worst 10% of speech: voice over music in 300 Hz–4 kHz, dB.
    var maskingMarginDb: Double?
    var masking: Bool
    var bedGainDb: Double
    var duration: Double
    var notes: [String]

    var brief: String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "–" }
        return "voice \(f(voiceLUFS)) LUFS, bed \(f(musicBedLUFS)) (\(f(bedVsVoice)) LU vs voice), under speech \(f(musicUnderSpeechLUFS)), gaps \(f(musicInGapsLUFS)), voice over music \(f(voiceOverMusic)) LU, ducks \(f(duckDb)) dB, mix \(f(mixLUFS)) LUFS, TP \(f(truePeak)) dBTP, masking margin \(f(maskingMarginDb)) dB\(masking ? " (MASKING)" : "")"
            + (notes.isEmpty ? "" : " — " + notes.joined(separator: "; "))
    }
}

enum MusicMix {
    /// The source trimmed past `startOffset`, and to whole bars when the tempo is known (so loops land on a bar).
    /// Tone (a high shelf) and stereo width on the bed.
    static func shape(_ l: inout [Float], _ r: inout [Float], fs: Double, toneDb: Double, width: Double) {
        if abs(toneDb) > 0.1 {
            Biquad.highShelf(fs: fs, f: 5000, gainDb: toneDb, q: 0.7).process(&l)
            Biquad.highShelf(fs: fs, f: 5000, gainDb: toneDb, q: 0.7).process(&r)
        }
        if abs(width - 1) > 0.01 {
            let w = Float(max(0, min(1.5, width)))
            for i in 0..<min(l.count, r.count) {
                let m = (l[i] + r[i]) / 2, sd = (l[i] - r[i]) / 2 * w
                l[i] = m + sd; r[i] = m - sd
            }
        }
    }

    /// The part of the track that plays: from `startOffset`, `length` seconds of it (all of it when nil), cut on
    /// whole bars when the tempo is known.
    static func loopable(_ m: StereoBuffer, startOffset: Double, bpm: Double?, length: Double? = nil) -> StereoBuffer {
        let off = max(0, min(m.count - 1, Int(startOffset * m.sampleRate)))
        let end = length.map { min(m.count, off + max(Int(0.5 * m.sampleRate), Int($0 * m.sampleRate))) } ?? m.count
        var l = Array(m.left[off..<end]), r = Array(m.right[off..<end])
        if let bpm, bpm > 30 {
            let barN = Int(4 * 60 / bpm * m.sampleRate)
            let whole = (l.count / barN) * barN
            if whole >= barN * 2 { l = Array(l.prefix(whole)); r = Array(r.prefix(whole)) }
        }
        return StereoBuffer(left: l, right: r, sampleRate: m.sampleRate)
    }

    /// Voice loudness over speech only (10 ms blocks the ducker counts as voice), as heard in both channels.
    static func speechLoudness(_ voice: [Float], fs: Double) -> Double {
        let hop = max(1, Int(0.01 * fs))
        let act = Ducker.activity(voice, fs: fs, hold: 0)
        var x: [Float] = []
        x.reserveCapacity(voice.count)
        for (i, on) in act.enumerated() where on {
            let a = i * hop, b = min(voice.count, a + hop)
            if a < b { x.append(contentsOf: voice[a..<b]) }
        }
        return MusicLevels.integrated(x, x, fs: fs)
    }

    /// Gain that puts the music (as it'll be heard, ducked) `bedDb` LU under the voice while it speaks. With no
    /// speech, against the voice's loudness overall.
    static func autoGain(voice: [Float], musicL: [Float], musicR: [Float], fs: Double, bedDb: Double) -> Double {
        let hop = max(1, Int(0.01 * fs))
        let act = Ducker.activity(voice, fs: fs, hold: 0)
        var vx: [Float] = [], lx: [Float] = [], rx: [Float] = []
        for (i, on) in act.enumerated() where on {
            let a = i * hop, b = min(voice.count, musicL.count, a + hop)
            if a < b { vx.append(contentsOf: voice[a..<b]); lx.append(contentsOf: musicL[a..<b]); rx.append(contentsOf: musicR[a..<b]) }
        }
        var v = MusicLevels.integrated(vx, vx, fs: fs), m = MusicLevels.integrated(lx, rx, fs: fs)
        if !v.isFinite || !m.isFinite { v = MusicLevels.integrated(voice, voice, fs: fs); m = MusicLevels.integrated(musicL, musicR, fs: fs) }
        guard v.isFinite, m.isFinite else { return -20 }
        return max(-60, min(30, v + bedDb - m))
    }

    /// Duck only the music's speech band (300 Hz–4 kHz) by `gain`: the band is split off without phase shift
    /// (filtered forward and back), so what's left adds back exactly where the gain is 0 dB.
    static func duckSpeechBand(_ x: inout [Float], gain: BlockGain, fs: Double) {
        var band = x
        for _ in 0..<2 {
            Biquad.highPass(fs: fs, f: 300, q: 0.7).process(&band)
            Biquad.lowPass(fs: fs, f: 4000, q: 0.7).process(&band)
            band.reverse()
        }
        let ducked = gain.applied(to: band)
        for i in 0..<min(x.count, band.count) { x[i] += ducked[i] - band[i] }
    }

    static func report(_ fm: FinishedMix, settings s: FinishSettings) -> MixReport {
        let fs = fm.out.sampleRate
        let hop = max(1, Int(0.01 * fs))
        // "Speaking" is what the ducker hears (voice activity with its hold). Steady speech is well into a run (past
        // the duck's attack); a gap is well after one (past the hold and release), so ramps don't blur either.
        let act = Ducker.activity(fm.voice, fs: fs, hold: s.music.duck.hold)
        let settle = Int(max(0.3, s.music.duck.attack * 3) * 100), recover = Int(max(0.5, s.music.duck.release * 2.5) * 100)
        var steady = [Bool](repeating: false, count: act.count), gap = steady
        var run = 0, since = Int.max / 2
        for i in act.indices {
            if act[i] { run += 1; since = 0 } else { run = 0; since += 1 }
            steady[i] = act[i] && run > settle
            gap[i] = !act[i] && since > recover
        }
        // Gaps also need to be clear of the next speech (the duck's attack starts as the voice does).
        var next = Int.max / 2
        for i in act.indices.reversed() {
            if act[i] { next = 0 } else { next += 1 }
            if next < settle / 2 { gap[i] = false }
        }
        func pick(_ x: [Float], _ mask: [Bool]) -> [Float] {
            var o: [Float] = []
            for (i, on) in mask.enumerated() where on {
                let a = i * hop, b = min(x.count, a + hop)
                if a < b { o.append(contentsOf: x[a..<b]) }
            }
            return o
        }
        func lufs(_ l: [Float], _ r: [Float]) -> Double? { let v = MusicLevels.integrated(l, r, fs: fs); return v.isFinite ? v : nil }
        let hasMusic = fm.musicL.contains { $0 != 0 }
        let voice = speechLoudness(fm.voice, fs: fs)
        let voiceLUFS = voice.isFinite ? voice : nil
        let under = hasMusic ? lufs(pick(fm.musicL, steady), pick(fm.musicR, steady)) : nil
        let gaps = hasMusic ? lufs(pick(fm.musicL, gap), pick(fm.musicR, gap)) : nil
        let bed = hasMusic ? fm.bedLUFS : nil
        // Masking: per 50 ms of steady speech at speaking level (within 15 dB of the median), voice vs music in
        // 300 Hz–4 kHz; the worst tenth of those blocks.
        var margin: Double?
        if hasMusic {
            func band(_ x: [Float]) -> [Float] {
                var y = x
                Biquad.highPass(fs: fs, f: 300, q: 0.7).process(&y)
                Biquad.lowPass(fs: fs, f: 4000, q: 0.7).process(&y)
                return y
            }
            let vb = band(fm.voice), lb = band(fm.musicL), rb = band(fm.musicR)
            let blk = Int(0.05 * fs)
            var rows: [(v: Double, m: Double)] = []
            var i = 0
            while i + blk <= vb.count {
                let k = i / hop
                if k < steady.count && steady[k] {
                    var ve = 0.0, me = 0.0
                    for j in i..<(i + blk) { ve += Double(vb[j] * vb[j]); me += Double(lb[j] * lb[j] + rb[j] * rb[j]) * 0.5 }
                    rows.append((10 * log10(max(ve / Double(blk), 1e-20)), 10 * log10(max(me / Double(blk), 1e-20))))
                }
                i += blk
            }
            let median = rows.map(\.v).sorted().percentile(0.5) ?? -120
            let diffs = rows.filter { $0.v > median - 15 }.map { $0.v - $0.m }.sorted()
            margin = diffs.percentile(0.1)
        }
        let mixL = MusicLevels.integrated(fm.out.left, fm.out.right, fs: fs)
        let tp = MusicLevels.truePeak(fm.out)
        var notes: [String] = []
        let masking = (margin ?? 99) < 12
        if masking { notes.append("music competes with the voice in the speech band: lower the bed or duck deeper") }
        if let u = under, let v = voiceLUFS, v - u < 7 { notes.append("the music is close to the voice while it speaks (8–16 LU under is typical)") }
        if let u = under, let v = voiceLUFS, v - u > 26 { notes.append("the music is barely audible under the voice") }
        if tp > -0.9 { notes.append("true peak over −1 dBTP") }
        if !hasMusic { notes.append("no music in the project") }
        return MixReport(voiceLUFS: voiceLUFS, musicBedLUFS: bed, musicUnderSpeechLUFS: under, musicInGapsLUFS: gaps,
                         bedVsVoice: zip2(bed, voiceLUFS).map { $0 - $1 }, voiceOverMusic: zip2(voiceLUFS, under).map { $0 - $1 },
                         duckDb: zip2(bed, under).map { $0 - $1 },
                         mixLUFS: mixL, truePeak: tp, maskingMarginDb: margin, masking: masking, bedGainDb: fm.bedGainDb,
                         duration: fm.out.duration, notes: notes)
    }

    private static func zip2(_ a: Double?, _ b: Double?) -> (Double, Double)? {
        guard let a, let b else { return nil }
        return (a, b)
    }

    // MARK: Projects

    /// The voice the export mixes music under: Booth's processed take (or its takes), a Stage recording's sound, or
    /// every unmuted audio track.
    static func voice(_ p: Project, rate: Double = 48000) throws -> AudioBuffer {
        if p.processedIsCurrent { return AudioIO.resample(try AudioIO.load(p.processedURL), to: rate) }
        if p.hasComposite { return AudioIO.resample(try AudioIO.load(p.compositeURL), to: rate) }
        if StageProject.isStage(p) { return try StageCompositor.make(p).renderAudio(p, rate: rate) }
        return try StandardCompositor().renderAudio(p, rate: rate)
    }

    static func finished(_ p: Project, rate: Double = 48000) throws -> FinishedMix {
        let s = FinishSettings.of(p)
        let v = try voice(p, rate: rate)
        return try AudioFinishing.mix(voice: v, music: try AudioFinishing.musicStereo(p, settings: s, rate: rate), settings: s)
    }

    static func report(_ p: Project) throws -> MixReport {
        try report(finished(p), settings: FinishSettings.of(p))
    }

    /// The music alone as it'll sit in the finished mix, for playback beside the take (ducked under the take, or as
    /// it is with no voice). Cached in the project's previews folder per settings, music and take.
    static func playbackBed(_ p: Project, ducked: Bool) throws -> URL? {
        let s = FinishSettings.of(p)
        guard let id = s.music.sourceID, let src = p.timeline.source(id) else { return nil }
        let take = ducked && p.hasComposite ? ((try? FileManager.default.attributesOfItem(atPath: p.compositeURL.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0 : 0
        let key = "\((try? JSONEncoder().encode(s.music)).map { String(decoding: $0, as: UTF8.self) } ?? "")|\(src.path)|\(take)|\(p.videoDuration)"
        let dir = p.dir.appendingPathComponent("previews", isDirectory: true)
        let url = dir.appendingPathComponent(String(format: "bed-%08x.wav", UInt32(truncatingIfNeeded: key.utf8.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) })))
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rate = 48000.0
        let voice = ducked && p.hasComposite ? try MusicMix.voice(p, rate: rate)
                                             : AudioBuffer(samples: [Float](repeating: 0, count: Int(p.videoDuration * rate)), sampleRate: rate)
        let fm = try AudioFinishing.mix(voice: voice, music: try AudioFinishing.musicStereo(p, settings: s, rate: rate), settings: s)
        // older beds for this project go (one per setting would pile up)
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where f.lastPathComponent.hasPrefix("bed-") { try? FileManager.default.removeItem(at: f) }
        try MusicIO.saveWAV(StereoBuffer(left: fm.musicL, right: fm.musicR, sampleRate: rate), to: url, format: .float32)
        return url
    }

    /// What Booth plays back: the finished mix over the take at `voice` (master level, leveler, fades, and the music
    /// when `music`), so playback sounds like the export and the music is balanced against the take that plays.
    /// Cached in the project's previews folder per settings and take.
    static func playbackMix(_ p: Project, voice url: URL, music: Bool) throws -> URL {
        var s = FinishSettings.of(p)
        if !music { s.music.sourceID = nil }
        let src = s.music.sourceID.flatMap { p.timeline.source($0) }
        let mtime = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\((try? JSONEncoder().encode(s)).map { String(decoding: $0, as: UTF8.self) } ?? "")|\(url.path)|\(mtime)|\(src?.path ?? "")|\(p.videoDuration)"
        let dir = p.dir.appendingPathComponent("previews", isDirectory: true)
        let out = dir.appendingPathComponent(String(format: "play-%08x.wav", UInt32(truncatingIfNeeded: key.utf8.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) })))
        if FileManager.default.fileExists(atPath: out.path) { return out }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rate = 48000.0
        let voice = AudioIO.resample(try AudioIO.load(url), to: rate)
        let fm = try AudioFinishing.mix(voice: voice, music: try AudioFinishing.musicStereo(p, settings: s, rate: rate), settings: s)
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent.hasPrefix("play-") || f.lastPathComponent.hasPrefix("bed-") { try? FileManager.default.removeItem(at: f) }
        try MusicIO.saveWAV(fm.out, to: out, format: .float32)
        return out
    }

    /// A short listen: the finished mix from `from` to `to` as an AAC file in the project's previews folder.
    static func preview(_ p: Project, from: Double, to: Double) throws -> URL {
        let fm = try finished(p)
        let fs = fm.out.sampleRate
        let a = max(0, min(fm.out.count, Int(from * fs))), b = max(a, min(fm.out.count, Int(to * fs)))
        guard b > a else { throw MusicIOError.unreadable("empty range") }
        let slice = StereoBuffer(left: Array(fm.out.left[a..<b]), right: Array(fm.out.right[a..<b]), sampleRate: fs)
        let dir = p.dir.appendingPathComponent("previews", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wav = dir.appendingPathComponent(".mix-\(UUID().uuidString.prefix(6)).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        try MusicIO.saveWAV(slice, to: wav, format: .float32)
        let out = dir.appendingPathComponent(String(format: "mix-%.1f-%.1f.m4a", from, to))
        try? FileManager.default.removeItem(at: out)
        try Blocking.run { try await MediaEncoder.audioOnly(wav, to: out, duration: slice.duration, progress: nil) }
        return out
    }

    /// The generator spec for a project: its length, sections at chapter gaps and speech under its lines.
    static func spec(for p: Project, base: MusicSpec = MusicSpec()) -> MusicSpec {
        var s = base
        s.length = max(4, p.timeline.duration)
        let cues = MusicSpec.cues(from: p.lines.map { ($0.start, $0.finish) })
        s.sections = cues.sections
        s.speech = cues.speech
        return s
    }

    /// Use a file as the project's music (keeping its credit when its licence needs one).
    static func use(_ url: URL, in p: inout Project, bpm: Double? = nil) async throws {
        try await AudioFinishing.setMusic(url, in: &p)
        var s = FinishSettings.of(p)
        s.music.bpm = bpm ?? MusicLibrary.index([url.deletingLastPathComponent()]).first { $0.path == url.path }?.bpm
        FinishSettings.save(s, to: &p)
        p.credits.removeAll { $0.role == "music" }
        if let lic = LicenseInfo.read(for: url), lic.needsCredit { p.credits.append(lic.credit) }
    }

    /// Generate a bed for the project (rendered once into its music folder) and use it.
    static func useGenerated(_ spec: MusicSpec, in p: inout Project) async throws {
        let url = try MusicGenerator.file(spec, in: p.dir.appendingPathComponent("music", isDirectory: true))
        try await AudioFinishing.setMusic(url, in: &p)
        var s = FinishSettings.of(p)
        s.music.generated = spec
        s.music.bpm = spec.resolved.tempo
        // A generated bed already has its own fade-out and ending.
        s.music.loop = true
        s.music.fadeOut = min(s.music.fadeOut, 0.5)
        FinishSettings.save(s, to: &p)
        p.credits.removeAll { $0.role == "music" }
    }

    /// The credits file written beside an export, when the project has any credits.
    static func creditsText(_ p: Project) -> String? {
        guard !p.credits.isEmpty else { return nil }
        return "Credits for \(p.title)\n\n" + p.credits.map { c in
            "\(c.role.capitalized): \(c.attribution)" + (c.url.map { "\n  \($0)" } ?? "") + (c.licenseURL.map { "\n  Licence: \($0)" } ?? "")
        }.joined(separator: "\n\n") + "\n"
    }
}
