import CoreGraphics
import CoreImage
import Foundation

// Booth's own cursor set, drawn as vectors so a redrawn cursor stays sharp at any zoom. Shapes are laid out on a
// 32-unit grid (y down); each has a hotspot in the same units.

enum CursorShape: String, CaseIterable, Codable {
    case arrow, iBeam, pointingHand, openHand, closedHand, resizeLeftRight, resizeUpDown, crosshair

    /// The shape for a recorded system cursor name (see docs/RECORDING_FORMAT.md), if we draw one.
    init?(system: String?) {
        switch system ?? "" {
        case "arrow", "contextualMenu", "dragCopy", "dragLink", "operationNotAllowed", "disappearingItem": self = .arrow
        case "iBeam", "iBeamVertical", "IBeam", "iBeamCursorForVerticalLayout": self = .iBeam
        case "pointingHand": self = .pointingHand
        case "openHand": self = .openHand
        case "closedHand": self = .closedHand
        case "resizeLeftRight", "resizeLeft", "resizeRight", "columnResize": self = .resizeLeftRight
        case "resizeUpDown", "resizeUp", "resizeDown", "rowResize": self = .resizeUpDown
        case "crosshair": self = .crosshair
        default: return nil
        }
    }

    /// Hotspot on the 32-unit grid.
    var hotspot: CGPoint {
        switch self {
        case .arrow: CGPoint(x: 2, y: 2)
        case .iBeam: CGPoint(x: 8, y: 16)
        case .pointingHand: CGPoint(x: 11.6, y: 2.2)
        case .openHand, .closedHand: CGPoint(x: 14, y: 16)
        case .resizeLeftRight, .resizeUpDown, .crosshair: CGPoint(x: 16, y: 16)
        }
    }

    /// Width of the drawing on the grid (height is always 32).
    var width: CGFloat {
        switch self {
        case .arrow: 22
        case .iBeam: 16
        case .pointingHand, .openHand, .closedHand: 28
        case .resizeLeftRight, .resizeUpDown, .crosshair: 32
        }
    }
}

/// A cursor image ready to composite: the picture and where its hotspot is (pixels from the top-left).
struct CursorSprite {
    var image: CIImage
    var size: CGSize
    var hotspot: CGPoint
}

enum CursorArt {
    private static let cache = NSCache<NSString, Box>()
    private final class Box { let sprite: CursorSprite; init(_ s: CursorSprite) { sprite = s } }

    /// `shape` drawn so the 32-unit grid is `height` pixels tall.
    static func sprite(_ shape: CursorShape, height: CGFloat) -> CursorSprite {
        let h = max(8, (height * 2).rounded() / 2)
        let key = "\(shape.rawValue)@\(h)" as NSString
        if let b = cache.object(forKey: key) { return b.sprite }
        let s = h / 32
        let pad: CGFloat = 4                                   // grid units of room for the outline and shadow
        let w = Int(((shape.width + 2 * pad) * s).rounded(.up)), hh = Int(((32 + 2 * pad) * s).rounded(.up))
        let ctx = CGContext(data: nil, width: w, height: hh, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Grid space: y down, origin at the pad.
        ctx.translateBy(x: 0, y: CGFloat(hh))
        ctx.scaleBy(x: s, y: -s)
        ctx.translateBy(x: pad, y: pad)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        draw(shape, in: ctx, scale: s)
        let img = CIImage(cgImage: ctx.makeImage()!)
        let sprite = CursorSprite(image: img, size: CGSize(width: w, height: hh),
                                  hotspot: CGPoint(x: (shape.hotspot.x + pad) * s, y: (shape.hotspot.y + pad) * s))
        cache.setObject(Box(sprite), forKey: key)
        return sprite
    }

    /// A recorded cursor picture used as-is (for app-specific cursors we don't draw), scaled to `height` pixels.
    static func sprite(recorded image: CGImage, hotspot: CGPoint, recordedSize: CGSize, height: CGFloat) -> CursorSprite {
        let scale = height / max(recordedSize.height, 1)
        let px = CGFloat(image.height) / max(recordedSize.height, 1)    // pixels per recorded unit
        let ci = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: scale / px, y: scale / px))
        return CursorSprite(image: ci, size: CGSize(width: recordedSize.width * scale, height: height),
                            hotspot: CGPoint(x: hotspot.x * scale, y: hotspot.y * scale))
    }

    // MARK: Drawing

    private static let ink = CGColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1)
    private static let paper = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

    private static func draw(_ shape: CursorShape, in c: CGContext, scale: CGFloat) {
        // A soft drop shadow under every shape (in device pixels, so it scales with the cursor).
        c.setShadow(offset: CGSize(width: 0, height: -1.2 * scale), blur: 3 * scale,
                    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
        switch shape {
        case .arrow:
            let p = poly([(2, 2), (2, 25), (7.6, 19.6), (11.4, 28.2), (15.2, 26.6), (11.5, 18.2), (19, 18.2)])
            outlined(p, in: c, fill: ink, stroke: paper, width: 2.6)

        case .iBeam:
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 4, y: 4)); p.addQuadCurve(to: CGPoint(x: 8, y: 6), control: CGPoint(x: 7, y: 4))
            p.addQuadCurve(to: CGPoint(x: 12, y: 4), control: CGPoint(x: 9, y: 4))
            p.move(to: CGPoint(x: 8, y: 6)); p.addLine(to: CGPoint(x: 8, y: 26))
            p.move(to: CGPoint(x: 4, y: 28)); p.addQuadCurve(to: CGPoint(x: 8, y: 26), control: CGPoint(x: 7, y: 28))
            p.addQuadCurve(to: CGPoint(x: 12, y: 28), control: CGPoint(x: 9, y: 28))
            stroked(p, in: c, inner: ink, outer: paper, width: 1.8)

        case .pointingHand:
            outlined(hand(fingers: [(10, 1.2, 15)], thumb: true, fist: false), in: c, fill: paper, stroke: ink, width: 1.4, strokeOutside: false)
            knuckles(in: c, xs: [15.5, 19.5], y: 15.5)

        case .openHand:
            outlined(hand(fingers: [(6.2, 6, 7.5), (10.2, 3, 11), (14.4, 3.5, 11), (18.4, 6.5, 8.5)], thumb: true, fist: false),
                     in: c, fill: paper, stroke: ink, width: 1.4, strokeOutside: false)

        case .closedHand:
            outlined(hand(fingers: [], thumb: false, fist: true), in: c, fill: paper, stroke: ink, width: 1.4, strokeOutside: false)
            knuckles(in: c, xs: [11, 15, 19], y: 13.5)

        case .resizeLeftRight:
            outlined(doubleArrow(vertical: false), in: c, fill: ink, stroke: paper, width: 2.4)

        case .resizeUpDown:
            outlined(doubleArrow(vertical: true), in: c, fill: ink, stroke: paper, width: 2.4)

        case .crosshair:
            let p = CGMutablePath()
            for (a, b) in [((16.0, 3.0), (16.0, 12.5)), ((16.0, 19.5), (16.0, 29.0)), ((3.0, 16.0), (12.5, 16.0)), ((19.5, 16.0), (29.0, 16.0))] {
                p.move(to: CGPoint(x: a.0, y: a.1)); p.addLine(to: CGPoint(x: b.0, y: b.1))
            }
            stroked(p, in: c, inner: ink, outer: paper, width: 1.6)
        }
    }

    private static func poly(_ pts: [(CGFloat, CGFloat)]) -> CGPath {
        let p = CGMutablePath()
        p.addLines(between: pts.map { CGPoint(x: $0.0, y: $0.1) })
        p.closeSubpath()
        return p
    }

    /// Fill with an outline. With `strokeOutside` the outline is drawn first and twice as wide, so only its outer
    /// half shows (a white rim around a black shape, like a system pointer).
    private static func outlined(_ path: CGPath, in c: CGContext, fill: CGColor, stroke: CGColor, width: CGFloat,
                                 strokeOutside: Bool = true) {
        if strokeOutside {
            c.addPath(path); c.setLineWidth(width * 2); c.setStrokeColor(stroke); c.strokePath()
            c.setShadow(offset: .zero, blur: 0, color: nil)
            c.addPath(path); c.setFillColor(fill); c.fillPath()
        } else {
            c.addPath(path); c.setFillColor(fill); c.fillPath()
            c.setShadow(offset: .zero, blur: 0, color: nil)
            c.addPath(path); c.setLineWidth(width); c.setStrokeColor(stroke); c.strokePath()
        }
    }

    private static func stroked(_ path: CGPath, in c: CGContext, inner: CGColor, outer: CGColor, width: CGFloat) {
        c.addPath(path); c.setLineWidth(width + 2.4); c.setStrokeColor(outer); c.strokePath()
        c.setShadow(offset: .zero, blur: 0, color: nil)
        c.addPath(path); c.setLineWidth(width); c.setStrokeColor(inner); c.strokePath()
    }

    /// A cartoon hand: a rounded palm with optional raised fingers (x, top, width-ish height) and a thumb.
    private static func hand(fingers: [(CGFloat, CGFloat, CGFloat)], thumb: Bool, fist: Bool) -> CGPath {
        let p = CGMutablePath()
        let palm = fist ? CGRect(x: 7, y: 10, width: 17, height: 17) : CGRect(x: 6.5, y: 13, width: 18, height: 16)
        p.addRoundedRect(in: palm, cornerWidth: 6, cornerHeight: 6)
        for (x, top, len) in fingers {
            let w: CGFloat = fingers.count == 1 ? 4.6 : 3.8
            p.addRoundedRect(in: CGRect(x: x, y: top, width: w, height: len + (palm.minY - top - len) + 4),
                             cornerWidth: w / 2, cornerHeight: w / 2)
        }
        if fingers.count == 1 {
            // The curled fingers behind the pointing one.
            for (i, x) in [14.6, 18.6].enumerated() {
                p.addRoundedRect(in: CGRect(x: x, y: 11 + CGFloat(i), width: 4.2, height: 7), cornerWidth: 2.1, cornerHeight: 2.1)
            }
            p.addRoundedRect(in: CGRect(x: 22.6, y: 13, width: 3.6, height: 6), cornerWidth: 1.8, cornerHeight: 1.8)
        }
        if fist {
            for (i, x) in [9.0, 13.0, 17.0, 21.0].enumerated() {
                p.addRoundedRect(in: CGRect(x: x - 1.5, y: 8 + (i == 0 || i == 3 ? 1.5 : 0), width: 4.2, height: 6),
                                 cornerWidth: 2.1, cornerHeight: 2.1)
            }
        }
        if thumb {
            let t = CGMutablePath()
            t.addRoundedRect(in: CGRect(x: 0, y: 0, width: 4.2, height: 10), cornerWidth: 2.1, cornerHeight: 2.1)
            p.addPath(t, transform: CGAffineTransform(translationX: 2.5, y: 15.5).rotated(by: -0.65))
        }
        // Union the pieces into one outline.
        return p.union(CGPath(rect: .zero, transform: nil))
    }

    private static func knuckles(in c: CGContext, xs: [CGFloat], y: CGFloat) {
        c.setStrokeColor(ink); c.setLineWidth(1.1)
        for x in xs { c.move(to: CGPoint(x: x, y: y)); c.addLine(to: CGPoint(x: x, y: y + 3.2)) }
        c.strokePath()
    }

    private static func doubleArrow(vertical: Bool) -> CGPath {
        // Drawn horizontally, then rotated for the vertical one.
        let pts: [(CGFloat, CGFloat)] = [(3, 16), (10, 9.5), (10, 13.6), (22, 13.6), (22, 9.5), (29, 16),
                                         (22, 22.5), (22, 18.4), (10, 18.4), (10, 22.5)]
        let p = poly(pts)
        guard vertical else { return p }
        let m = CGMutablePath()
        m.addPath(p, transform: CGAffineTransform(translationX: 16, y: 16).rotated(by: .pi / 2).translatedBy(x: -16, y: -16))
        return m
    }
}
