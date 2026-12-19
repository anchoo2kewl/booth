import AppKit
import AVFoundation
import CoreImage
import Foundation
import ImageIO

// `Booth finish-test <out-dir> [booth-project]`: headless checks of the shared finishing layer (captions,
// edit-by-transcript, leveler, ducking, export presets, GIF, burned captions). With a Booth project id (run it
// against a copy via BOOTH_PROJECTS_DIR), also exports that project with its script burned in as captions.

extension Blocking {
    /// `run` for a closure that can't throw.
    static func runUnthrowing<T>(_ f: @escaping () async -> T) -> T { (try? run { await f() })! }
}

enum FinishTests {
    nonisolated(unsafe) static var failed = false
    static func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
    static func info(_ s: String) { print("INFO " + s) }
    static func f(_ x: Double, _ d: Int = 2) -> String { String(format: "%.\(d)f", x) }

    static func run(_ a: [String]) {
        guard let dir = a.first else { print("usage: Booth finish-test <out-dir> [booth-project]"); exit(2) }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        captions(out)
        transcriptEdits()
        leveler()
        ducking()
        do {
            try exports(out)
            try stageCuts(out)
            if a.count > 1 { try boothExport(a[1], out: out) }
        } catch {
            check(false, "exports: \(error.localizedDescription)")
        }
        print(failed ? "SOME FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }

    // MARK: Captions

    /// A known transcript: three sentences, a long pause, a comma-heavy run and one very long sentence.
    static let transcript: [TimedWord] = {
        let text = "Your agent is a service account that takes orders from anyone. You already have rules for those. "
            + "Each one gets its own account, and only the access it needs. || "
            + "So what we do is check every action before it runs, and we keep a record of each one, and the record is "
            + "evidence for eight controls that your auditors already check every single quarter of the year."
        var out: [TimedWord] = []
        var t = 0.5
        for tok in text.split(separator: " ") {
            if tok == "||" { t += 1.4; continue }
            let d = 0.12 + 0.045 * Double(tok.count)
            out.append(TimedWord(w: String(tok), s: t, e: t + d))
            t += d + (tok.last.map { ".,".contains($0) } ?? false ? 0.25 : 0.06)
        }
        return out
    }()

    static func captions(_ out: URL) {
        let r = CaptionRules()
        let caps = Captions.segment(transcript, rules: r)
        info("\(transcript.count) words → \(caps.count) captions: " + caps.map { "[\(f($0.start))–\(f($0.end))] \($0.text)" }.joined(separator: " | "))
        let wrapped = caps.map { Captions.wrap($0.text, maxChars: r.maxCharsPerLine) }
        check(wrapped.allSatisfy { $0.count <= r.maxLines && $0.allSatisfy { $0.count <= r.maxCharsPerLine } },
              "every caption fits \(r.maxLines) lines of \(r.maxCharsPerLine) chars (longest line \(wrapped.flatMap { $0 }.map(\.count).max() ?? 0))")
        check(zip(caps, caps.dropFirst()).allSatisfy { $0.end <= $1.start - r.gap + 1e-9 }, "captions never overlap (gap ≥ \(r.gap) s)")
        check(caps.allSatisfy { $0.end - $0.start >= r.minDuration - 1e-9 || $0.words.count == 1 }, "each caption is up ≥ \(r.minDuration) s")
        check(caps.allSatisfy { ($0.words.last!.end - $0.words.first!.start) <= r.maxDuration + 1e-9 }, "no caption's speech runs over \(r.maxDuration) s")
        let spansPause = caps.contains { c in zip(c.words, c.words.dropFirst()).contains { $1.start - $0.end > r.pauseBreak } }
        check(!spansPause, "no caption spans a pause > \(r.pauseBreak) s")
        check(caps.contains { $0.words.last?.text == "anyone." }, "a caption ends at the first sentence end")
        check(caps.flatMap(\.words).count == transcript.count, "every word lands in exactly one caption")

        let srt = Captions.srt(caps)
        let back = LineImport.subtitles(srt, duration: 100)
        check(back.count == caps.count && zip(back, caps).allSatisfy { abs($0.start - $1.start) < 0.001 && abs($0.finish - $1.end) < 0.001 && $0.text == $1.text },
              "SRT round-trips (\(back.count) cues, times to the millisecond, text intact)")
        check(srt.hasPrefix("1\n00:00:00,500 --> "), "SRT cue format")
        let vtt = Captions.vtt(caps)
        let vback = LineImport.subtitles(vtt, duration: 100)
        check(vtt.hasPrefix("WEBVTT\n\n00:00:00.500 --> ") && vback.count == caps.count, "VTT header, cue format and round trip")
        try? srt.write(to: out.appendingPathComponent("captions.srt"), atomically: true, encoding: .utf8)
        try? vtt.write(to: out.appendingPathComponent("captions.vtt"), atomically: true, encoding: .utf8)

        var c = caps[0]
        let times = c.words.map(\.start)
        c.setText(c.text.replacingOccurrences(of: "anyone.", with: "anybody."))
        check(c.words.map(\.start) == times && c.start == caps[0].start && c.end == caps[0].end, "fixing a word keeps every word's timing")
        c.setText("Your agent takes orders from anyone at all, really.")
        check(c.start == caps[0].start && c.end == caps[0].end && abs(c.words.last!.end - c.end) < 1e-9 && c.words.count == 9,
              "rewriting a caption keeps its start and end, spreading the new words across it")

        let lines = [ScriptLine(n: 1, start: 0.5, finish: 4.4, onScreen: "", text: "Your agent is a service account that'll take orders from anyone.", original: ""),
                     ScriptLine(n: 2, start: 5, finish: 11.8, onScreen: "", text: "You already have rules for those. Each one gets its own account, and only the access it needs, reviewed by a human.", original: "")]
        let fromScript = Captions.fromLines(lines)
        check(fromScript.count >= 3 && fromScript.allSatisfy { c in lines.contains { $0.start - 1e-9 <= c.start && c.end <= $0.finish + 1e-9 } },
              "captions from script stay inside their lines (\(fromScript.count) captions from 2 lines)")
    }

    // MARK: Edit by transcript

    static func transcriptEdits() {
        func w(_ s: String, _ a: Double, _ b: Double, _ p: Double? = nil) -> TimedWord { TimedWord(w: s, s: a, e: b, p: p) }
        let words = [w("So", 0.5, 0.7), w("um", 0.75, 1.0), w("I", 1.3, 1.4), w("think,", 1.45, 1.8), w("like,", 2.0, 2.25),
                     w("we", 2.45, 2.6), w("should,", 2.65, 3.0), w("you", 3.2, 3.3), w("know,", 3.3, 3.55), w("ship", 3.75, 4.0),
                     w("it.", 4.05, 4.3), w("I", 6.8, 6.9), w("like", 6.95, 7.2), w("it.", 7.25, 7.5), w("Actually", 7.9, 8.3, 0.31),
                     w("yes.", 8.4, 8.7)]
        let fill = TranscriptEdit.fillers(words)
        let names = fill.sorted().map { words[$0].w }
        check(names == ["um", "like,", "you", "know,", "Actually"],
              "fillers: um, a set-off 'like', 'you know', an unsure 'actually'; not 'So' or 'I like it' (got \(names))")
        let cuts = TranscriptEdit.removeFillers(words)
        let kept = TranscriptEdit.apply(cuts, to: words)
        check(kept.map(\.w) == ["So", "I", "think,", "we", "should,", "ship", "it.", "I", "like", "it.", "yes."],
              "removing the fillers leaves the other words (\(cuts.count) cuts)")
        check(cuts.allSatisfy { c in !words.enumerated().contains { i, x in !fill.contains(i) && x.s < c.end && c.start < x.e } },
              "no cut touches a kept word")
        let kw = kept
        check(zip(kw, kw.dropFirst()).allSatisfy { $1.s - $0.e < 0.6 || $1.w == "I" }, "pauses after removals stay natural (none over 0.6 s added)")

        let pauses = TranscriptEdit.tightenPauses(words, longerThan: 1.0, to: 0.4)
        check(pauses.count == 1 && abs(pauses[0].start - 4.5) < 1e-9 && abs(pauses[0].end - 6.6) < 1e-9,
              "a 2.5 s pause tightened to 0.4 s: cut \(pauses.map { "\(f($0.start))–\(f($0.end))" })")
        let tightened = TranscriptEdit.apply(pauses, to: words)
        check(abs((tightened[11].s - tightened[10].e) - 0.4) < 1e-9, "the pause is 0.4 s after the cut")

        // Ripple delete on a timeline.
        var tl = Timeline(sources: [MediaSource(id: "v", kind: .video, path: "/x.mov")], tracks: [], duration: 10)
        tl.withTrack(role: TrackRole.picture, kind: .video, name: "Picture") { $0.clips = [Clip(id: "p", source: "v", start: 0, end: 10)] }
        tl.withTrack(role: "zoom", kind: .effect, name: "Zoom") { $0.clips = [Clip(id: "z", start: 4, end: 6)] }
        tl.withTrack(role: "note", kind: .text, name: "Notes") { $0.clips = [Clip(id: "n", start: 1, end: 5, text: TextBody(text: "n"))] }
        Captions.write([Caption(id: "c", start: 1, end: 5, words: [CaptionWord(text: "a", start: 1, end: 1.5), CaptionWord(text: "b", start: 2.2, end: 2.6),
                                                                  CaptionWord(text: "c", start: 3.5, end: 4)])], to: &tl)
        let ranges = tl.timelineRanges(for: [CutRange(start: 2, end: 3, reason: "t")], through: TrackRole.picture)
        tl.rippleDelete(ranges, except: ["zoom"])
        let pic = tl.track(role: TrackRole.picture)!.clips
        check(pic.count == 2 && pic[0].end == 2 && pic[1].start == 2 && pic[1].end == 9 && pic[1].sourceIn == 3 && tl.duration == 9,
              "ripple delete splits the picture (0–2 | 2–9 from source 3 s), timeline 9 s")
        check(tl.track(role: "zoom")!.clips[0].start == 4, "tracks on the recording's clock are left alone")
        let note = tl.track(role: "note")!.clips[0]
        check(note.start == 1 && note.end == 4, "a text clip across the cut shortens (1–4)")
        // Captions split at the cut like media (their words are on the clip's own clock).
        let capWords = Captions.read(tl).flatMap(\.words)
        check(capWords.map(\.text) == ["a", "c"] && abs(capWords[1].start - 2.5) < 1e-9, "caption words in the cut go, later ones move up")
    }

    // MARK: Audio

    /// Noise shaped like speech (syllable-rate bursts) at a level, for `seconds`.
    static func speechLike(_ seconds: Double, db: Double, fs: Double, seed: UInt64) -> [Float] {
        var g = SystemRandomNumberGenerator()
        _ = seed
        let n = Int(seconds * fs)
        let amp = Float(pow(10, db / 20)) * 1.6
        var lp: Float = 0
        return (0..<n).map { i in
            let t = Double(i) / fs
            let env = Float(max(0, sin(2 * .pi * 4 * t))) // ~4 syllables/s
            lp += 0.3 * (Float.random(in: -1...1, using: &g) - lp)
            return lp * amp * 2 * env
        }
    }

    static func levels(_ x: [Float], fs: Double, windowMs: Double = 400) -> [Double] {
        let hop = Int(windowMs / 1000 * fs)
        return stride(from: 0, to: x.count - hop, by: hop).map { i in
            let rms = sqrt(x[i..<i + hop].reduce(0) { $0 + Double($1 * $1) } / Double(hop))
            return 20 * log10(max(rms, 1e-9))
        }
    }

    static func sd(_ v: [Double]) -> Double {
        let m = v.reduce(0, +) / Double(v.count)
        return sqrt(v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count))
    }

    static func leveler() {
        let fs = 48000.0
        var x: [Float] = []
        for k in 0..<8 { x += speechLike(4, db: k % 2 == 0 ? -12 : -32, fs: fs, seed: UInt64(k)) }
        let s = LevelerSettings(enabled: true, targetDb: -20, maxGainDb: 15, maxCutDb: 12)
        let y = (try? LevelerEffect(settings: s).process(AudioBuffer(samples: x, sampleRate: fs)).samples) ?? x
        // Compare the middles of each 4 s section (the leveler needs a moment to move).
        func sectionMeans(_ v: [Float]) -> [Double] {
            (0..<8).map { k in
                let a = Int((Double(k) * 4 + 1.5) * fs), b = Int((Double(k) * 4 + 3.8) * fs)
                let l = levels(Array(v[a..<b]), fs: fs)
                return l.reduce(0, +) / Double(l.count)
            }
        }
        let before = sectionMeans(x), after = sectionMeans(y)
        info("leveler section levels before: \(before.map { f($0, 1) }) → after: \(after.map { f($0, 1) })")
        check(sd(after) < sd(before) / 3, "leveler: loud/quiet spread \(f(sd(before), 1)) dB → \(f(sd(after), 1)) dB (≥3× tighter)")
        check(after.allSatisfy { abs($0 - s.targetDb + 3) < 6 }, "leveler: every section within a few dB of the target (\(s.targetDb) dB short-term)")
    }

    static func ducking() {
        let fs = 48000.0
        var voice = [Float](repeating: 0, count: Int(15 * fs))
        let burst = speechLike(5, db: -18, fs: fs, seed: 9).map { $0 == 0 ? 1e-3 : $0 }
        for i in burst.indices { voice[Int(5 * fs) + i] = burst[i] }
        let s = DuckSettings()
        let g = Ducker.gain(voice: voice, fs: fs, s: s, blocks: Int(15 * 100)).db
        func at(_ t: Double) -> Double { g[min(g.count - 1, Int(t * 100))] }
        let depth = (700..<900).map { g[$0] }.reduce(0, +) / 200
        let attackIndex = (500..<g.count).first { g[$0] <= -0.9 * s.depthDb }
        let onset = attackIndex.map { Double($0) / 100 - 5 } ?? Double.nan
        // The duck starts to release `hold` after the voice ends.
        let relStart = 10 + s.hold
        let releaseIndex = (Int(relStart * 100)..<g.count).first { g[$0] >= -0.1 * s.depthDb }
        let rec = releaseIndex.map { Double($0) / 100 - relStart } ?? Double.nan
        info("duck gain: 4.9 s \(f(at(4.9), 1)) dB, 6 s \(f(at(6), 1)), 9 s \(f(at(9), 1)), 10.2 s \(f(at(10.2), 1)), 12 s \(f(at(12), 1))")
        check(abs(depth + s.depthDb) < 1, "ducking depth \(f(depth, 1)) dB (want −\(f(s.depthDb, 0)))")
        check(abs(onset - s.attack) < 0.12, "ducking attack \(f(onset, 2)) s to 90% (want ~\(s.attack))")
        check(abs(rec - s.release) < 0.25, "ducking release \(f(rec, 2)) s to 90% after the hold (want ~\(s.release))")
        check(abs(at(4.5)) < 0.1 && abs(at(14)) < 0.2, "music at full level before and well after the voice")
    }

    // MARK: Exports

    static func probe(_ url: URL) throws -> (dur: Double, fps: Double, size: CGSize, kbps: Double, hasAudio: Bool) {
        try Blocking.run {
            let a = AVURLAsset(url: url)
            let d = try await a.load(.duration).seconds
            let v = try await a.loadTracks(withMediaType: .video).first
            let hasAudio = !(try await a.loadTracks(withMediaType: .audio)).isEmpty
            var fps = 0.0, size = CGSize.zero
            if let v { fps = Double(try await v.load(.nominalFrameRate)); size = try await v.load(.naturalSize) }
            var vk = 0.0
            if let v { vk = Double(try await v.load(.estimatedDataRate)) / 1000 }
            return (d, fps, size, vk, hasAudio)
        }
    }

    static func exports(_ out: URL) throws {
        let rec = out.appendingPathComponent("finish.boothrec")
        if !FileManager.default.fileExists(atPath: rec.appendingPathComponent("recording.json").path) {
            try TestRecording.make(at: rec)
        }
        var p = try StageProject.make(id: "finish-test", title: "Finish test", recording: rec)
        let comp = try StageCompositor.make(p)
        let caps = Captions.segment(transcript.map { var w = $0; w.s *= 0.9; w.e *= 0.9; return w })
        Captions.write(caps, to: &p.timeline)
        var job = ExportJob(project: p, compositor: comp, naturalSize: comp.outputSize, naturalFPS: 60,
                            captions: Captions.read(p.timeline), captionStyle: CaptionStyle.presets[1])
        let dur = p.timeline.duration
        info("test recording: \(f(dur)) s, Stage output \(Int(comp.outputSize.width))×\(Int(comp.outputSize.height))")

        struct Case { var name: String; var s: ExportSettings; var size: CGSize; var fps: Double; var kbps: ClosedRange<Double>? }
        func es(_ f: ExportSettings.Format, _ h: Int?, _ fps: Double?, _ q: ExportSettings.Quality = .high) -> ExportSettings {
            var s = ExportSettings(); s.format = f; s.height = h; s.fps = fps; s.quality = q; return s
        }
        let w1080 = (comp.outputSize.width * 1080 / comp.outputSize.height / 2).rounded() * 2
        let w720 = (comp.outputSize.width * 720 / comp.outputSize.height / 2).rounded() * 2
        let h264bps = ExportSettings.Quality.high.bitsPerPixel * Double(w1080 * 1080) * 30 / 1000
        let cases = [
            Case(name: "h264-1080p30", s: es(.h264, 1080, 30), size: CGSize(width: w1080, height: 1080), fps: 30,
                 kbps: (h264bps * 0.2)...(h264bps * 1.3)),
            Case(name: "h264-720p60-low", s: es(.h264, 720, 60, .low), size: CGSize(width: w720, height: 720), fps: 60, kbps: nil),
            Case(name: "hevc-720p60", s: es(.hevc, 720, 60), size: CGSize(width: w720, height: 720), fps: 60, kbps: nil),
            Case(name: "prores-1080p30", s: es(.prores422, 1080, 30), size: CGSize(width: w1080, height: 1080), fps: 30, kbps: nil),
        ]
        var rates: [String: Double] = [:]
        for c in cases {
            let url = out.appendingPathComponent("\(c.name).\(c.s.format.fileExtension)")
            let t0 = Date()
            try Blocking.run { try await ExportService.export(job, settings: c.s, to: url) }
            let r = try probe(url)
            rates[c.name] = r.kbps
            let okRate = c.kbps.map { $0.contains(r.kbps) } ?? true
            check(abs(r.dur - dur) < 0.1 && abs(r.fps - c.fps) < 0.6 && r.size == c.size && r.hasAudio && okRate,
                  "\(c.name): \(f(r.dur)) s, \(f(r.fps, 1)) fps, \(Int(r.size.width))×\(Int(r.size.height)), \(Int(r.kbps)) kb/s video, audio \(r.hasAudio) "
                    + "(want \(f(dur)) s, \(f(c.fps, 0)) fps, \(Int(c.size.width))×\(Int(c.size.height))\(c.kbps.map { ", \(Int($0.lowerBound))–\(Int($0.upperBound)) kb/s" } ?? "")) in \(f(Date().timeIntervalSince(t0), 1)) s")
        }
        if let lo = rates["h264-720p60-low"], let pr = rates["prores-1080p30"], let hi = rates["h264-1080p30"] {
            check(lo < hi && hi < pr, "bitrates order as set: low 720p \(Int(lo)) < high 1080p \(Int(hi)) < ProRes \(Int(pr)) kb/s")
        }

        // Low vs max quality HEVC at the same size: max must be bigger.
        let hq = out.appendingPathComponent("hevc-720p30-max.mp4"), lq = out.appendingPathComponent("hevc-720p30-low.mp4")
        try Blocking.run { try await ExportService.export(job, settings: es(.hevc, 720, 30, .max), to: hq) }
        try Blocking.run { try await ExportService.export(job, settings: es(.hevc, 720, 30, .low), to: lq) }
        let qh = try probe(hq).kbps, ql = try probe(lq).kbps
        check(qh > ql * 1.3, "HEVC quality setting is honoured: low \(Int(ql)) kb/s < max \(Int(qh)) kb/s")

        // GIF.
        var gs = es(.gif, nil, nil); gs.gif = ExportSettings.GIF(fps: 12, maxWidth: 480, loop: true)
        let gifURL = out.appendingPathComponent("clip.gif")
        let tg = Date()
        try Blocking.run { try await ExportService.export(job, settings: gs, to: gifURL) }
        if let src = CGImageSourceCreateWithURL(gifURL as CFURL, nil) {
            let n = CGImageSourceGetCount(src)
            let props = CGImageSourceCopyProperties(src, nil) as? [String: Any]
            let loop = (props?[kCGImagePropertyGIFDictionary as String] as? [String: Any])?[kCGImagePropertyGIFLoopCount as String] as? Int
            let first = CGImageSourceCreateImageAtIndex(src, 0, nil)
            let size = (try? Data(contentsOf: gifURL).count) ?? 0
            let want = Int((dur * 12).rounded())
            check(abs(n - want) <= 2 && first?.width == 480 && loop == 0,
                  "GIF: \(n) frames (want \(want)), \(first?.width ?? 0)×\(first?.height ?? 0), loop count \(loop.map(String.init) ?? "none") (0 = forever), \(size / 1024) KB in \(f(Date().timeIntervalSince(tg), 1)) s")
        } else {
            check(false, "GIF readable")
        }

        // Audio only, and caption sidecars.
        for fmt in [ExportSettings.Format.m4a, .wav, .mp3] {
            let u = out.appendingPathComponent("audio.\(fmt.fileExtension)")
            var s = es(fmt, nil, nil); s.captionsSidecar = .both
            do {
                let files = try Blocking.run { try await ExportService.export(job, settings: s, to: u) }
                let d = try Blocking.run { try await AVURLAsset(url: u).load(.duration).seconds }
                check(abs(d - dur) < 0.15 && files.count == 3, "\(fmt.rawValue): \(f(d)) s (want \(f(dur))), with \(files.dropFirst().map(\.lastPathComponent))")
            } catch {
                check(fmt == .mp3 && MediaEncoder.lameURL == nil, "\(fmt.rawValue): \(error.localizedDescription)")
            }
        }

        // Burned captions, with music ducked under the voice and a leveler, then a frame to look at.
        var fs = FinishSettings.of(p)
        fs.leveler.enabled = true
        FinishSettings.save(fs, to: &p)
        let musicURL = out.appendingPathComponent("music.wav")
        let tone = (0..<(6 * 48000)).map { i -> Float in
            let phase = 2 * Double.pi * Double(i) / 48000
            return Float(0.3 * sin(220 * phase) * (0.6 + 0.4 * sin(0.5 * phase)))
        }
        try AudioIO.save(AudioBuffer(samples: tone, sampleRate: 48000), to: musicURL, format: .pcm24)
        try Blocking.run { try await AudioFinishing.setMusic(musicURL, in: &p) }
        job.project = p
        var bs = es(.h264, 1080, 30); bs.burnCaptions = true; bs.captionsSidecar = .srt
        let burned = out.appendingPathComponent("burned-captions.mp4")
        let files = try Blocking.run { try await ExportService.export(job, settings: bs, to: burned) }
        check(files.count == 2, "burned captions export with an SRT beside it")
        let mid = caps[min(2, caps.count - 1)]
        let t = (mid.words[min(2, mid.words.count - 1)].start + 0.05)
        let png = out.appendingPathComponent("burned-captions.png")
        try frame(burned, at: t, to: png)
        info("burned captions frame at \(f(t)) s (\"\(mid.text)\"): \(png.path)")
        // The burned caption region differs from the same frame without captions.
        let plain = out.appendingPathComponent("h264-1080p30.mp4")
        let diff = try regionDiff(burned, plain, at: t)
        check(diff > 0.01, "captions visible in the lower third (\(f(diff * 100, 1))% of its pixels changed vs the plain export)")
        // Music is in the mix and ducks: music-only stretches are louder in the high band than speech stretches.
        // Decode as stereo and look at the left channel (both carry the same mono mix): a mono downmix sums them.
        let st = try Blocking.run { try await VideoAudio.decode(burned, rate: 48000, channels: 2) }.samples
        let left = stride(from: 0, to: st.count, by: 2).map { st[$0] }
        let voiceLUFS = try Loudness.integrated(StageCompositor.make(p).renderAudio(p, rate: 48000).samples, fs: 48000)
        let lufs = Loudness.integrated(left, fs: 48000), tp = DSP.truePeakDb(left)
        info("burned export audio: \(f(lufs, 1)) LUFS (voice alone \(f(voiceLUFS, 1))), true peak \(f(tp, 1)) dBTP")
        check(tp <= -0.5, "finished mix stays near −1 dBTP after AAC (\(f(tp, 2)))")
        // the finished mix is at the master loudness as heard in both channels (one channel of it reads 3 dB less)
        let master = FinishSettings.of(p).masterLUFS
        check(abs(lufs + 3.01 - master) < 1.5, "finished mix at the master loudness (\(f(lufs + 3.01, 1)) vs \(f(master, 1)) LUFS)")
    }

    /// One frame of a movie, as a PNG.
    static func frame(_ movie: URL, at t: Double, to png: URL) throws {
        let cg = try Blocking.run { () -> CGImage in
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
            g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
            return try await g.image(at: CompositionBuilder.cm(t)).image
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        try rep.representation(using: .png, properties: [:])?.write(to: png)
    }

    /// Mean absolute difference (0…1) between two movies' frames at `t`, over the bottom third.
    static func regionDiff(_ a: URL, _ b: URL, at t: Double, bt: Double? = nil, whole: Bool = false) throws -> Double {
        func pixels(_ u: URL, _ at: Double? = nil) throws -> (Int, Int, [UInt8]) {
            let tt = at ?? t
            let cg = try Blocking.run { () -> CGImage in
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: u))
                g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
                return try await g.image(at: CompositionBuilder.cm(tt)).image
            }
            let w = cg.width, h = cg.height
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return (w, h, buf)
        }
        let (w, h, x) = try pixels(a)
        let (_, _, y) = try pixels(b, bt ?? t)
        guard x.count == y.count else { return 0 }
        // The share of pixels in the bottom third (the last rows of the bitmap) that clearly changed.
        var changed = 0, n = 0
        for row in (whole ? 0 : h * 2 / 3)..<h {
            for col in 0..<w {
                let i = (row * w + col) * 4
                let d = (0..<3).map { abs(Int(x[i + $0]) - Int(y[i + $0])) }.max() ?? 0
                if d > 64 { changed += 1 }
                n += 1
            }
        }
        return Double(changed) / Double(max(n, 1))
    }

    // MARK: Stage cuts

    /// Cut a stretch of the test recording through the timeline (as editing the transcript does), export, and check
    /// the result is shorter by exactly the cut and shows the right recording time on each side of it.
    static func stageCuts(_ out: URL) throws {
        let rec = out.appendingPathComponent("finish.boothrec")
        var p = try StageProject.make(id: "cut-test", title: "Cut test", recording: rec)
        let full = p.timeline.duration
        // Words on the recording clock, three of them inside the cut.
        let words = [TimedWord(w: "before", s: 1, e: 1.5), TimedWord(w: "gone", s: 3.2, e: 3.6), TimedWord(w: "also", s: 4.0, e: 4.4),
                     TimedWord(w: "gone.", s: 4.5, e: 4.9), TimedWord(w: "after", s: 6, e: 6.5), TimedWord(w: "later.", s: 9, e: 9.4)]
        Transcript.save(Transcript(words: words), to: &p)
        let zoomsBefore = StageProject.zooms(p)
        let cuts = TranscriptEdit.remove([1, 2, 3], from: words)
        let ranges = p.timeline.timelineRanges(for: cuts, through: TrackRole.picture)
        p.timeline.rippleDelete(ranges, except: [ZoomSegment.trackRole, LayoutSegment.trackRole])
        let cutLen = cuts.reduce(0) { $0 + $1.length }
        check(abs(p.timeline.duration - (full - cutLen)) < 1e-6 && StageProject.zooms(p) == zoomsBefore,
              "Stage cut: timeline \(f(full)) → \(f(p.timeline.duration)) s (cut \(f(cutLen)) s: \(cuts.map { "\(f($0.start))–\(f($0.end))" })), zooms untouched")
        let mapped = Transcript.of(p)!.timelineWords(p.timeline)
        check(mapped.map(\.w) == ["before", "after", "later."] && abs(mapped[1].s - (6 - cutLen)) < 1e-6,
              "transcript on the cut timeline: \(mapped.map { "\($0.w)@\(f($0.s))" })")

        let comp = try StageCompositor.make(p)
        let job = ExportJob(project: p, compositor: comp, naturalSize: comp.outputSize, naturalFPS: 30)
        var s = ExportSettings(); s.format = .h264; s.height = 720; s.fps = 30
        let cutURL = out.appendingPathComponent("cut.mp4")
        try Blocking.run { try await ExportService.export(job, settings: s, to: cutURL) }
        let r = try probe(cutURL)
        check(abs(r.dur - p.timeline.duration) < 0.1, "cut export: \(f(r.dur)) s (want \(f(p.timeline.duration)))")

        // The frame just after the cut shows the recording just after the cut.
        var u = try StageProject.make(id: "uncut", title: "Uncut", recording: rec)
        u.documents = p.documents
        let ucomp = try StageCompositor.make(u)
        let uncutURL = out.appendingPathComponent("uncut.mp4")
        try Blocking.run { try await ExportService.export(ExportJob(project: u, compositor: ucomp, naturalSize: ucomp.outputSize, naturalFPS: 30), settings: s, to: uncutURL) }
        let after = cuts[0].start + 0.6
        let same = try regionDiff(cutURL, uncutURL, at: after, bt: after + cutLen, whole: true)
        let other = try regionDiff(cutURL, uncutURL, at: after, bt: after, whole: true)
        check(same < 0.02 && same < other, "after the cut, the picture matches the recording \(f(cutLen)) s later (\(f(same * 100, 2))% pixels differ vs \(f(other * 100, 2))% at the uncut time)")

        // Lines for Booth come from the transcript, on the cut timeline.
        let lines = Blocking.runUnthrowing { await Handoff.lines(for: job) }
        check(lines.count >= 1 && lines.first?.text.hasPrefix("before") == true && !lines.contains { $0.text.contains("gone") },
              "lines for Booth from the transcript: \(lines.map { "\(f($0.start))–\(f($0.finish)) \($0.text)" })")
    }

    // MARK: A Booth project

    /// Export a Booth project re-encoded at 720p with its script burned in as captions.
    static func boothExport(_ id: String, out: URL) throws {
        let p = try ProjectStore.find(id)
        let caps = Captions.fromLines(p.lines)
        let take = p.processedIsCurrent ? p.processedURL : (p.hasComposite ? p.compositeURL : nil)
        let job = ExportJob(project: p, compositor: VoiceOverCompositor(), soundtrack: take, captions: caps,
                            captionStyle: CaptionStyle.presets[0], finishAudio: false)
        var s = ExportSettings(); s.format = .h264; s.height = 720; s.burnCaptions = true; s.captionsSidecar = .vtt
        let url = out.appendingPathComponent("\(id)-captioned.mp4")
        let t0 = Date()
        let files = try Blocking.run { try await ExportService.export(job, settings: s, to: url) }
        let r = try probe(url)
        check(abs(r.dur - p.timeline.duration) < 0.15 && r.size.height == 720 && files.count == 2,
              "Booth project \(id) with its script burned in: \(f(r.dur)) s, \(Int(r.size.width))×\(Int(r.size.height)), \(caps.count) captions, VTT beside it, in \(f(Date().timeIntervalSince(t0), 1)) s")
        if let c = caps.first(where: { $0.start > 5 }) {
            let png = out.appendingPathComponent("\(id)-captioned.png")
            try frame(url, at: c.words[c.words.count / 2].start + 0.02, to: png)
            info("Booth captioned frame: \(png.path)")
        }
    }
}
