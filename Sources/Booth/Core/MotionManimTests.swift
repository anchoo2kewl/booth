import AVFoundation
import CoreGraphics
import Foundation

/// `Booth motion-manim-test <out-dir>`: the manim-style features of the motion player (features 2) on a demo scene:
/// Write on text, code and TeX; code focus and a token morph; a TeX morph; axes and a graph drawn on, a dot tracing
/// it and the curve morphing; a path shape morph; Create on a shape; Indicate and Circumscribe. Checks that each
/// happens (frames change in the element's box while it should, and hold when it shouldn't), that frames are the
/// same however they're reached, that a live edit rebuilds a morphing element, and the render length. Writes PNGs.
@MainActor
enum MotionManimTests {
    static let scene = #"""
{
 "format": "boothmotion",
 "version": 1,
 "meta": {
  "title": "manim-style demo"
 },
 "canvas": {
  "width": 1920,
  "height": 1080,
  "fps": 60,
  "duration": 14
 },
 "theme": {
  "colors": {
   "paper": "#f2f3ec",
   "ink": "#1d2b24",
   "accent": "#2E7D5B",
   "rust": "#c0592a"
  },
  "background": {
   "color": "paper"
  }
 },
 "assets": {},
 "elements": [
  {
   "id": "title",
   "type": "text",
   "layer": "screen",
   "props": {
    "x": 100,
    "y": 60,
    "text": "Write, Transform, Indicate",
    "size": 64,
    "weight": 700,
    "color": "ink"
   }
  },
  {
   "id": "code",
   "type": "code",
   "layer": "screen",
   "props": {
    "x": 100,
    "y": 200,
    "code": "def total(items):\n    s = 0\n    for x in items:\n        s += x.price\n    return s",
    "lang": "python",
    "size": 30,
    "lineNumbers": true
   }
  },
  {
   "id": "eq",
   "type": "math",
   "layer": "screen",
   "props": {
    "x": 1100,
    "y": 210,
    "tex": "e^{i\\pi} + 1 = 0",
    "size": 72,
    "color": "ink"
   }
  },
  {
   "id": "ax",
   "type": "axes",
   "layer": "screen",
   "props": {
    "x": 1100,
    "y": 560,
    "w": 700,
    "h": 380,
    "xRange": [
     -4,
     4,
     1
    ],
    "yRange": [
     -2,
     2,
     1
    ],
    "stroke": "ink",
    "labelSize": 18
   }
  },
  {
   "id": "g",
   "type": "graph",
   "parent": "ax",
   "props": {
    "fn": "sin(x)",
    "stroke": "accent",
    "strokeWidth": 5,
    "dot": {
     "color": "rust",
     "r": 10
    }
   }
  },
  {
   "id": "shape",
   "type": "path",
   "layer": "screen",
   "props": {
    "x": 300,
    "y": 700,
    "d": "M 40 40 L 260 40 L 260 260 L 40 260 Z",
    "fill": "rgba(46,125,91,0.25)",
    "stroke": "accent",
    "strokeWidth": 4
   }
  },
  {
   "id": "box",
   "type": "shape",
   "layer": "screen",
   "props": {
    "x": 700,
    "y": 760,
    "w": 260,
    "h": 160,
    "shape": "rect",
    "fill": "rgba(192,89,42,0.15)",
    "stroke": "rust",
    "strokeWidth": 4,
    "radius": 20
   }
  }
 ],
 "animations": [
  {
   "target": "title",
   "preset": "Write",
   "start": 0.2,
   "duration": 1.4
  },
  {
   "target": "code",
   "preset": "Write",
   "start": 0.5,
   "duration": 2
  },
  {
   "target": "code",
   "preset": "focus",
   "start": 3,
   "duration": 0.6,
   "params": {
    "lines": [
     2,
     3
    ]
   }
  },
  {
   "target": "code",
   "preset": "Transform",
   "start": 5,
   "duration": 1.6,
   "params": {
    "to": "def total(items, tax=0.13):\n    s = sum(x.price for x in items)\n    return s * (1 + tax)"
   }
  },
  {
   "target": "code",
   "preset": "focus",
   "start": 7.2,
   "duration": 0.6,
   "params": {
    "lines": 3
   }
  },
  {
   "target": "code",
   "preset": "unfocus",
   "start": 9,
   "duration": 0.6
  },
  {
   "target": "eq",
   "preset": "Write",
   "start": 1,
   "duration": 1.6
  },
  {
   "target": "eq",
   "preset": "Transform",
   "start": 6,
   "duration": 1.5,
   "params": {
    "to": "e^{i\\pi} = -1"
   }
  },
  {
   "target": "eq",
   "preset": "Indicate",
   "start": 8.5,
   "duration": 1
  },
  {
   "target": "ax",
   "preset": "Create",
   "start": 2,
   "duration": 1.2
  },
  {
   "target": "g",
   "preset": "Create",
   "start": 3.4,
   "duration": 1.5
  },
  {
   "target": "g",
   "preset": "trace",
   "start": 5,
   "duration": 2.5
  },
  {
   "target": "g",
   "preset": "Transform",
   "start": 8,
   "duration": 1.5,
   "params": {
    "to": "0.25*x^2-1.5"
   }
  },
  {
   "target": "shape",
   "preset": "Create",
   "start": 1.5,
   "duration": 1.2
  },
  {
   "target": "shape",
   "preset": "Transform",
   "start": 10,
   "duration": 1.4,
   "params": {
    "to": "M 150 0 L 185 105 L 295 105 L 205 170 L 240 275 L 150 210 L 60 275 L 95 170 L 5 105 L 115 105 Z"
   }
  },
  {
   "target": "box",
   "preset": "Create",
   "start": 11,
   "duration": 1.2
  },
  {
   "target": "code",
   "preset": "Circumscribe",
   "start": 12.2,
   "duration": 1.4
  }
 ]
}
"""#

    static func run(_ a: [String]) async throws {
        guard let outPath = a.first else { print("usage: Booth motion-manim-test <out-dir>"); exit(2) }
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }

        let bundle = out.appendingPathComponent("manim-demo.boothmotion")
        try? FileManager.default.removeItem(at: bundle)
        guard let o = try JSONSerialization.jsonObject(with: Data(scene.utf8)) as? [String: Any] else { throw VideoError.readFailed("demo scene") }
        _ = try MotionDocument.create(at: bundle, scene: o)
        check(MotionDocument.playerFeatures(bundle.appendingPathComponent("player")) >= 2, "the shipped player has features 2")
        check(FileManager.default.fileExists(atPath: bundle.appendingPathComponent("player/vendor/katex.min.js").path)
              && FileManager.default.fileExists(atPath: bundle.appendingPathComponent("player/vendor/prism.js").path), "KaTeX and Prism are vendored with the player")

        let (p, size) = try await MotionRender.player(bundle, size: CGSize(width: 1280, height: 720))
        defer { p.close() }
        let k = size.width / 1920
        var boxes: [String: CGRect] = [:]
        for id in ["title", "code", "eq", "ax", "shape", "box"] {
            try await p.seek(13.9)
            if let r = await p.rect(id) { boxes[id] = r.insetBy(dx: -24, dy: -24) }
        }
        func frame(_ t: Double) async throws -> CGImage { try await p.frame(at: t, size: size) }
        func region(_ img: CGImage, _ id: String) -> CGImage {
            guard let r = boxes[id] else { return img }
            let px = CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k).integral
                .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
            return img.cropping(to: px) ?? img
        }
        func diff(_ id: String, _ t0: Double, _ t1: Double) async throws -> Double {
            MotionTests.meanDiff(region(try await frame(t0), id), region(try await frame(t1), id))
        }
        func changes(_ id: String, _ t0: Double, _ t1: Double, _ what: String) async throws {
            let d = try await diff(id, t0, t1)
            check(d > 0.6, String(format: "%@ (%@ %.1f→%.1f s: mean diff %.2f)", what, id, t0, t1, d))
        }
        func holds(_ id: String, _ t0: Double, _ t1: Double, _ what: String) async throws {
            let d = try await diff(id, t0, t1)
            check(d < 0.05, String(format: "%@ (%@ %.1f→%.1f s: mean diff %.3f)", what, id, t0, t1, d))
        }

        // Determinism in the middle of morphs and writes.
        for t in [0.9, 5.8, 8.7, 10.7] {
            let a = try await frame(t)
            _ = try await frame(13.0)
            _ = try await frame(0.1)
            let b = try await frame(t)
            let d = MotionTests.meanDiff(a, b)
            if d >= 0.01 { try MotionRender.writePNG(a, to: out.appendingPathComponent("det-a-\(t).png")); try MotionRender.writePNG(b, to: out.appendingPathComponent("det-b-\(t).png")) }
            check(d < 0.01, String(format: "frame at %.1f s is the same however it's reached (mean diff %.3f)", t, d))
        }
        try await changes("title", 0.5, 1.0, "Write: the title is written letter by letter")
        try await holds("title", 2.0, 3.0, "…and holds once written")
        try await changes("eq", 1.0, 1.8, "Write: the equation is written")
        try await changes("code", 0.6, 1.6, "Write: the code is written token by token")
        try await changes("code", 2.9, 3.8, "focus: a box moves to lines 2–3 and the rest dims")
        try await changes("code", 5.3, 5.9, "Transform: code tokens glide, fade and grow")
        try await holds("code", 6.7, 6.95, "…and the new code holds")
        try await changes("eq", 6.2, 6.8, "Transform: matching TeX symbols move")
        try await changes("eq", 8.6, 9.0, "Indicate: the equation flashes")
        try await holds("eq", 9.7, 11.0, "…and settles")
        try await changes("ax", 2.0, 2.8, "Create: the axes draw on")
        try await changes("ax", 3.5, 4.5, "Create: the graph draws on")
        let dot = try await diff("ax", 5.3, 7.0)
        check(dot > 0.1, String(format: "trace: the dot runs along the curve (ax 5.3→7.0 s: mean diff %.2f)", dot))
        try await changes("ax", 8.2, 9.0, "Transform: the curve bends into the next function")
        try await changes("shape", 10.2, 10.9, "Transform: the path's outline reshapes")
        try await holds("shape", 11.5, 13.9, "…into the star, which holds")
        try await changes("box", 11.2, 11.8, "Create: the box's outline draws, then it fills")
        try await changes("code", 12.6, 13.0, "Circumscribe: a frame passes round the code")
        for t in [0.9, 1.8, 3.8, 5.8, 6.6, 8.7, 9.0, 10.7, 12.8, 13.9] {
            try MotionRender.writePNG(try await frame(t), to: out.appendingPathComponent(String(format: "manim_%.1f.png", t)))
        }

        // A live edit rebuilds the code (its morph is rebuilt from the new first state).
        let before = try await frame(4.5)
        try await p.setProps("code", ["code": "def total(items):\n    return sum(items)"])
        let after = try await frame(4.5), mid = try await frame(5.8)
        check(MotionTests.meanDiff(region(before, "code"), region(after, "code")) > 0.3, "a live code edit shows")
        check(MotionTests.meanDiff(region(mid, "code"), region(after, "code")) > 0.3, "…and still morphs to the next state")

        let movie = out.appendingPathComponent("manim-demo-540p.mp4")
        let r = try await MotionRender.movie(bundle: bundle, to: movie, size: CGSize(width: 960, height: 540), fps: 30)
        let dur = try await AVURLAsset(url: movie).load(.duration).seconds
        check(abs(dur - 14) < 1.0 / 30 + 0.001, String(format: "540p30 render: %.3f s, %d frames in %.1f s", dur, r.frames, r.seconds))
        print(failed ? "SOME FAILED" : "ALL PASS")
        print("out: \(out.path)")
        if failed { exit(1) }
    }
}
