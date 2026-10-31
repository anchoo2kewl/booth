import AVFoundation
import Foundation

/// `Booth music-test <out-dir> [projects-dir] [project]`: the generator (determinism, exact length, loudness,
/// clean audio, one render per mood to listen to), the free-music search (licences, attribution), and mixing on a
/// copy of a real project (auto-balance, ducking, masking, export with credits). Without a projects dir, the
/// project checks are skipped.
enum MusicTests {
    nonisolated(unsafe) static var failed = false
    static func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
    static func info(_ s: String) { print("INFO " + s) }
    static func f(_ x: Double?, _ d: Int = 2) -> String { x.map { String(format: "%.\(d)f", $0) } ?? "–" }

    static func run(_ a: [String]) {
        guard let outPath = a.first else { print("usage: Booth music-test <out-dir> [projects-dir] [project]"); exit(2) }
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // Downloads go into the test folder, not the user's library.
        setenv("BOOTH_MUSIC_LIBRARY", out.appendingPathComponent("library").path, 1)
        do {
            try generator(out)
            try options()
            try search(out)
            if a.count > 1 { try project(out, from: URL(fileURLWithPath: a[1], isDirectory: true), id: a.count > 2 ? a[2] : "ciso-ep1") }
            else { info("no projects dir given: skipping the project checks") }
        } catch {
            check(false, "error: \(error.localizedDescription)")
        }
        print(failed ? "SOME FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }

    // MARK: Options (loop section, crossfade, placement, tone, width, every style, providers)

    static func options() throws {
        let fs = 48000.0
        // a looped section joins without a click: a 1 s sine looped with an equal-power crossfade
        let sine = (0..<Int(fs)).map { Float(sin(Double($0) / fs * 2 * .pi * 220) * 0.5) }
        let bed = AudioFinishing.musicBed(sine, length: Int(fs * 5), loop: true, fs: fs, crossfade: 0.3)
        let jump = zip(bed.dropFirst(), bed).map { abs($0 - $1) }.max() ?? 0
        let rmsAt = { (t: Double) -> Float in let a = Int(t * fs); let w = bed[a..<a + 2400]; return sqrt(w.map { $0 * $0 }.reduce(0, +) / Float(w.count)) }
        check(jump < 0.05 && rmsAt(0.85) > 0.25, String(format: "loop seam has no click or dip (max step %.3f, level at the join %.2f)", jump, rmsAt(0.85)))
        // loop just a section of a track
        let track = StereoBuffer(left: (0..<Int(fs * 20)).map { Float($0) / Float(fs * 20) }, right: [Float](repeating: 0, count: Int(fs * 20)), sampleRate: fs)
        let sec = MusicMix.loopable(track, startOffset: 5, bpm: nil, length: 3)
        check(sec.count == Int(fs * 3) && abs(sec.left[0] - 0.25) < 0.001, "loop section: 3 s from 5 s in")
        // placement in the film, tone and width
        var st = FinishSettings()
        st.leveler.enabled = false
        st.music.autoBalance = false; st.music.gainDb = 0; st.music.duck.enabled = false; st.music.voiceDipDb = 0
        st.music.fadeIn = 0.2; st.music.fadeOut = 0.2; st.music.startAt = 2; st.music.endAt = 6
        let voice = AudioBuffer(samples: [Float](repeating: 0, count: Int(fs * 8)), sampleRate: fs)
        let noise = StereoBuffer(left: (0..<Int(fs * 10)).map { _ in Float.random(in: -0.3...0.3) }, right: (0..<Int(fs * 10)).map { _ in Float.random(in: -0.3...0.3) }, sampleRate: fs)
        let m = try AudioFinishing.mix(voice: voice, music: noise, settings: st)
        let lvl = { (a: Double, b: Double) -> Float in let w = m.musicL[Int(a * fs)..<Int(b * fs)]; return w.map(abs).max() ?? 0 }
        check(lvl(0, 1.9) == 0 && lvl(3, 5) > 0.1 && lvl(6.1, 8) == 0, "music plays only from start_at to end_at (2–6 s)")
        st.music.width = 0
        let mono = try AudioFinishing.mix(voice: voice, music: noise, settings: st)
        check(zip(mono.musicL, mono.musicR).allSatisfy { abs($0 - $1) < 1e-5 }, "width 0 is mono")
        st.music.width = 1; st.music.toneDb = -8
        let dark = try AudioFinishing.mix(voice: voice, music: noise, settings: st)
        let hf = { (x: [Float]) -> Float in zip(x.dropFirst(), x).map { abs($0 - $1) }.reduce(0, +) }
        check(hf(dark.musicL) < hf(m.musicL) * 0.85, "tone −8 dB is darker")
        // the balance is what's heard: music `bedDb` under the voice while it speaks (after ducking), and the mix at
        // the master loudness
        var sp = FinishSettings()
        sp.music.bedDb = -10
        let talk = AudioBuffer(samples: (0..<Int(fs * 12)).map { i in
            let t = Double(i) / fs
            return Int(t / 1.5) % 2 == 0 ? Float(sin(t * 2 * .pi * 180) * 0.25 + Double.random(in: -0.08...0.08)) : 0
        }, sampleRate: fs)
        let rep = MusicMix.report(try AudioFinishing.mix(voice: talk, music: noise, settings: sp), settings: sp)
        check(abs((rep.voiceOverMusic ?? 0) - 10) < 1.5, String(format: "music sits 10 LU under the voice while it speaks (%.1f)", rep.voiceOverMusic ?? .nan))
        check(abs(rep.mixLUFS + 14) < 0.5, String(format: "master −14 LUFS (%.1f)", rep.mixLUFS))
        sp.masterLUFS = -20
        let quiet = MusicMix.report(try AudioFinishing.mix(voice: talk, music: noise, settings: sp), settings: sp)
        check(abs(quiet.mixLUFS + 20) < 0.5 && abs((quiet.voiceOverMusic ?? 0) - 10) < 1.5, String(format: "master −20 LUFS keeps the balance (%.1f LUFS, %.1f LU)", quiet.mixLUFS, quiet.voiceOverMusic ?? .nan))
        // every style renders clean
        var bad: [String] = []
        for mood in MusicMood.allCases {
            let r = MusicGenerator.render(MusicSpec(mood: mood, seed: 3, length: 8))
            let an = MusicAnalysis.of(r)
            if !an.problems.isEmpty || !an.lufs.isFinite { bad.append("\(mood.rawValue): \(an.problems.joined(separator: ", "))") }
        }
        check(bad.isEmpty, "all \(MusicMood.allCases.count) styles render clean" + (bad.isEmpty ? "" : ": " + bad.joined(separator: "; ")))
        // licences from Creative Commons URLs: only CC0, PD and BY pass
        check(ccLicense("http://creativecommons.org/licenses/by/3.0/")?.0 == "by" && ccLicense("https://creativecommons.org/publicdomain/zero/1.0/")?.0 == "cc0"
              && ccLicense("http://creativecommons.org/licenses/by-nc/3.0/") == nil && ccLicense("http://creativecommons.org/licenses/by-sa/4.0/") == nil,
              "provider licences: CC0/PD/BY kept, NC and SA refused")
    }

    // MARK: Generator

    static func generator(_ out: URL) throws {
        var s = MusicSpec(mood: .uplifting, seed: 7, length: 20, sections: [8])
        let t0 = Date()
        let a = MusicGenerator.render(s), b = MusicGenerator.render(s)
        let dt = Date().timeIntervalSince(t0) / 2
        check(a.left == b.left && a.right == b.right, "same spec renders identical samples (\(a.count) frames, \(f(dt)) s per 20 s render)")
        s.seed = 8
        let c = MusicGenerator.render(s)
        check(c.left != a.left, "another seed gives another bed")
        for len in [7.3, 33.33, 61.7] {
            let x = MusicGenerator.render(MusicSpec(mood: .calm, seed: 2, length: len))
            check(x.count == Int((len * 48000).rounded()) && x.right.count == x.count, "length exact: \(len) s → \(x.count) frames")
        }
        for (i, mood) in MusicMood.allCases.enumerated() {
            let spec = MusicSpec(mood: mood, seed: UInt64(11 + i), length: 40, sections: [10, 24], speech: [[2, 9], [11, 22], [25, 36]])
            let buf = MusicGenerator.render(spec)
            let url = out.appendingPathComponent("bed-\(mood.rawValue).wav")
            try MusicIO.saveWAV(buf, to: url)
            let an = MusicAnalysis.of(buf)
            info("\(url.lastPathComponent): \(spec.summary)\n  \(an.summary.replacingOccurrences(of: "\n", with: "\n  "))")
            check(abs(an.lufs + 16) < 0.6 && an.truePeak <= -0.95 && an.clipped == 0 && an.dcOffset < 1e-4,
                  "\(mood.rawValue): \(f(an.lufs, 1)) LUFS (want −16), true peak \(f(an.truePeak, 1)) dBTP, no clipping or DC")
            check(an.harshness < 10 && an.maxJump < 18 && an.tailDb < -45 && an.tailDecay > 6,
                  "\(mood.rawValue): no harsh resonance (+\(f(an.harshness, 1)) dB), no clicks (\(f(an.maxJump, 1)) dB), ends cleanly (\(f(an.tailDb, 0)) dBFS)")
        }
        // The intensity curve: a sparse intro, fuller later.
        let bed = MusicGenerator.render(MusicSpec(mood: .tech, seed: 3, length: 40, intensity: 0.7))
        func rms(_ from: Double, _ to: Double) -> Double {
            let x = Array(bed.mono[Int(from * 48000)..<Int(to * 48000)])
            return 10 * log10(x.reduce(0) { $0 + Double($1 * $1) } / Double(x.count))
        }
        let intro = rms(0.5, 3), body = rms(14, 20)
        check(body - intro > 2.5, "builds from a sparse intro (\(f(intro, 1)) dB) to a fuller body (\(f(body, 1)) dB)")
    }

    // MARK: Search

    static func search(_ out: URL) throws {
        do {
            let free = try Blocking.run { try await Openverse.search("ambient piano", count: 8) }
            check(!free.isEmpty && free.allSatisfy { ["cc0", "pdm"].contains($0.license.lowercased()) },
                  "search without attribution returns only CC0/public domain (\(free.count) hits: \(Set(free.map(\.license)).sorted()))")
            let by = try Blocking.run { try await Openverse.search("calm piano background", allowAttribution: true, count: 8) }
            check(!by.isEmpty && by.allSatisfy { ["cc0", "pdm", "by"].contains($0.license.lowercased()) },
                  "with attribution: only CC0/PD/CC BY, never NC/ND/SA (\(by.count) hits: \(Set(by.map(\.license)).sorted()))")
            if let h = by.first(where: { $0.license.lowercased() == "by" }) {
                let url = try Blocking.run { try await MusicLibrary.download(h, allowAttribution: true) }
                let lic = LicenseInfo.read(for: url)
                check(lic?.license == "by" && lic?.needsCredit == true && !(lic?.attribution.isEmpty ?? true),
                      "download keeps a licence sidecar with the attribution: \(lic?.attribution.prefix(90) ?? "none")")
                var refused = false
                do { _ = try Blocking.run { try await MusicLibrary.download(h, allowAttribution: false) } } catch { refused = true }
                check(refused, "a CC BY track is refused when attribution isn't allowed")
                let idx = MusicLibrary.index([MusicLibrary.downloads])
                check(idx.contains { $0.path == url.path && $0.needsCredit }, "library index lists it (\(idx.count) tracks, bpm \(f(idx.first?.bpm, 0)))")
            } else {
                info("no CC BY hit to download")
            }
        } catch {
            info("Openverse unreachable (\(error.localizedDescription)): search checks skipped")
        }
    }

    // MARK: Mixing on a real project

    static func project(_ out: URL, from src: URL, id: String) throws {
        // Work on a copy of the project, in a projects folder of our own.
        let projects = out.appendingPathComponent("projects", isDirectory: true)
        try? FileManager.default.removeItem(at: projects)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: src.appendingPathComponent(id), to: projects.appendingPathComponent(id))
        setenv("BOOTH_PROJECTS_DIR", projects.path, 1)
        var p = try ProjectStore.find(id)
        let dur = p.timeline.duration

        // Generated bed, auto-balanced at the default −20 LU.
        let spec = MusicMix.spec(for: p, base: MusicSpec(mood: .calm, seed: 5))
        try Blocking.run { try await MusicMix.useGenerated(spec, in: &p) }
        try ProjectStore.save(p)
        info("bed for \(id): \(spec.summary), \(f(spec.length)) s, sections \(spec.sections.map { f($0, 1) })")
        var r = try MusicMix.report(p)
        info("default mix: \(r.brief)")
        check(abs((r.bedVsVoice ?? 99) + 20) <= 1, "auto-balance puts the bed \(f(r.bedVsVoice, 1)) LU under the voice (want −20 ± 1)")
        check(!r.masking && (r.maskingMarginDb ?? 0) >= 12, "no masking at the default balance (margin \(f(r.maskingMarginDb, 1)) dB)")
        check(r.truePeak <= -0.95, "finished mix true peak \(f(r.truePeak, 1)) dBTP")
        _ = try MusicAPI.call("mix", ["project": id, "bed": -14])
        p = try ProjectStore.find(id)
        r = try MusicMix.report(p)
        check(abs((r.bedVsVoice ?? 99) + 14) <= 1, "balance follows the setting: \(f(r.bedVsVoice, 1)) LU at bed −14")

        // Ducking depth, measured on a steady noise bed (music content doesn't vary under it).
        let noise = out.appendingPathComponent("pink.wav")
        try MusicIO.saveWAV(pink(seconds: 20), to: noise)
        _ = try MusicAPI.call("add", ["project": id, "source": noise.path])
        _ = try MusicAPI.call("mix", ["project": id, "bed": -20, "duck": 8, "dip": 0, "fade_in": 0, "fade_out": 0])
        p = try ProjectStore.find(id)
        r = try MusicMix.report(p)
        check(abs((r.duckDb ?? 0) - 8) < 1.5, "ducking: music drops \(f(r.duckDb, 1)) dB while speaking (set 8 dB); gaps \(f(r.musicInGapsLUFS, 1)), under speech \(f(r.musicUnderSpeechLUFS, 1)) LUFS")

        // Masking warning on a deliberately loud bed with no duck.
        _ = try MusicAPI.call("mix", ["project": id, "bed": -4, "duck": 0])
        p = try ProjectStore.find(id)
        r = try MusicMix.report(p)
        check(r.masking, "masking warning on a loud, unducked bed (margin \(f(r.maskingMarginDb, 1)) dB): \(r.notes.joined(separator: "; "))")

        // A credited track, then an export with its credits beside it.
        let credited = try FileManager.default.contentsOfDirectory(at: MusicLibrary.downloads, includingPropertiesForKeys: nil)
            .first { LicenseInfo.read(for: $0)?.needsCredit == true }
        if let credited {
            _ = try MusicAPI.call("add", ["project": id, "source": credited.path])
            _ = try MusicAPI.call("mix", ["project": id, "bed": -20, "duck": 8])
            p = try ProjectStore.find(id)
            check(p.credits.count == 1, "the CC BY track's credit is kept with the project: \(p.credits.first?.attribution.prefix(80) ?? "none")")
        } else {
            p.credits = [Credit(title: "Test", creator: "Someone", license: "CC BY 4.0", attribution: "\"Test\" by Someone, CC BY 4.0")]
            try ProjectStore.save(p)
            info("no downloaded CC BY track: export credits checked with a stand-in credit")
        }
        p = try ProjectStore.find(id)
        let take = p.processedIsCurrent ? p.processedURL : (p.hasComposite ? p.compositeURL : nil)
        let job = ExportJob(project: p, compositor: try VoiceOverCompositor.forProject(p), soundtrack: take)
        var es = ExportSettings()
        es.format = .m4a
        let m4a = out.appendingPathComponent("\(id)-with-music.m4a")
        let files = try Blocking.run { try await ExportService.export(job, settings: es, to: m4a) }
        let d = try Blocking.run { try await AVURLAsset(url: m4a).load(.duration).seconds }
        let credits = files.first { $0.lastPathComponent.hasSuffix(".credits.txt") }
        check(abs(d - dur) < 0.15, "export with music: \(f(d)) s (timeline \(f(dur)) s)")
        check(credits.map { (try? String(contentsOf: $0, encoding: .utf8))?.contains(p.credits[0].attribution) == true } == true,
              "credits written beside the export: \(credits?.lastPathComponent ?? "none")")
        let st = try Blocking.run { try await VideoAudio.decode(m4a, rate: 48000, channels: 2) }.samples
        let l = stride(from: 0, to: st.count, by: 2).map { st[$0] }, rr = stride(from: 1, to: st.count, by: 2).map { st[$0] }
        check(l != rr, "the export is real stereo (music keeps its width)")

        // A listenable preview of the generated bed under the voice.
        _ = try MusicAPI.call("add", ["project": id, "source": "gen", "mood": "calm", "seed": 5])
        _ = try MusicAPI.call("mix", ["project": id, "bed": -20, "duck": 8])
        let prev = try MusicAPI.call("preview", ["project": id, "from": 0, "to": 15])
        info("preview of the generated bed under the voice: \(prev["path"] ?? "")")
        check((prev["path"] as? String).map { FileManager.default.fileExists(atPath: $0) } == true, "15 s mix preview written")
    }

    /// Stereo pink noise (Voss–McCartney), for steady-level measurements.
    static func pink(seconds: Double) -> StereoBuffer {
        var rng = SeededRandom(42)
        let n = Int(seconds * 48000)
        func channel() -> [Float] {
            var rows = [Float](repeating: 0, count: 16)
            var sum: Float = 0
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let k = (i + 1).trailingZeroBitCount
                if k < 16 { sum -= rows[k]; rows[k] = rng.bipolar(); sum += rows[k] }
                out[i] = (sum + rng.bipolar()) * 0.05
            }
            return out
        }
        return StereoBuffer(left: channel(), right: channel(), sampleRate: 48000)
    }
}
