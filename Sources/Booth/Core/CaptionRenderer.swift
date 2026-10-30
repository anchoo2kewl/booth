import AppKit
import CoreImage
import CoreText
import Foundation

// Burned-in captions: a caption style, a renderer that draws the caption showing at time t (with the current word
// highlighted and a fade at each end), and CaptionedCompositor, which puts captions over any other compositor's
// picture. Modes burn captions in by wrapping their compositor; nothing else needs to know about captions.

struct CaptionStyle: Codable, Hashable {
    var name = "Classic"
    /// A font name, or "System" for the system font at `weight`.
    var font = "System"
    var weight = 0.4
    /// Text size in pixels at 1080 (scaled with the output's short side).
    var size = 46.0
    var color = "#FFFFFF"
    var wordHighlight = true
    var highlightColor = "#FFD54A"
    enum Position: String, Codable, CaseIterable { case bottom, middle, top }
    var position = Position.bottom
    /// Distance from the edge, as a fraction of the output height.
    var margin = 0.07
    var box = true
    var boxColor = "#000000"
    var boxOpacity = 0.6
    var boxRadius = 14.0
    /// Outline width in pixels at 1080 (0 = none). Useful without a box.
    var outline = 0.0
    var shadow = false
    /// Fade in and out, seconds.
    var fade = 0.12
    var rules = CaptionRules()

    static let presets: [CaptionStyle] = [
        CaptionStyle(),
        CaptionStyle(name: "Bold", weight: 0.62, size: 64, wordHighlight: true, highlightColor: "#FFD54A", margin: 0.12,
                     box: false, outline: 5, shadow: true, fade: 0.08, rules: CaptionRules(maxCharsPerLine: 24, maxLines: 2, maxDuration: 3.5)),
        CaptionStyle(name: "Minimal", weight: 0.23, size: 40, wordHighlight: false, margin: 0.06, box: false, shadow: true),
        CaptionStyle(name: "Subtitle", weight: 0.3, size: 42, wordHighlight: false, margin: 0.05, boxOpacity: 0.75, boxRadius: 6),
    ]

    static func preset(_ name: String) -> CaptionStyle? { presets.first { $0.name == name } }
}

enum CaptionRenderer {
    /// The caption overlay for time `t` on a frame of `size`, or nil when no caption is showing.
    static func overlay(_ caps: [Caption], style: CaptionStyle, at t: Double, size: CGSize) -> CIImage? {
        guard let c = caps.first(where: { $0.start <= t && t < $0.end }), !c.words.isEmpty else { return nil }
        let hi = style.wordHighlight ? c.wordIndex(at: t) : nil
        guard let block = cache.image(caption: c, highlight: hi, style: style, size: size) else { return nil }
        var alpha = 1.0
        if style.fade > 0 { alpha = min(1, (t - c.start) / style.fade, (c.end - t) / style.fade) }
        let margin = style.margin * size.height
        let x = ((size.width - block.extent.width) / 2).rounded()
        let y: CGFloat = switch style.position {
        case .bottom: margin
        case .top: size.height - margin - block.extent.height
        case .middle: (size.height - block.extent.height) / 2
        }
        var img = block.transformed(by: CGAffineTransform(translationX: x, y: y.rounded()))
        if alpha < 1 {
            img = img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(0, alpha))])
        }
        return img
    }

    /// Draw one caption (all its lines, with the box) into an image whose origin is the block's bottom-left.
    static func draw(_ c: Caption, highlight: Int?, style s: CaptionStyle, size: CGSize) -> CGImage? {
        let k = min(size.width, size.height) / 1080
        // Lines as wrapped for the style. A caption cut for longer lines than this style allows (made under other
        // rules) gets wider lines at a smaller size rather than an extra line.
        var maxChars = s.rules.maxCharsPerLine
        var lines = Captions.wrap(c.text, maxChars: maxChars)
        var shrink = 1.0
        if lines.count > s.rules.maxLines {
            maxChars = Int((Double(c.text.count) / Double(s.rules.maxLines)).rounded(.up)) + 6
            lines = Captions.wrap(c.text, maxChars: maxChars)
            shrink = max(0.55, Double(s.rules.maxCharsPerLine) / Double(maxChars))
        }
        let fontSize = s.size * k * shrink
        let font: NSFont = s.font == "System"
            ? NSFont.systemFont(ofSize: fontSize, weight: NSFont.Weight(rawValue: s.weight))
            : (NSFont(name: s.font, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize, weight: .semibold))
        let base = NSColor(cgColor: .hex(s.color)) ?? .white
        let hiColor = NSColor(cgColor: .hex(s.highlightColor)) ?? .yellow
        // Each line twice when outlined: a stroke-only pass underneath, then the fill (CoreText strokes on the glyph
        // edge, so stroking the fill itself would eat into the letters).
        var fills: [CTLine] = [], strokes: [CTLine] = []
        var wordIdx = 0
        let strokeW = s.outline * k * shrink
        for line in lines {
            let fill = NSMutableAttributedString(), stroke = NSMutableAttributedString()
            for (j, w) in line.split(separator: " ").enumerated() {
                let piece = (j > 0 ? " " : "") + w
                // The outline grows each glyph by its width, so letters and spaces get that much more room.
                let kern = strokeW * 0.9
                fill.append(NSAttributedString(string: piece, attributes: [.font: font, .kern: kern,
                                                                           .foregroundColor: wordIdx == highlight ? hiColor : base]))
                stroke.append(NSAttributedString(string: piece, attributes: [.font: font, .kern: kern, .foregroundColor: NSColor.clear,
                                                                             .strokeColor: NSColor.black,
                                                                             .strokeWidth: strokeW * 2 / fontSize * 100]))
                wordIdx += 1
            }
            fills.append(CTLineCreateWithAttributedString(fill))
            strokes.append(CTLineCreateWithAttributedString(stroke))
        }
        let ascent = font.ascender, descent = -font.descender, leading = fontSize * 0.18
        let lineH = ascent + descent + leading
        let widths = fills.map { CTLineGetTypographicBounds($0, nil, nil, nil) }
        let padX = s.box ? fontSize * 0.55 : fontSize * 0.2 + strokeW, padY = s.box ? fontSize * 0.3 : fontSize * 0.2 + strokeW
        let w = (widths.max() ?? 0) + 2 * padX
        let h = lineH * CGFloat(fills.count) - leading + 2 * padY
        let W = Int(w.rounded(.up)) + 4, H = Int(h.rounded(.up)) + 4
        guard W > 4, H > 4, let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 2, y: 2)
        if s.box {
            let r = s.boxRadius * k
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            ctx.setFillColor(CGColor.hex(s.boxColor).copy(alpha: s.boxOpacity) ?? .black)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: min(r, h / 2), cornerHeight: min(r, h / 2), transform: nil))
            ctx.fillPath()
        }
        ctx.setLineJoin(.round)
        func baseline(_ i: Int) -> CGPoint {
            CGPoint(x: (w - widths[i]) / 2, y: h - padY - ascent - CGFloat(i) * lineH)
        }
        if s.shadow {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -3 * k), blur: 10 * k, color: CGColor(gray: 0, alpha: 0.8))
            for i in fills.indices { ctx.textPosition = baseline(i); CTLineDraw(strokeW > 0 ? strokes[i] : fills[i], ctx) }
            ctx.restoreGState()
        }
        if strokeW > 0 { for i in strokes.indices { ctx.textPosition = baseline(i); CTLineDraw(strokes[i], ctx) } }
        for i in fills.indices { ctx.textPosition = baseline(i); CTLineDraw(fills[i], ctx) }
        return ctx.makeImage()
    }

    /// Rendered caption blocks, by caption, highlighted word, style and size; small and bounded.
    final class Cache: @unchecked Sendable {
        private var images: [String: CIImage] = [:]
        private var order: [String] = []
        private let lock = NSLock()

        func image(caption c: Caption, highlight: Int?, style: CaptionStyle, size: CGSize) -> CIImage? {
            let key = "\(c.id)|\(c.text.hashValue)|\(highlight ?? -1)|\(style.hashValue)|\(Int(size.width))x\(Int(size.height))"
            lock.lock()
            if let img = images[key] { lock.unlock(); return img }
            lock.unlock()
            guard let cg = CaptionRenderer.draw(c, highlight: highlight, style: style, size: size) else { return nil }
            let img = CIImage(cgImage: cg)
            lock.lock()
            images[key] = img
            order.append(key)
            if order.count > 400 { images[order.removeFirst()] = nil }
            lock.unlock()
            return img
        }
    }

    static let cache = Cache()
}

/// Any compositor's picture with captions burned in. The picture is rendered (never passed through), so a
/// Booth project with burned captions exports through the encoder.
struct CaptionedCompositor: Compositor {
    let base: any Compositor
    let captions: [Caption]
    let style: CaptionStyle

    var passthroughVideo: Bool { false }
    func renderAudio(_ project: Project, rate: Double) throws -> AudioBuffer { try base.renderAudio(project, rate: rate) }

    func renderFrame(_ r: FrameRequest) -> CIImage {
        let canvas = CGRect(origin: .zero, size: r.renderSize)
        var img = base.renderFrame(r)
        // A passthrough base hands back the source frame as-is; fit it to the render size first.
        if base.passthroughVideo { img = StandardCompositor.fit(img, in: canvas).composited(over: CIImage.black.cropped(to: canvas)) }
        guard let o = CaptionRenderer.overlay(captions, style: style, at: r.time, size: r.renderSize) else { return img.cropped(to: canvas) }
        return o.composited(over: img).cropped(to: canvas)
    }
}
