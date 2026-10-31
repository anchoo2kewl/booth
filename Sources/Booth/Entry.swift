import AppKit
import AVFoundation
import SwiftUI

@main
enum Entry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        // Line-buffered output, so long headless runs show progress when piped to a file.
        setvbuf(stdout, nil, _IOLBF, 0)
        if args.first == "mcp" {
            MCPServer.run()
        } else if args.first == "process" {
            process(Array(args.dropFirst()))
        } else if args.first == "selftest" {
            selftest(Array(args.dropFirst()))
        } else if args.first == "save-merge-test" {
            SaveMergeTests.run()
        } else if args.first == "finish-test" {
            FinishTests.run(Array(args.dropFirst()))
        } else if args.first == "gap-test" {
            GapTests.run(Array(args.dropFirst()))
        } else if args.first == "studio-test" {
            StudioTests.run(Array(args.dropFirst()))
        } else if args.first == "plosive-test" {
            PlosiveTests.run(Array(args.dropFirst()))
        } else if args.first == "events-test" {
            StageTests.events(Array(args.dropFirst()))
        } else if args.first == "record-test" {
            StageTests.record(Array(args.dropFirst()))
        } else if let cmd = args.first, StageCLI.run(cmd, Array(args.dropFirst())) {
            exit(0)
        } else if let cmd = args.first, MotionCLI.run(cmd, Array(args.dropFirst())) {
            exit(0)
        } else if let cmd = args.first, KitCLI.run(cmd, Array(args.dropFirst())) {
            exit(0)
        } else if let cmd = args.first, BoardCLI.run(cmd, Array(args.dropFirst())) {
            exit(0)
        } else if let cmd = args.first, CuttingRoomCLI.run(cmd, Array(args.dropFirst())) {
            exit(0)
        } else if let cmd = args.first, MusicCLI.run(cmd, Array(args.dropFirst())) {
            exit(0)
        } else if args.first == "render-cutting-room" {
            MainActor.assumeIsolated { CuttingRoomSnapshot.run(Array(args.dropFirst())) }
        } else if args.first == "render-prompter" {
            MainActor.assumeIsolated { renderPrompter(Array(args.dropFirst())) }
        } else {
            BoothApp.main()
        }
    }

    /// `Booth process <in> <out> [preset] [settings-json]`: run the cleanup chain headlessly.
    static func process(_ a: [String]) {
        guard a.count >= 2 else { print("usage: Booth process <in.wav> <out.wav> [preset] [settings-json]"); exit(2) }
        do {
            var s = Preset.all.first { $0.name == (a.count > 2 ? a[2] : "SM57") }?.settings ?? ChainSettings()
            if a.count > 3, let o = try JSONSerialization.jsonObject(with: Data(a[3].utf8)) as? [String: Any] {
                s = try ChainSettings.merged(o, over: s)
            }
            let input = try AudioIO.load(URL(fileURLWithPath: a[0]))
            for t in DSP.findTones(input.samples, fs: input.sampleRate, minExcessDb: s.toneMinExcessDb) {
                print(String(format: "tone %.0f Hz, +%.1f dB", t.freq, t.excessDb))
            }
            let out = try Processor.run(input, settings: s)
            try AudioIO.save(out, to: URL(fileURLWithPath: a[1]), format: .pcm24)
            print(a[1])
        } catch {
            print("error: \(error.localizedDescription)"); exit(1)
        }
    }

    /// `Booth render-prompter <out.png> <width> <height> <fontSize> <text> [next]`: render the prompter layout
    /// to a PNG, to check that long lines fit.
    @MainActor
    static func renderPrompter(_ a: [String]) {
        guard a.count >= 5, let w = Double(a[1]), let h = Double(a[2]), let size = Double(a[3]) else {
            print("usage: Booth render-prompter <out.png> <width> <height> <fontSize> <text> [next]"); exit(2)
        }
        let line = ScriptLine(n: 4, start: 20.2, finish: 27.8, onScreen: "", text: a[4], original: a[4])
        let next = a.count > 5 ? ScriptLine(n: 5, start: 28.4, finish: 33.6, onScreen: "", text: a[5], original: a[5]) : nil
        let card = PrompterCard(line: line, count: 10, next: next, selection: nil, fontSize: size, live: true, t: 23,
                                badge: "REC", cueStart: line.start)
            .padding(.horizontal, 28).padding(.vertical, 18)
            .frame(width: w, height: h)
            .background(Color.black)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
        let r = ImageRenderer(content: card)
        r.scale = 1
        guard let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { print("render failed"); exit(1) }
        try? png.write(to: URL(fileURLWithPath: a[0]))
        print(a[0])
    }

    /// The samples of a 32-bit float WAV, read straight from its data chunk.
    static func rawFloat32(_ url: URL) throws -> [Float] {
        let d = try Data(contentsOf: url)
        var i = 12
        while i + 8 <= d.count {
            let id = String(decoding: d[i..<i + 4], as: UTF8.self)
            let size = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" {
                let body = d[(i + 8)..<min(d.count, i + 8 + size)]
                return body.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
            i += 8 + size + (size & 1)
        }
        return []
    }

    /// `Booth selftest <project> <out-dir>`: checks for the shared core that JSON comparisons can't cover.
    /// 1. The voice track mixed through the compositor matches the project's composite.wav sample for sample.
    /// 2. Keyframed params and easings land where they should.
    /// 3. A timeline renders through the custom video compositor (StandardCompositor + a keyframed effect) to HEVC,
    ///    and the export has the right length and a picture.
    static func selftest(_ a: [String]) {
        guard a.count >= 2 else { print("usage: Booth selftest <project> <out-dir>"); exit(2) }
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
        do {
            var p = try ProjectStore.find(a[0])
            let out = URL(fileURLWithPath: a[1], isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

            if p.hasComposite {
                let old = try rawFloat32(p.compositeURL)
                let new = try ProjectStore.renderComposite(p).samples
                var maxDiff: Float = 0, firstDiff: Int?
                for i in 0..<min(old.count, new.count) {
                    let d = abs(old[i] - new[i])
                    if d > 0, firstDiff == nil { firstDiff = i }
                    maxDiff = max(maxDiff, d)
                }
                let at = firstDiff.map { String(format: ", first at %.3f s", Double($0) / ProjectStore.rate) } ?? ""
                // Composites mixed before the WAV loader read to EOF lack each take's last ~16 ms, hence the −60 dB allowance.
                check(old.count == new.count && maxDiff < 1e-3, "composite via VoiceOverCompositor: \(new.count) samples (file \(old.count)), max diff \(maxDiff)\(at)")
            }

            let ramp = Param<Double>(keyframes: [Keyframe(t: 0, value: 0), Keyframe(t: 2, value: 1, easing: .linear)])
            check(ramp.value(at: -1) == 0 && abs(ramp.value(at: 1) - 0.5) < 1e-9 && ramp.value(at: 3) == 1, "Param linear ramp")
            check(abs(Easing.easeInOut.apply(0.5) - 0.5) < 1e-9 && Easing.hold.apply(0.99) == 0, "easings")
            let spring = Easing.spring(damping: 0.5, response: 0.4)
            check((0...20).map { spring.apply(Double($0) / 20) }.max()! > 1, "underdamped spring overshoots")
            check(abs(Easing.cubic(0.25, 0.1, 0.25, 1).apply(1) - 1) < 1e-6, "cubic bezier reaches 1")

            // project.json round trip keeps the timeline exactly, and Booth's flat view matches it.
            let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys; enc.dateEncodingStrategy = .iso8601
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            let back = try dec.decode(Project.self, from: enc.encode(p))
            check(back.timeline == p.timeline && back.lines == p.lines && back.passes == p.passes, "project.json round trip")

            // Undo/redo over timeline snapshots, through real line edits.
            let undo = UndoStack<Timeline>()
            var q = p
            let t0 = q.timeline
            undo.push(q.timeline, "Add"); let n = try LineEdit.add(&q, text: "Undo me", at: q.videoDuration - 1)
            let t1 = q.timeline
            undo.push(q.timeline, "Split"); try LineEdit.split(&q, line: n, beforeWord: 1)
            q.timeline = undo.undo(current: q.timeline)!
            check(q.timeline == t1, "undo split")
            q.timeline = undo.undo(current: q.timeline)!
            check(q.timeline == t0 && !undo.canUndo, "undo add")
            q.timeline = undo.redo(current: q.timeline)!
            check(q.timeline == t1 && q.lines.contains { $0.text == "Undo me" }, "redo add")

            // Render 3 s of the picture through the custom compositor, darkening to black and back.
            p.videoDuration = min(3, p.videoDuration)
            p.timeline.tracks = p.timeline.tracks.map { t in
                var t = t
                if t.role == TrackRole.picture {
                    t.effects = [EffectInstance(id: "fx", kind: ColorAdjustEffect.kind, params: [
                        "brightness": Param(keyframes: [Keyframe(t: 0, value: 0), Keyframe(t: 1.5, value: -1), Keyframe(t: 3, value: 0)]),
                    ])]
                }
                return t
            }
            let dest = out.appendingPathComponent("selftest-hevc.mp4")
            let proj = p
            try Blocking.run {
                try await ExportService.export(proj, compositor: StandardCompositor(), audio: nil, preset: .hevc, to: dest)
            }
            let asset = AVURLAsset(url: dest)
            let dur = try Blocking.run { try await asset.load(.duration).seconds }
            check(abs(dur - p.videoDuration) < 0.1, String(format: "HEVC export through the custom compositor: %.2f s", dur))
            let gen = AVAssetImageGenerator(asset: asset)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            func luma(_ t: Double) throws -> Double {
                let img = try Blocking.run { try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image }
                let rep = NSBitmapImageRep(cgImage: img)
                if t == 0.2 { try rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("selftest-frame.png")) }
                var sum = 0.0
                for y in stride(from: 0, to: rep.pixelsHigh, by: 37) {
                    for x in stride(from: 0, to: rep.pixelsWide, by: 37) { sum += Double(rep.colorAt(x: x, y: y)?.brightnessComponent ?? 0) }
                }
                return sum / Double((rep.pixelsHigh / 37 + 1) * (rep.pixelsWide / 37 + 1))
            }
            let bright = try luma(0.2), dark = try luma(1.5)
            check(bright > 0.05 && dark < bright * 0.2, String(format: "keyframed effect: brightness %.3f at 0.2 s, %.3f at 1.5 s", bright, dark))

            // Audio-only exports through the same service.
            if p.hasComposite {
                let wav = out.appendingPathComponent("selftest.wav"), m4a = out.appendingPathComponent("selftest.m4a")
                try Blocking.run { try await ExportService.export(proj, compositor: VoiceOverCompositor(), audio: nil, preset: .audioWAV, to: wav) }
                try Blocking.run { try await ExportService.export(proj, compositor: VoiceOverCompositor(), audio: nil, preset: .audioM4A, to: m4a) }
                let wd = try AudioIO.load(wav).duration
                let md = try Blocking.run { try await AVURLAsset(url: m4a).load(.duration).seconds }
                check(abs(wd - p.videoDuration) < 0.05 && abs(md - p.videoDuration) < 0.1, String(format: "audio exports: wav %.2f s, m4a %.2f s", wd, md))
            }
        } catch {
            print("FAIL error: \(error.localizedDescription)")
            failed = true
        }
        exit(failed ? 1 : 0)
    }
}
