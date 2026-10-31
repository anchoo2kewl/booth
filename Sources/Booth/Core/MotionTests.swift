import AVFoundation
import CoreGraphics
import Foundation

/// `Booth motion-test <bundle> <out-dir> [compare-dir]`: checks that a motion document renders the same frame however it's
/// reached, that a text edit and a move (live through setProps, and saved through ops) show up in renders, and
/// that the exported movie has exactly the scene's length. With `compare-dir` (PNG stills named `<name>_<t>.png`
/// from another renderer, e.g. the Playwright harness), frames are compared to those too.
@MainActor
enum MotionTests {
    static func run(_ a: [String]) async throws {
        guard a.count >= 2 else { print("usage: Booth motion-test <bundle> <out-dir> [compare-dir]"); exit(2) }
        let src = URL(fileURLWithPath: a[0])
        let out = URL(fileURLWithPath: a[1], isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // Work on a copy: the test edits the scene.
        let bundle = try MotionDocument.copy(src, into: out.appendingPathComponent("work"))
        let ok = try await check(bundle: bundle, out: out, compare: a.count > 2 ? URL(fileURLWithPath: a[2]) : nil, name: src.deletingPathExtension().lastPathComponent)
        print(ok ? "ALL PASS" : "SOME FAILED")
        if !ok { exit(1) }
    }

    static func check(bundle: URL, out: URL, compare: URL?, name: String) async throws -> Bool {
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
        var doc = try MotionDocument.load(bundle)
        let size = CGSize(width: doc.width, height: doc.height)

        // 1. Load and API.
        let (p, s) = try await MotionRender.player(bundle)
        defer { p.close() }
        check(abs(p.duration - doc.duration) < 0.01 && p.canvas == size,
              String(format: "player loads: %.2f s, %.0f×%.0f @ %.0f fps", p.duration, p.canvas.width, p.canvas.height, p.fps))

        // 2. Determinism: the same time, reached from different places, gives the same pixels.
        let t = min(doc.duration * 0.45, doc.duration - 0.1)
        let f1 = try await p.frame(at: t, size: s)
        _ = try await p.frame(at: doc.duration * 0.9, size: s)
        _ = try await p.frame(at: 0.1, size: s)
        let f2 = try await p.frame(at: t, size: s)
        let diff = meanDiff(f1, f2)
        check(diff < 0.05, String(format: "frame at %.2f s identical however it's reached (mean diff %.3f/255)", t, diff))
        try MotionRender.writePNG(f1, to: out.appendingPathComponent(String(format: "%@_%.2f.png", name, t)))

        // 3. Compare with another renderer's stills, if given.
        if let compare, let stills = try? FileManager.default.contentsOfDirectory(at: compare, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "png" && $0.lastPathComponent.hasPrefix(name + "_") }) {
            for still in stills.prefix(6) {
                let ts = still.deletingPathExtension().lastPathComponent.split(separator: "_").last.flatMap { Double($0) } ?? 0
                guard let ref = loadImage(still) else { continue }
                let mine = try await p.frame(at: ts, size: CGSize(width: ref.width, height: ref.height))
                try MotionRender.writePNG(mine, to: out.appendingPathComponent(String(format: "booth_%@_%.2f.png", name, ts)))
                let d = meanDiff(mine, ref)
                check(d < 6, String(format: "matches the reference render at %.2f s (mean diff %.2f/255)", ts, d))
            }
        }

        // 4. A live edit (setProps) shows up without reloading.
        let texts = doc.elements.filter { $0["type"] as? String == "text" }
        let movable = doc.elements.first { ["sprite", "shape"].contains($0["type"] as? String ?? "") && $0["parent"] == nil }
        guard let text = texts.first?["id"] as? String, let mover = movable?["id"] as? String else {
            check(false, "the scene has a text and a sprite/shape to edit")
            return !failed
        }
        // Pick a time when both are on screen.
        var probe = t
        for k in 0..<20 {
            let tt = doc.duration * (0.5 + Double(k) * 0.025)
            try await p.seek(tt)
            let a = await p.rect(text), b = await p.rect(mover)
            let screen = CGRect(origin: .zero, size: size).insetBy(dx: 40, dy: 40)
            if let a, let b, a.width > 1, b.width > 1, screen.contains(CGPoint(x: a.midX, y: a.midY)), screen.intersects(b) { probe = tt; break }
        }
        let before = try await p.frame(at: probe, size: s)
        let r0 = await p.rect(mover)
        let px = (doc.props(mover)["x"] as? Double) ?? 0
        try await p.setProps(text, ["text": "EDITED BY BOOTH"])
        try await p.setProps(mover, ["x": px + 160])
        let after = try await p.frame(at: probe, size: s)
        let r1 = await p.rect(mover)
        let moved = (r1?.minX ?? 0) - (r0?.minX ?? 0)
        check(meanDiff(before, after) > 0.05, String(format: "live setProps edit changes the frame (mean diff %.2f)", meanDiff(before, after)))
        check(r0 != nil && r1 != nil && moved > 20, String(format: "moved '%@' by %.0f px on screen (asked 160 world px)", mover, moved))
        try MotionRender.writePNG(after, to: out.appendingPathComponent("edited-live.png"))

        // 5. The same edit through ops, saved, and rendered from the file.
        let log = try doc.apply([["op": "set", "id": text, "props": ["text": "EDITED BY BOOTH"]], ["op": "set", "id": mover, "props": ["x": px + 160]]])
        try doc.save()
        let (p2, s2) = try await MotionRender.player(bundle)
        let fromFile = try await p2.frame(at: probe, size: s2)
        p2.close()
        let same = meanDiff(fromFile, after)
        check(same < 0.5, String(format: "saved ops (%@) render the same as the live edit (mean diff %.3f)", log.joined(separator: "; "), same))
        doc = try MotionDocument.load(bundle)
        check((doc.props(text)["text"] as? String) == "EDITED BY BOOTH", "scene.json keeps the edit")

        // 6. Export: the movie is exactly the scene's length.
        let movie = out.appendingPathComponent("\(name)-540p.mp4")
        let r = try await MotionRender.movie(bundle: bundle, to: movie, size: CGSize(width: (doc.width / doc.height * 540).rounded(), height: 540), fps: 30)
        let asset = AVURLAsset(url: movie)
        let dur = try await asset.load(.duration).seconds
        check(abs(dur - doc.duration) < 1.0 / 30 + 0.001, String(format: "540p30 render: %.3f s for a %.3f s scene, %d frames in %.1f s (%.1f frames/s)",
                                                             dur, doc.duration, r.frames, r.seconds, Double(r.frames) / r.seconds))
        return !failed
    }

    static func loadImage(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Mean absolute difference per channel (0–255), both drawn into the same RGBA layout.
    static func meanDiff(_ a: CGImage, _ b: CGImage) -> Double {
        let w = min(a.width, b.width), h = min(a.height, b.height)
        func pixels(_ img: CGImage) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return buf
        }
        let pa = pixels(a), pb = pixels(b)
        var sum = 0
        for i in stride(from: 0, to: pa.count, by: 4) {
            sum += abs(Int(pa[i]) - Int(pb[i])) + abs(Int(pa[i + 1]) - Int(pb[i + 1])) + abs(Int(pa[i + 2]) - Int(pb[i + 2]))
        }
        return Double(sum) / Double(w * h * 3)
    }
}
