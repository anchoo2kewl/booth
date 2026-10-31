import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Seeing a project in one small image: a contact sheet of frames (timestamps burned in) or one frame, optionally
// cropped, as a JPEG. Frames come through the project's own compositor (the polished, edited picture with
// annotations and captions), or straight from the source file with `raw`.

enum LookSheet {
    struct Tile { var t: Double; var image: CGImage? }

    /// The compositor that draws a project's finished picture, sized for looking (not exporting).
    static func previewCompositor(_ p: Project, height: Double) throws -> (any Compositor, CGSize?) {
        var comp: any Compositor
        var size: CGSize?
        if StageProject.isStage(p) {
            var look = StageProject.look(p)
            look.outputHeight = min(look.outputHeight, height)
            let src = CGSize(width: StageProject.recordingSource(p)?.width ?? 1920, height: StageProject.recordingSource(p)?.height ?? 1080)
            let sc = try StageCompositor.make(p, look: look, output: look.outputSize(screen: src), blurTaps: 4)
            comp = sc
            size = sc.outputSize
        } else {
            comp = try VoiceOverCompositor.forProject(p)
        }
        let s = FinishSettings.of(p)
        let caps = Captions.read(p.timeline)
        if s.export.burnCaptions, !caps.isEmpty {
            comp = CaptionedCompositor(base: comp, captions: caps, style: s.captionStyle)
        }
        if size == nil, !comp.passthroughVideo, let w = p.timeline.sources.first(where: { $0.hasVideo == true })?.width,
           let h = p.timeline.sources.first(where: { $0.hasVideo == true })?.height, h > 0 {
            let k = min(1, height / Double(h))
            size = CGSize(width: (Double(w) * k / 2).rounded() * 2, height: (Double(h) * k / 2).rounded() * 2)
        }
        return (comp, size)
    }

    /// Frames at timeline times `times`.
    static func frames(_ p: Project, times: [Double], maxWidth: Double, raw: Bool) throws -> [Tile] {
        if raw {
            guard let url = StageProject.recordingURL(p).flatMap({ try? RecordingDocument.load($0).screenURL }) ?? Transcript.pictureSourceURL(p)
                ?? (p.videoPath.isEmpty ? nil : URL(fileURLWithPath: p.videoPath)) else {
                throw MCPError("No picture")
            }
            let map = TimeMap(p.timeline)
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: url)).configured()
            g.maximumSize = CGSize(width: maxWidth, height: maxWidth)
            return times.map { t in
                let s = map.pieces.isEmpty ? t : map.nearestSource(at: t)
                return Tile(t: t, image: try? Blocking.run { try await g.image(at: CompositionBuilder.cm(s)).image })
            }
        }
        let (comp, size) = try previewCompositor(p, height: maxWidth >= 1280 ? 1080 : 720)
        let images: [CGImage?] = try Blocking.run {
            let b = try await CompositionBuilder.build(p, compositor: comp, renderSize: size, fps: 30)
            let g = AVAssetImageGenerator(asset: b.composition).configured()
            g.videoComposition = b.videoComposition
            g.maximumSize = CGSize(width: maxWidth, height: maxWidth)
            var out: [CGImage?] = []
            for t in times {
                let c = CompositionBuilder.cm(min(max(0, t), max(0, p.timeline.duration - 0.02)))
                out.append(try? await g.image(at: c).image)
            }
            return out
        }
        return zip(times, images).map { Tile(t: $0, image: $1) }
    }

    /// Times spread evenly over `from…to`: the middle of each of `count` equal parts.
    static func spread(from: Double, to: Double, count: Int) -> [Double] {
        let n = max(1, count)
        return (0..<n).map { from + (Double($0) + 0.5) * (to - from) / Double(n) }
    }

    /// Tiles in a grid, each with its time in the corner.
    static func sheet(_ tiles: [Tile], tileWidth: Int, columns: Int) -> CGImage? {
        guard let first = tiles.compactMap(\.image).first else { return nil }
        let tw = tileWidth, th = max(1, Int((Double(tileWidth) * Double(first.height) / Double(first.width)).rounded()))
        let cols = max(1, min(columns, tiles.count)), rows = (tiles.count + cols - 1) / cols
        let gap = 4
        let W = cols * tw + (cols - 1) * gap, H = rows * th + (rows - 1) * gap
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.interpolationQuality = .high
        for (i, tile) in tiles.enumerated() {
            let c = i % cols, r = i / cols
            let rect = CGRect(x: c * (tw + gap), y: H - (r + 1) * th - r * gap, width: tw, height: th)
            if let img = tile.image { ctx.draw(img, in: rect) }
            label(ctx, time(tile.t), at: CGPoint(x: rect.minX + 4, y: rect.minY + 4))
        }
        return ctx.makeImage()
    }

    static func time(_ t: Double) -> String {
        let m = Int(t) / 60
        return String(format: "%d:%04.1f", m, t - Double(m * 60))
    }

    static func label(_ ctx: CGContext, _ s: String, at p: CGPoint) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 12, nil)
        let attr = NSAttributedString(string: s, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let b = CTLineGetBoundsWithOptions(line, [])
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.7))
        ctx.fill(CGRect(x: p.x - 3, y: p.y - 3, width: b.width + 6, height: b.height + 5))
        ctx.textPosition = CGPoint(x: p.x, y: p.y + 1)
        CTLineDraw(line, ctx)
    }

    static func crop(_ img: CGImage, _ r: [Double]) -> CGImage {
        guard r.count == 4 else { return img }
        let rect = CGRect(x: r[0] * Double(img.width), y: r[1] * Double(img.height), width: r[2] * Double(img.width), height: r[3] * Double(img.height))
            .integral.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return img.cropping(to: rect) ?? img
    }

    static func scaled(_ img: CGImage, width: Int) -> CGImage {
        guard img.width > width else { return img }
        let h = max(1, Int(Double(img.height) * Double(width) / Double(img.width)))
        guard let ctx = CGContext(data: nil, width: width, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: h))
        return ctx.makeImage() ?? img
    }

    static func jpeg(_ img: CGImage, quality: Double) -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return data as Data
    }
}
