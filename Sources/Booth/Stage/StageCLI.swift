import AVFoundation
import CoreImage
import Foundation

// Headless Stage commands, for checking the polish pipeline without the GUI:
//   Booth make-test-recording <dir>                         a synthetic .boothrec
//   Booth render-frame <boothrec> <t> <out.png> [look]      one polished frame
//   Booth render-test <boothrec> <out.mp4|mov> [look] [height] [fps] [h264|hevc|prores]
//   Booth stage-check <boothrec> <out-dir>                  determinism, zoom, cursor and export checks

enum StageCLI {
    static func run(_ cmd: String, _ a: [String]) -> Bool {
        switch cmd {
        case "make-test-recording":
            guard let dir = a.first else { usage("make-test-recording <dir>") }
            do {
                let t0 = Date()
                try TestRecording.make(at: URL(fileURLWithPath: dir))
                print(String(format: "%@ (%.1f s)", dir, Date().timeIntervalSince(t0)))
            } catch { fail(error) }
        case "render-frame":
            guard a.count >= 3, let t = Double(a[1]) else { usage("render-frame <boothrec> <t> <out.png> [look]") }
            do {
                let look = try lookArg(a.count > 3 ? a[3] : nil)
                let r = try Renderer(recording: URL(fileURLWithPath: a[0]), look: look)
                try r.writePNG(t: t, to: URL(fileURLWithPath: a[2]))
                print(a[2])
            } catch { fail(error) }
        case "render-test":
            guard a.count >= 2 else { usage("render-test <boothrec> <out.mp4|mov> [look] [height] [fps] [h264|hevc|prores]") }
            do {
                var look = try lookArg(a.count > 2 ? a[2] : nil)
                if a.count > 3, let h = Double(a[3]) { look.outputHeight = h }
                if a.count > 4, let f = Double(a[4]) { look.fps = f }
                let preset: ExportPreset = a.count > 5 ? (ExportPreset(rawValue: a[5]) ?? .h264) : .h264
                let s = try export(URL(fileURLWithPath: a[0]), look: look, preset: preset, to: URL(fileURLWithPath: a[1]))
                print(s)
            } catch { fail(error) }
        case "stage-check":
            guard a.count >= 2 else { usage("stage-check <boothrec> <out-dir>") }
            check(URL(fileURLWithPath: a[0]), out: URL(fileURLWithPath: a[1], isDirectory: true))
        default:
            return false
        }
        return true
    }

    private static func usage(_ s: String) -> Never { print("usage: Booth \(s)"); exit(2) }
    private static func fail(_ e: Error) -> Never { print("error: \(e.localizedDescription)"); exit(1) }

    static func lookArg(_ s: String?) throws -> StageLook {
        guard let s else { return StageLook.presets[0] }
        if s.hasSuffix(".json") { return try StageLook.load(URL(fileURLWithPath: s)) }
        guard let l = StageLook.preset(s) else {
            throw VideoError.readFailed("No look '\(s)'. Built in: \(StageLook.presets.map(\.name).joined(separator: ", "))")
        }
        return l
    }

    // MARK: Rendering single frames

    /// Renders frames straight from the recording's files (no AVComposition), for snapshots and checks.
    final class Renderer {
        let doc: RecordingDocument
        let renderer: StageRenderer
        let context = CIContext(options: [.cacheIntermediates: false])
        private let screenGen: AVAssetImageGenerator?
        private let cameraGen: AVAssetImageGenerator?

        init(recording: URL, look: StageLook, zooms: [ZoomSegment]? = nil, layouts: [LayoutSegment] = [], blurTaps: Int = 12) throws {
            doc = try RecordingDocument.load(recording)
            let z = zooms ?? (look.zoom.auto ? AutoZoom.segments(events: doc.events, duration: doc.duration, level: look.zoom.level,
                                                                 includeTyping: look.zoom.includeTyping) : [])
            renderer = StageRenderer(scene: StageScene(doc: doc, look: look, zooms: z, layouts: layouts), blurTaps: blurTaps)
            func gen(_ u: URL?) -> AVAssetImageGenerator? {
                guard let u else { return nil }
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: u))
                g.requestedTimeToleranceBefore = .zero
                g.requestedTimeToleranceAfter = .zero
                g.appliesPreferredTrackTransform = true
                return g
            }
            screenGen = gen(doc.screenURL)
            cameraGen = look.camera.hidden ? nil : gen(doc.cameraURL)
        }

        func sourceFrame(_ g: AVAssetImageGenerator?, at t: Double) -> CIImage? {
            guard let g, t >= 0 else { return nil }
            let r = try? Blocking.run { try await g.image(at: CMTime(seconds: t, preferredTimescale: 600)).image }
            return r.map { CIImage(cgImage: $0) }
        }

        func frame(t: Double, screen: CIImage? = nil, camera: CIImage? = nil) -> CIImage {
            let s = screen ?? sourceFrame(screenGen, at: t)
            let c = camera ?? sourceFrame(cameraGen, at: t - doc.manifest.start(of: "camera"))
            return renderer.render(t: t, screen: s, camera: c)
        }

        func bitmap(_ img: CIImage) -> [UInt8] {
            let r = CGRect(origin: .zero, size: renderer.size)
            var bytes = [UInt8](repeating: 0, count: Int(r.width) * Int(r.height) * 4)
            context.render(img, toBitmap: &bytes, rowBytes: Int(r.width) * 4, bounds: r, format: .RGBA8,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return bytes
        }

        func writePNG(t: Double, to url: URL) throws {
            let img = frame(t: t)
            try context.writePNGRepresentation(of: img.cropped(to: CGRect(origin: .zero, size: renderer.size)), to: url,
                                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }

    // MARK: Export

    /// Export a recording through the real path (project → composition → custom compositor → encoder).
    static func export(_ rec: URL, look: StageLook, preset: ExportPreset, to url: URL) throws -> String {
        let p = try StageProject.make(id: "render-test", title: "Render test", recording: rec, look: look)
        let comp = try StageCompositor.make(p, look: look)
        let t0 = Date()
        try Blocking.run {
            try await ExportService.export(p, compositor: comp, audio: nil, preset: preset, to: url,
                                           renderSize: comp.outputSize, fps: look.fps)
        }
        let secs = Date().timeIntervalSince(t0)
        let asset = AVURLAsset(url: url)
        let (dur, fps, size) = try Blocking.run { () -> (Double, Float, CGSize) in
            let v = try await asset.loadTracks(withMediaType: .video).first
            return (try await asset.load(.duration).seconds, try await v?.load(.nominalFrameRate) ?? 0,
                    try await v?.load(.naturalSize) ?? .zero)
        }
        let frames = dur * look.fps
        return String(format: "%@: %.2f s, %.2f fps, %.0f×%.0f, rendered in %.1f s (%.1f frames/s)",
                      url.path, dur, fps, size.width, size.height, secs, frames / secs)
    }

    // MARK: Checks

    static func check(_ rec: URL, out: URL) {
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let doc = try RecordingDocument.load(rec)
            let look = StageLook.presets[0]

            // 1. Auto-zoom follows the rules, checked against an independent computation on a hand-made log.
            var ev = EventLog()
            for t in [1.0, 2.0, 10.0, 18.6] { ev.clicks.append(.init(t: t, x: 100, y: 100, button: "left", phase: "down", count: 1)) }
            let segs = AutoZoom.segments(events: ev, duration: 20, level: 2, includeTyping: false)
            let want: [(Double, Double)] = [(0.7, 4.5), (9.7, 12.5), (18.3, 19.2)]
            check(segs.count == want.count && zip(segs, want).allSatisfy { abs($0.start - $1.0) < 1e-9 && abs($0.end - $1.1) < 1e-9 },
                  "auto-zoom rules: clicks 1, 2, 10, 18.6 in 20 s → \(segs.map { String(format: "%.1f–%.1f", $0.start, $0.end) })")
            let real = AutoZoom.segments(events: doc.events, duration: doc.duration)
            let downs = doc.events.clicks.filter(\.isDown).filter { $0.t <= doc.duration - 1 }
            let covered = downs.allSatisfy { c in real.contains { $0.start <= max(c.t - 0.3, 0.001) + 1e-9 && $0.end >= min(c.t + 2.5, doc.duration - 0.8) - 1e-9 } }
            let gaps = zip(real, real.dropFirst()).allSatisfy { $1.start - $0.end > AutoZoom.mergeGap }
            check(covered && gaps, "recording's zooms cover every click (−0.3/+2.5 s) and are > 2.5 s apart: "
                  + real.map { String(format: "%.2f–%.2f", $0.start, $0.end) }.joined(separator: ", "))

            // 2. The cursor: smoothed path stays inside the recorded path's bounds, ignores the shake, lands on clicks.
            let track = CursorTrack(events: doc.events, duration: doc.duration, settings: look.cursor)
            let xs = doc.events.moves.map(\.x), ys = doc.events.moves.map(\.y)
            // Bounds without the one-sample spike (which must be ignored).
            let shakeless = doc.events.moves.filter { m in !(m.t > 4.9 && m.t < 5.05 && m.x > 1500) }
            let bx = (shakeless.map(\.x).min()!, shakeless.map(\.x).max()!), by = (shakeless.map(\.y).min()!, shakeless.map(\.y).max()!)
            var outside = 0, worst = 0.0, maxX5 = 0.0
            var t = 0.0
            while t < doc.duration {
                if let s = track.state(at: t) {
                    let dx = max(bx.0 - s.position.x, s.position.x - bx.1, 0), dy = max(by.0 - s.position.y, s.position.y - by.1, 0)
                    if dx > 2 || dy > 2 { outside += 1; worst = max(worst, max(dx, dy)) }
                    if t > 4.9, t < 5.3 { maxX5 = max(maxX5, s.position.x) }
                }
                t += 1 / 120
            }
            check(outside == 0, "smoothed cursor stays within the recorded path's bounds (\(outside) samples outside, worst \(String(format: "%.1f", worst)) px)")
            check(maxX5 < 1200, String(format: "shake spike ignored (cursor x ≤ %.0f px while the raw log jumps to %.0f)", maxX5, xs.max() ?? 0))
            let clickErr = downs.map { c -> Double in
                let s = track.state(at: c.t)!.position
                return hypot(s.x - c.x, s.y - c.y)
            }
            check(clickErr.allSatisfy { $0 < 12 }, "smoothed cursor is on each click when it happens: "
                  + clickErr.map { String(format: "%.1f px", $0) }.joined(separator: ", "))
            _ = ys
            // Hidden while idle (last move ~5.1 s, idle 2 s → hidden from ~7.1 s until it moves at 8.4 s), and while typing.
            let idle = track.state(at: 7.9)?.opacity ?? 1, moving = track.state(at: 9.0)?.opacity ?? 0
            check(idle < 0.05 && moving > 0.95, String(format: "hides when idle (opacity %.2f at 7.9 s) and returns on movement (%.2f at 9.0 s)", idle, moving))

            // 3. Determinism: the same frame, reached three ways, is the same pixels.
            let r1 = try Renderer(recording: rec, look: look)
            let screen = r1.sourceFrame(AVAssetImageGenerator(asset: AVURLAsset(url: doc.screenURL!)).configured(), at: 5.5)
            let a = r1.bitmap(r1.frame(t: 5.5, screen: screen))
            _ = r1.bitmap(r1.frame(t: 9.0, screen: screen)); _ = r1.bitmap(r1.frame(t: 2.0, screen: screen))
            let b = r1.bitmap(r1.frame(t: 5.5, screen: screen))
            let r2 = try Renderer(recording: rec, look: look)
            _ = r2.bitmap(r2.frame(t: 11.0, screen: screen))
            let c = r2.bitmap(r2.frame(t: 5.5, screen: screen))
            check(a == b && b == c, "frame at 5.5 s identical when rendered first, after seeking to 9 and 2 s, and in a new scene after 11 s")

            // 4. The zoomed screen never shows past its edges (always covers its frame).
            var gapsShown = 0
            t = 0
            while t < doc.duration {
                let g = r1.renderer.scene.geometry(at: t)
                if g.zoom > 1.0005, g.screen.minX > g.frame.minX + 0.5 || g.screen.maxX < g.frame.maxX - 0.5
                    || g.screen.minY > g.frame.minY + 0.5 || g.screen.maxY < g.frame.maxY - 0.5 { gapsShown += 1 }
                t += 1 / 60
            }
            check(gapsShown == 0, "zoomed screen always covers its frame (\(gapsShown) frames show an edge)")

            // 5. Snapshots, for looking at.
            for (name, tt) in [("overview", 0.5), ("zoom-sidebar", 2.2), ("typing", 5.4), ("idle", 7.9), ("save-click", 9.56), ("edge", 11.3)] {
                try r1.writePNG(t: tt, to: out.appendingPathComponent("\(name).png"))
            }
            for l in ["Dusk", "Paper", "Vertical", "Glass", "Plain"] {
                let r = try Renderer(recording: rec, look: StageLook.preset(l)!)
                try r.writePNG(t: 0.5, to: out.appendingPathComponent("look-\(l.lowercased()).png"))
                try r.writePNG(t: 5.4, to: out.appendingPathComponent("look-\(l.lowercased())-zoomed.png"))
            }

            // Layouts: side by side, camera only, screen only (each fully settled, mid-segment).
            let segs2 = [LayoutSegment(start: 0, end: 4, layout: .sideBySide), LayoutSegment(start: 4, end: 7, layout: .cameraOnly),
                         LayoutSegment(start: 7, end: 9, layout: .screenOnly)]
            let rl = try Renderer(recording: rec, look: look, layouts: segs2)
            for (name, tt) in [("layout-side-by-side", 3.5), ("layout-camera-only", 6.5), ("layout-screen-only", 8.8)] {
                try rl.writePNG(t: tt, to: out.appendingPathComponent("\(name).png"))
            }
            let side = rl.renderer.scene.geometry(at: 3.5), camOnly = rl.renderer.scene.geometry(at: 6.5)
            check(side.camera.minX >= side.frame.maxX - 1 && camOnly.camera.width >= rl.renderer.size.width - 1
                  && rl.renderer.scene.geometry(at: 8.8).cameraOpacity < 0.02,
                  "layouts settle: camera beside the screen, filling the frame, then gone")

            // 6. Speed: pure rendering at 1080p (source frames decoded once), as the compositor does per frame.
            let n = 120
            let t0 = Date()
            for i in 0..<n { _ = r1.bitmap(r1.frame(t: 1.0 + Double(i) / 60, screen: screen)) }
            let fps = Double(n) / Date().timeIntervalSince(t0)
            print(String(format: "INFO render speed at %.0f×%.0f: %.0f frames/s (to a CPU bitmap, zooming span)",
                         r1.renderer.size.width, r1.renderer.size.height, fps))

            // 7. Export through the real path: duration, frame rate and size.
            let mp4 = out.appendingPathComponent("export.mp4")
            let summary = try export(rec, look: look, preset: .h264, to: mp4)
            let asset = AVURLAsset(url: mp4)
            let (dur, nfps, size) = try Blocking.run { () -> (Double, Float, CGSize) in
                let v = try await asset.loadTracks(withMediaType: .video).first
                return (try await asset.load(.duration).seconds, try await v?.load(.nominalFrameRate) ?? 0,
                        try await v?.load(.naturalSize) ?? .zero)
            }
            let want1 = look.outputSize(screen: doc.size)
            check(abs(dur - doc.duration) < 0.1 && abs(Double(nfps) - look.fps) < 1 && size == want1,
                  "export: \(summary) (want \(doc.duration) s, \(look.fps) fps, \(Int(want1.width))×\(Int(want1.height)))")
        } catch {
            print("FAIL \(error.localizedDescription)")
            failed = true
        }
        exit(failed ? 1 : 0)
    }
}

extension AVAssetImageGenerator {
    func configured() -> AVAssetImageGenerator {
        requestedTimeToleranceBefore = .zero
        requestedTimeToleranceAfter = .zero
        appliesPreferredTrackTransform = true
        return self
    }
}
