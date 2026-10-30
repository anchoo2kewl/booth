import AVFoundation
import CoreImage
import Foundation

// Headless Cutting Room checks:
//   Booth cut-test <out-dir>
// Builds a project from a synthetic recording, edits it (split, ripple delete, 2× speed, freeze, move, undo/redo),
// and checks that lengths add up, that zooms, clicks and the cursor stay on the content they belong to, that undo
// restores the project byte for byte, that annotations and transitions render, and that the edit exports.

enum CuttingRoomCLI {
    static func run(_ cmd: String, _ a: [String]) -> Bool {
        switch cmd {
        case "cut-test":
            guard let dir = a.first else { print("usage: Booth cut-test <out-dir>"); exit(2) }
            CutTest.run(out: URL(fileURLWithPath: dir, isDirectory: true))
        default:
            return false
        }
        return true
    }
}

enum CutTest {
    nonisolated(unsafe) static var failed = false
    static func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
    static func info(_ what: String) { print("INFO " + what) }

    static func json(_ p: Project) -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return (try? e.encode(p)) ?? Data()
    }

    static func run(out: URL) {
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let rec = out.appendingPathComponent("cut.\(RecordingFormat.bundleExtension)", isDirectory: true)
            if !FileManager.default.fileExists(atPath: rec.appendingPathComponent(RecordingFormat.manifestFile).path) {
                try TestRecording.make(at: rec)
            }
            let doc = try RecordingDocument.load(rec)
            var p = try StageProject.make(id: "cut-test", title: "Cut test", recording: rec)
            let D = p.timeline.duration
            info(String(format: "recording %.2f s, %d clicks, %d zooms", D, doc.events.clicks.filter { $0.phase == "down" }.count, StageProject.zooms(p).count))
            let original = p
            // A click well after the edits, and the zoom around it.
            guard let click = doc.events.clicks.first(where: { $0.phase == "down" && $0.t > 7 }) else { check(false, "a click after 7 s"); exit(1) }
            let tc = click.t

            let undo = UndoStack<Timeline>()
            func edit(_ name: String, _ f: (inout Timeline) -> Void) {
                undo.push(p.timeline, name)
                f(&p.timeline)
            }

            // 1. Split everything at 2 s and 4 s: the linked screen, camera and mic all split.
            edit("Split") { TimelineEdit.split(&$0, at: 2) }
            edit("Split") { TimelineEdit.split(&$0, at: 4) }
            let pic = { p.timeline.track(role: TrackRole.picture)!.clips }
            let cam = { p.timeline.track(role: StageTrack.camera)?.clips ?? [] }
            let mic = { p.timeline.track(role: StageTrack.mic)?.clips ?? [] }
            check(pic().count == 3 && cam().count == 3 && mic().count == 3,
                  "split at 2 s and 4 s: picture \(pic().count), camera \(cam().count), mic \(mic().count) clips (want 3 each)")

            // 2. Ripple delete the middle piece: 2 s come out of everything.
            let middle = pic()[1].id
            edit("Ripple delete") { TimelineEdit.delete(&$0, [middle], ripple: true) }
            check(abs(p.timeline.duration - (D - 2)) < 0.02, String(format: "ripple delete 2…4 s: %.3f s long (want %.3f)", p.timeline.duration, D - 2))
            check(pic().count == 2 && abs(pic()[1].start - 2) < 1e-6 && abs(pic()[1].sourceIn - 4) < 1e-6,
                  String(format: "picture closes up: second piece at %.3f s plays source from %.3f s", pic()[1].start, pic()[1].sourceIn))

            // 3. Speed the rest up 2×.
            let rest = pic()[1].id
            edit("Speed") { TimelineEdit.setSpeed(&$0, rest, 2) }
            let want = 2 + (D - 4) / 2
            check(abs(p.timeline.duration - want) < 0.02, String(format: "2× on the rest: %.3f s long (want %.3f)", p.timeline.duration, want))
            check(cam().last.map { abs($0.speed - 2) < 1e-9 } ?? false && mic().last.map { abs($0.speed - 2) < 1e-9 } ?? false,
                  "linked camera and mic play at 2× too")

            // Content alignment: the click at source tc now lands at 2 + (tc − 4)/2.
            let map = TimeMap(p.timeline)
            let expected = 2 + (tc - 4) / 2
            let lands = map.timeline(tc)
            check(lands.count == 1 && abs(lands[0] - expected) < 1e-6,
                  String(format: "click at source %.3f s lands at %.3f s (want %.3f)", tc, lands.first ?? -1, expected))
            check(abs((map.source(at: expected) ?? -1) - tc) < 1e-6, "the frame at that time is the click's frame")
            let zoomsBefore = StageProject.zooms(original), zoomsAfter = StageProject.zooms(p)
            check(zoomsBefore == zoomsAfter, "zoom segments untouched (they're in recording time): \(zoomsAfter.count)")
            if let z = zoomsAfter.first(where: { $0.start <= tc && tc < $0.end }) {
                let r = map.ranges(source: z.start, z.end)
                check(r.contains { $0.contains(expected) }, String(format: "the click's zoom shows at %@ on the timeline, around the click",
                                                                 r.map { String(format: "%.2f–%.2f", $0.lowerBound, $0.upperBound) }.joined(separator: ", ")))
            } else { check(false, "a zoom covers the click") }
            // A click inside the cut is gone from the timeline.
            if let gone = doc.events.clicks.first(where: { $0.phase == "down" && $0.t > 2.05 && $0.t < 3.95 }) {
                check(map.timeline(gone.t).isEmpty, String(format: "click at %.2f s (cut) no longer on the timeline", gone.t))
            }

            // Cursor: the compositor finds the cursor where the recording had it at the click.
            let comp = try StageCompositor.make(p, output: CGSize(width: 960, height: 600), blurTaps: 3)
            let compOrig = try StageCompositor.make(original, output: CGSize(width: 960, height: 600), blurTaps: 3)
            if let a = comp.renderer.cursorPoint(t: map.source(at: expected)!), let b = compOrig.renderer.cursorPoint(t: tc) {
                check(hypot(a.x - b.x, a.y - b.y) < 0.5, String(format: "cursor at the click: edited (%.1f, %.1f) vs original (%.1f, %.1f)", a.x, a.y, b.x, b.y))
            } else { check(false, "cursor visible at the click") }

            // 4. Freeze 1 s at timeline 1 s, then move nothing past 0.
            let first = pic()[0].id
            let lenBeforeFreeze = p.timeline.duration
            var freezeID: String?
            edit("Freeze") { freezeID = TimelineEdit.freeze(&$0, first, at: 1, duration: 1) }
            check(freezeID != nil && abs(p.timeline.duration - (lenBeforeFreeze + 1)) < 0.02,
                  String(format: "freeze 1 s at 1 s: %.3f s long (want %.3f)", p.timeline.duration, lenBeforeFreeze + 1))
            check(TimeMap(p.timeline).timeline(tc).first.map { abs($0 - (expected + 1)) < 1e-6 } ?? false, "the click moved 1 s later with the freeze")
            check(mic().allSatisfy { !($0.start < 2 && $0.end > 1.001 && $0.contains(1.5)) }, "mic is silent under the frozen frame")

            // 5. Annotations on an overlay track, a transition, and a move with snapping.
            let L = p.timeline.duration
            var anns: [(Annotation, Double, Double)] = []
            var t1 = Annotation(kind: .text, frame: Rect(x: 0.3, y: 0.08, w: 0.4, h: 0.1), text: "Release checklist")
            t1.animateIn = .scale
            anns.append((t1, 0.2, L - 0.2))
            anns.append((Annotation(kind: .arrow, frame: Rect(x: 0.62, y: 0.62, w: -0.12, h: -0.16)), 0.2, L))
            anns.append((Annotation(kind: .box, frame: Rect(x: 0.15, y: 0.3, w: 0.25, h: 0.2)), 0.2, L))
            anns.append((Annotation(kind: .blur, frame: Rect(x: 0.55, y: 0.2, w: 0.2, h: 0.08)), 0.2, L))
            anns.append((Annotation(kind: .pixelate, frame: Rect(x: 0.55, y: 0.32, w: 0.2, h: 0.08)), 0.2, L))
            var hl = Annotation(kind: .highlight, frame: Rect(x: 0.1, y: 0.25, w: 0.35, h: 0.3)); hl.amount = 0.45
            anns.append((hl, 0.2, 1.2))
            var keys = Annotation(kind: .keystrokes, frame: Rect(x: 0.5, y: 0.88, w: 0, h: 0)); keys.onlyShortcuts = false
            anns.append((keys, 0, L))
            anns.append((Annotation(kind: .spotlight, frame: Rect(x: 0, y: 0, w: 0, h: 0)), expected + 1 - 0.5, expected + 1 + 1))
            anns.append((Annotation(kind: .magnifier, frame: Rect(x: 0, y: 0, w: 0, h: 0)), expected + 1 + 1, min(L, expected + 1 + 3)))
            edit("Add annotations") { tl in
                for (k, (a, s, e)) in anns.enumerated() {
                    let role = Overlays.freeTrackRole(tl, start: s, end: e)
                    tl.withTrack(role: role, kind: .overlay, name: role) { $0.clips.append(a.clip(id: "ann-\(k)", start: s, end: e)) }
                }
            }
            let overlayTracks = p.timeline.tracks(.overlay).count
            check(overlayTracks >= 3, "overlapping annotations spread over \(overlayTracks) annotation tracks")
            func clipStart(_ id: String) -> Double { TimelineEdit.find(p.timeline, id).map { p.timeline.tracks[$0.track].clips[$0.clip].start } ?? -1 }
            let box = "ann-2"
            let boxStart = clipStart(box)
            let snapped = TimelineEdit.snap(boxStart + 1.75, targets: TimelineEdit.snapTargets(p.timeline, excluding: [box]), tolerance: 0.1)
            edit("Move") { TimelineEdit.move(&$0, [box], by: snapped - boxStart) }
            let movedStart = clipStart(box)
            check(abs(movedStart - 2) < 1e-6, String(format: "box dragged to 1.95 s snaps to the clip edge at 2 s (%.3f)", movedStart))
            // Dissolve into the piece after the freeze.
            edit("Transition") { tl in
                guard let i = tl.tracks.firstIndex(where: { $0.role == TrackRole.picture }),
                      let j = tl.tracks[i].clips.firstIndex(where: { abs($0.start - 3) < 1e-6 }) else { return }
                Transition.set(Transition(kind: .dissolve, duration: 0.6), on: &tl.tracks[i].clips[j])
            }
            check(p.timeline.track(role: TrackRole.picture)!.clips.contains { Transition(clip: $0) != nil }, "dissolve set on the piece at 3 s")

            // 6. Undo everything: byte-identical to the original; redo everything: back to the edit.
            let edited = p
            var steps = 0
            while let t = undo.undo(current: p.timeline) { p.timeline = t; steps += 1 }
            check(json(p) == json(original), "undo \(steps) steps: project JSON byte-identical to before (\(json(p).count) bytes)")
            while let t = undo.redo(current: p.timeline) { p.timeline = t }
            check(json(p) == json(edited), "redo all: back to the edited project")

            // 7. Snapshots through the real AVFoundation pipeline (custom compositor, overlays, transitions).
            let snapDir = out.appendingPathComponent("snapshots", isDirectory: true)
            try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
            var look = StageProject.look(p)
            look.outputHeight = 720
            try p.setDocument(StageProject.modeID, look)
            let c = try StageCompositor.make(p)
            let times: [(String, Double)] = [("annotations", 0.9), ("frozen", 1.5), ("dissolve", 3.0),
                                             ("spotlight", expected + 1), ("magnifier", expected + 1 + 1.2), ("typing", typingTime(doc, map: TimeMap(p.timeline)) ?? 2.5)]
            let paths = try snapshots(p, compositor: c, times: times, dir: snapDir)
            check(paths.count == times.count, "snapshots: \(paths.map(\.lastPathComponent).joined(separator: ", "))")
            // The blur box really blurs: compare it against the same frame without annotations.
            var bare = p
            bare.timeline.tracks.removeAll { $0.kind == .overlay }
            let a1 = try frame(p, compositor: c, at: 0.9), a0 = try frame(bare, compositor: try StageCompositor.make(bare), at: 0.9)
            let blurRegion = CGRect(x: 0.55, y: 0.2, width: 0.2, height: 0.08)
            let d = meanDiff(a1, a0, region: blurRegion), dOut = meanDiff(a1, a0, region: CGRect(x: 0.8, y: 0.6, width: 0.15, height: 0.15))
            check(d > 1.5 && dOut < d, String(format: "blur box changes its area (mean diff %.2f) more than an untouched area (%.2f)", d, dOut))

            // 8. Frame alignment: the edited export's frame at the click equals the original's frame at the click.
            let e = try frame(p, compositor: c, at: expected + 1, withOverlays: false)
            var origLook = StageProject.look(original); origLook.outputHeight = 720
            var o = original; try o.setDocument(StageProject.modeID, origLook)
            let f0 = try frame(o, compositor: try StageCompositor.make(o), at: tc, withOverlays: false)
            let diff = meanDiff(e, f0, region: CGRect(x: 0, y: 0, width: 1, height: 1))
            check(diff < 3, String(format: "frame at the click after edits matches the original's (mean diff %.2f of 255)", diff))

            // 9. Export: length and frame rate.
            let mp4 = out.appendingPathComponent("cut-test.mp4")
            let t0 = Date()
            try Blocking.run {
                try await ExportService.export(p, compositor: c, audio: nil, preset: .h264, to: mp4, renderSize: c.outputSize, fps: 30)
            }
            let asset = AVURLAsset(url: mp4)
            let dur = try Blocking.run { try await asset.load(.duration).seconds }
            let fps = try Blocking.run { try await asset.loadTracks(withMediaType: .video).first!.load(.nominalFrameRate) }
            check(abs(dur - p.timeline.duration) < 0.1 && abs(Double(fps) - 30) < 0.5,
                  String(format: "export %.2f s at %.1f fps (want %.2f s, 30) in %.1f s", dur, fps, p.timeline.duration, Date().timeIntervalSince(t0)))

            // 10. Speed keeps pitch: a 2× mic clip is half as long and its zero-crossing rate (≈ pitch) is about the same.
            let rate = 48000.0
            let micTrack = p.timeline.track(role: StageTrack.mic)!
            let src = try AudioMixer.load(p.timeline.source(micTrack.clips.last!.source)!, project: p, rate: rate)
            let seg = Array(src[Int(5 * rate)..<Int(7 * rate)])
            let fast = try TimeStretch.stretch(seg, rate: rate, speed: 2)
            let z0 = zcr(seg), z1 = zcr(fast)
            check(abs(Double(fast.count) - Double(seg.count) / 2) < 2 && abs(z1 - z0) / max(z0, 1e-9) < 0.2,
                  String(format: "2× audio: %d → %d samples, zero crossings %.0f → %.0f per s (pitch kept)", seg.count, fast.count, z0 * rate, z1 * rate))

            // Save the edited project next to the snapshots for a look in the app.
            try json(p).write(to: out.appendingPathComponent("cut-test.project.json"))

            // 11. Edit by transcript: cutting words (source 3.0–4.0 s) ripples the edit, keeps the click's zoom on
            // the click, and undoes byte for byte.
            var q = original
            Transcript.save(Transcript(words: [TimedWord(w: "keep", s: 2.5, e: 2.9), TimedWord(w: "um", s: 3.0, e: 4.0),
                                               TimedWord(w: "next", s: 4.1, e: 4.5)]), to: &q)
            let before = json(q)
            let tUndo = UndoStack<Timeline>()
            tUndo.push(q.timeline, "Cut 1 from transcript")
            CuttingRoomModel.cutTranscript(&q.timeline, [CutRange(start: 3.0, end: 4.0, reason: "filler")])
            check(abs(q.timeline.duration - (D - 1)) < 0.02, String(format: "transcript cut: %.3f s long (want %.3f)", q.timeline.duration, D - 1))
            let qmap = TimeMap(q.timeline)
            check(qmap.timeline(tc).first.map { abs($0 - (tc - 1)) < 1e-6 } ?? false,
                  String(format: "the click at source %.3f s lands at %.3f s (want %.3f)", tc, qmap.timeline(tc).first ?? -1, tc - 1))
            check(StageProject.zooms(q) == StageProject.zooms(original), "transcript cut leaves zoom segments in recording time")
            if let z = StageProject.zooms(q).first(where: { $0.start <= tc && tc < $0.end }) {
                check(qmap.ranges(source: z.start, z.end).contains { $0.contains(tc - 1) },
                      "the click's zoom still shows around the click after the transcript cut")
            } else { check(false, "a zoom covers the click (transcript cut)") }
            check((Transcript.of(q)?.timelineWords(q.timeline).map(\.w) ?? []) == ["keep", "next"], "the cut word is gone from the transcript on the timeline")
            check([StageTrack.camera, StageTrack.mic].allSatisfy { r in (q.timeline.track(role: r)?.clips.count ?? 0) == 2 },
                  "linked camera and mic are cut with the picture")
            if let back = tUndo.undo(current: q.timeline) { q.timeline = back }
            check(json(q) == before, "undo restores the project byte for byte after a transcript cut")

            // 12. Booth plays and exports an edited Stage project through its look, not the raw recording.
            let vo = try VoiceOverCompositor.forProject(q)
            let lookSize = try StageCompositor.make(q).outputSize
            check(!vo.passthroughVideo && vo.renderSize == lookSize,
                  "Booth renders a Stage project's picture through its look (\(vo.renderSize.map { "\(Int($0.width))×\(Int($0.height))" } ?? "passthrough"))")
        } catch {
            check(false, "error: \(error.localizedDescription)")
        }
        print(failed ? "SOME FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }

    static func typingTime(_ doc: RecordingDocument, map: TimeMap) -> Double? {
        for k in doc.events.keys where k.phase == "down" {
            if let t = map.timeline(k.t + 0.4).first { return t }
        }
        return nil
    }

    static func zcr(_ x: [Float]) -> Double {
        guard x.count > 1 else { return 0 }
        var n = 0
        for i in 1..<x.count where (x[i - 1] < 0) != (x[i] < 0) { n += 1 }
        return Double(n) / Double(x.count)
    }

    // MARK: Frames through AVFoundation

    static func frame(_ p: Project, compositor: StageCompositor, at t: Double, withOverlays: Bool = true) throws -> CGImage {
        var q = p
        if !withOverlays { q.timeline.tracks.removeAll { $0.kind == .overlay } }
        return try Blocking.run {
            let b = try await CompositionBuilder.build(q, compositor: compositor, renderSize: compositor.outputSize, fps: 30)
            let g = AVAssetImageGenerator(asset: b.composition).configured()
            g.videoComposition = b.videoComposition
            return try await g.image(at: CompositionBuilder.cm(t)).image
        }
    }

    static func snapshots(_ p: Project, compositor: StageCompositor, times: [(String, Double)], dir: URL) throws -> [URL] {
        try times.map { name, t in
            let img: CGImage
            do { img = try frame(p, compositor: compositor, at: t) } catch {
                throw VideoError.readFailed(String(format: "snapshot %@ at %.2f s: %@", name, t, String(describing: error)))
            }
            let url = dir.appendingPathComponent("\(name).png")
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw VideoError.writeFailed(url.path) }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
            return url
        }
    }

    /// Mean absolute RGB difference (0…255) over a region given as fractions of the frame (top-left origin).
    static func meanDiff(_ a: CGImage, _ b: CGImage, region: CGRect) -> Double {
        func pixels(_ img: CGImage) -> [UInt8] {
            let w = img.width, h = img.height
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return buf
        }
        guard a.width == b.width, a.height == b.height else { return 255 }
        let pa = pixels(a), pb = pixels(b)
        let w = a.width, h = a.height
        let x0 = Int(region.minX * Double(w)), x1 = Int(region.maxX * Double(w))
        let y0 = Int(region.minY * Double(h)), y1 = Int(region.maxY * Double(h))
        var sum = 0.0, n = 0
        for y in max(0, y0)..<min(h, y1) {
            for x in max(0, x0)..<min(w, x1) {
                let i = (y * w + x) * 4
                for c in 0..<3 { sum += abs(Double(pa[i + c]) - Double(pb[i + c])) }
                n += 3
            }
        }
        return n > 0 ? sum / Double(n) : 0
    }
}
