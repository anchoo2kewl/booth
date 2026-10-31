import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders a `.boothmotion` bundle by seeking its player frame by frame in an offscreen web view: single frames
/// (PNG) and whole movies (the project's picture). Frames are exact: the player's seek(t) is deterministic.
@MainActor
enum MotionRender {
    /// A player for `bundle`, offscreen, sized so its stage fills `size` pixels.
    static func player(_ bundle: URL, size: CGSize? = nil, scene: Data? = nil, editor: Bool = false) async throws -> (MotionPlayer, CGSize) {
        let doc = try MotionDocument.load(bundle)
        let out = size ?? CGSize(width: doc.width, height: doc.height)
        let p = MotionPlayer(bundle: bundle, offscreen: true, viewSize: out, editor: editor)
        let scale = p.webView.window?.backingScaleFactor ?? 1
        p.setViewSize(CGSize(width: out.width / scale, height: out.height / scale))
        try await p.load(scene: scene)
        return (p, out)
    }

    static func frame(bundle: URL, at t: Double, size: CGSize? = nil) async throws -> CGImage {
        let (p, s) = try await player(bundle, size: size)
        defer { p.close() }
        return try await p.frame(at: t, size: s)
    }

    static func writePNG(_ img: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw VideoError.writeFailed(url.lastPathComponent) }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw VideoError.writeFailed(url.lastPathComponent) }
    }

    /// The whole scene as an H.264 movie (silent): the picture Booth voices and Cutting Room edits.
    @discardableResult
    static func movie(bundle: URL, to url: URL, size: CGSize? = nil, fps: Double? = nil,
                      progress: ((Double) -> Void)? = nil) async throws -> (frames: Int, seconds: Double) {
        let t0 = Date()
        let (p, out) = try await player(bundle, size: size)
        defer { p.close() }
        let rate = fps ?? p.fps
        let frames = max(1, Int((p.duration * rate).rounded()))
        try? FileManager.default.removeItem(at: url)
        let w = Int(out.width), h = Int(out.height)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: min(Int(Double(w * h) * rate * 0.16), 60_000_000),
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw VideoError.writeFailed(writer.error?.localizedDescription ?? "motion render") }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            try Task.checkCancellation()
            let img = try await p.frame(at: Double(i) / rate, size: out)
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw VideoError.writeFailed("no pixel buffer pool") }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let buffer = pb else { throw VideoError.writeFailed("pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(rate.rounded())))
            if i % 10 == 0 { progress?(Double(i) / Double(frames)) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate.rounded())))
        await writer.finishWriting()
        if writer.status != .completed { throw VideoError.writeFailed(writer.error?.localizedDescription ?? "motion render") }
        progress?(1)
        return (frames, Date().timeIntervalSince(t0))
    }
}

/// Command-line access. WebKit needs the main run loop, so these run inside NSApplication instead of blocking.
///   Booth motion-frame <bundle> <t> <out.png> [height]
///   Booth motion-render <bundle> <out.mp4> [height] [fps]
///   Booth motion-sheet <bundle> <out.jpg> <tile-width> <t,t,…> [columns]   frames as one small JPEG (for MCP)
///   Booth motion-outline <bundle>
///   Booth motion-edit <bundle> <ops.json>            apply ops (see MotionDocument) and save
enum MotionCLI {
    static func run(_ cmd: String, _ a: [String]) -> Bool {
        guard ["motion-frame", "motion-render", "motion-sheet", "motion-outline", "motion-edit", "motion-test", "motion-manim-test", "board-edit-test"].contains(cmd) else { return false }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                try await main(cmd, a)
                exit(0)
            } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
        }
        app.run()
        return true
    }

    private static func size(_ bundle: URL, height: String?) throws -> CGSize? {
        guard let h = height.flatMap(Double.init) else { return nil }
        let d = try MotionDocument.load(bundle)
        var w = (d.width / d.height * h).rounded()
        if Int(w) % 2 != 0 { w += 1 }
        return CGSize(width: w, height: h)
    }

    @MainActor
    static func main(_ cmd: String, _ a: [String]) async throws {
        switch cmd {
        case "motion-frame":
            guard a.count >= 3, let t = Double(a[1]) else { print("usage: Booth motion-frame <bundle> <t> <out.png> [height]"); exit(2) }
            let b = URL(fileURLWithPath: a[0])
            let img = try await MotionRender.frame(bundle: b, at: t, size: try size(b, height: a.count > 3 ? a[3] : nil))
            try MotionRender.writePNG(img, to: URL(fileURLWithPath: a[2]))
            print(a[2])
        case "motion-render":
            guard a.count >= 2 else { print("usage: Booth motion-render <bundle> <out.mp4> [height] [fps]"); exit(2) }
            let b = URL(fileURLWithPath: a[0])
            let r = try await MotionRender.movie(bundle: b, to: URL(fileURLWithPath: a[1]), size: try size(b, height: a.count > 2 ? a[2] : nil),
                                                 fps: a.count > 3 ? Double(a[3]) : nil)
            print(String(format: "%@  %d frames in %.1f s (%.1f frames/s)", a[1], r.frames, r.seconds, Double(r.frames) / r.seconds))
        case "motion-sheet":
            guard a.count >= 4 else { print("usage: Booth motion-sheet <bundle> <out.jpg> <tile-width> <t,t,…> [columns]"); exit(2) }
            let b = URL(fileURLWithPath: a[0])
            let tw = Int(a[2]) ?? 320
            let times = a[3].split(separator: ",").compactMap { Double($0) }
            let d = try MotionDocument.load(b)
            let h = (Double(tw) * d.height / d.width).rounded()
            let (p, size) = try await MotionRender.player(b, size: CGSize(width: Double(tw), height: h))
            var tiles: [LookSheet.Tile] = []
            for t in times { tiles.append(LookSheet.Tile(t: t, image: try await p.frame(at: t, size: size))) }
            p.close()
            let cols = a.count > 4 ? Int(a[4]) ?? 3 : (times.count <= 4 ? times.count : times.count <= 9 ? 3 : 4)
            guard let sheet = tiles.count == 1 ? tiles[0].image : LookSheet.sheet(tiles, tileWidth: tw, columns: cols) else { throw VideoError.writeFailed("sheet") }
            try LookSheet.jpeg(sheet, quality: 0.7).write(to: URL(fileURLWithPath: a[1]))
            print("\(a[1]) \(sheet.width)×\(sheet.height)")
        case "motion-outline":
            guard let path = a.first else { print("usage: Booth motion-outline <bundle>"); exit(2) }
            let d = try MotionDocument.load(URL(fileURLWithPath: path))
            print(String(decoding: try JSONSerialization.data(withJSONObject: d.outline(), options: [.sortedKeys]), as: UTF8.self))
        case "motion-edit":
            guard a.count >= 2 else { print("usage: Booth motion-edit <bundle> <ops.json>"); exit(2) }
            var d = try MotionDocument.load(URL(fileURLWithPath: a[0]))
            let ops = try JSONSerialization.jsonObject(with: try Data(contentsOf: URL(fileURLWithPath: a[1]))) as? [[String: Any]] ?? []
            for line in try d.apply(ops) { print(line) }
            try d.save()
        case "motion-manim-test":
            try await MotionManimTests.run(a)
        case "motion-test":
            try await MotionTests.run(a)
        case "board-edit-test":
            try await BoardEditTests.run(a)
        default:
            break
        }
    }
}
