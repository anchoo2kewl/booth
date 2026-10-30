import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

// Things drawn over the finished picture: callouts (text, arrows, boxes), highlight, blur and pixelate redaction,
// and the cursor effects (spotlight, magnifier, keystroke labels) that need to know where the cursor is.
// Each is a clip on an overlay track with an `Annotation` in `params.annotation`; its frame and opacity are
// keyframable on the clip's own clock, and it can animate in and out.

struct Annotation: Codable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case text, arrow, box, highlight, blur, pixelate, keystrokes, spotlight, magnifier
        var id: String { rawValue }
        var title: String {
            switch self {
            case .text: "Text"
            case .arrow: "Arrow"
            case .box: "Box"
            case .highlight: "Highlight"
            case .blur: "Blur"
            case .pixelate: "Pixelate"
            case .keystrokes: "Keystrokes"
            case .spotlight: "Spotlight"
            case .magnifier: "Magnifier"
            }
        }
        var systemImage: String {
            switch self {
            case .text: "textformat"
            case .arrow: "arrow.up.right"
            case .box: "rectangle"
            case .highlight: "rectangle.dashed"
            case .blur: "drop"
            case .pixelate: "squareshape.split.3x3"
            case .keystrokes: "command"
            case .spotlight: "light.max"
            case .magnifier: "plus.magnifyingglass"
            }
        }
        /// Follows the cursor instead of sitting in a fixed place.
        var followsCursor: Bool { self == .spotlight || self == .magnifier }
        var needsRecording: Bool { self == .keystrokes || followsCursor }
    }

    enum Motion: String, Codable, CaseIterable, Identifiable {
        case none, fade, scale, slide
        var id: String { rawValue }
    }

    var kind: Kind
    /// Where it sits, 0…1 of the output (top-left origin). For an arrow: from (x, y) to (x + w, y + h).
    var frame: Param<Rect>
    var opacity: Param<Double> = Param(1)
    var text: String?
    /// Text height as a fraction of the output's height.
    var fontSize = 0.045
    var bold = true
    var color = "#FFFFFF"
    /// Pill behind text (hex with alpha), nil for none.
    var background: String? = "#000000B3"
    /// Line width as a fraction of the output's shorter side.
    var stroke = 0.006
    /// Corner radius as a fraction of the box's shorter side.
    var corner = 0.15
    /// Blur strength, pixelate cell size, highlight dimming, magnifier zoom.
    var amount = 0.5
    /// Spotlight and magnifier radius, as a fraction of the output's shorter side.
    var radius = 0.12
    /// Keystrokes: only combinations with ⌘, ⌃ or ⌥ (else typing too).
    var onlyShortcuts = true
    var animateIn = Motion.fade
    var animateOut = Motion.fade
    var animationDuration = 0.3
    var easing = Easing.easeInOut

    static let key = "annotation"

    init(kind: Kind, frame: Rect, text: String? = nil) {
        self.kind = kind
        self.frame = Param(frame)
        self.text = text
        switch kind {
        case .arrow: color = "#FF4D4F"; background = nil
        case .box: color = "#FF4D4F"; background = nil
        case .highlight: amount = 0.55; background = nil
        case .blur: amount = 0.6; background = nil
        case .pixelate: amount = 0.35; background = nil
        case .keystrokes: fontSize = 0.04
        case .spotlight: amount = 0.6; animateIn = .fade
        case .magnifier: amount = 2; radius = 0.1
        case .text: break
        }
    }

    init?(clip: Clip) {
        guard let v = clip.params?[Self.key], let a = try? v.decode(Annotation.self) else { return nil }
        self = a
    }

    /// A clip for an overlay track.
    func clip(id: String = "annotation-\(UUID().uuidString.prefix(8))", start: TimelineTime, end: TimelineTime) -> Clip {
        Clip(id: id, start: start, end: end, label: text ?? kind.title, role: kind.rawValue,
             params: [Self.key: (try? JSONValue(encoding: self)) ?? .null])
    }

    static func set(_ a: Annotation, on clip: inout Clip) {
        var p = clip.params ?? [:]
        p[key] = (try? JSONValue(encoding: a)) ?? .null
        clip.params = p
        clip.label = a.text ?? a.kind.title
        clip.role = a.kind.rawValue
    }
}

/// What a cursor effect needs: where the cursor is on the output, the recording time, and what was typed lately.
struct CursorContext {
    /// Output pixels, top-left origin. nil while the cursor is hidden.
    var position: CGPoint?
    var sourceTime: Double
    /// Key presses in the last couple of seconds: (seconds ago, label, is a shortcut).
    var recentKeys: [(age: Double, label: String, shortcut: Bool)]
}

enum Overlays {
    static let trackRole = "annotations"

    /// An annotation track free over `start…end` (annotations, annotations-2, …), so overlapping callouts each get a
    /// lane of their own. Later tracks draw on top.
    static func freeTrackRole(_ tl: Timeline, start: Double, end: Double) -> String {
        for k in 1...50 {
            let role = k == 1 ? trackRole : "\(trackRole)-\(k)"
            guard let t = tl.track(role: role) else { return role }
            if !t.isLocked, !t.clips.contains(where: { $0.start < end && start < $0.end }) { return role }
        }
        return trackRole
    }

    /// Draw every enabled annotation active at `time` over `image`, bottom track first.
    static func render(over image: CIImage, project: Project, time: TimelineTime, size: CGSize, cursor: CursorContext?) -> CIImage {
        var out = image
        for track in project.timeline.tracks(.overlay) where track.hidden != true {
            for clip in track.clips where clip.enabled && clip.contains(time) {
                guard let a = Annotation(clip: clip) else { continue }
                out = draw(a, local: time - clip.start, length: clip.duration, over: out, size: size, cursor: cursor)
            }
        }
        return out.cropped(to: CGRect(origin: .zero, size: size))
    }

    /// One annotation at `local` seconds into its clip.
    static func draw(_ a: Annotation, local: Double, length: Double, over base: CIImage, size: CGSize, cursor: CursorContext?) -> CIImage {
        let canvas = CGRect(origin: .zero, size: size)
        // In/out animation: 0…1 presence, used as opacity, scale or slide.
        let d = max(0.01, min(a.animationDuration, length / 2))
        let inU = a.animateIn == .none ? 1 : a.easing.apply(local / d)
        let outU = a.animateOut == .none ? 1 : a.easing.apply((length - local) / d)
        let presence = min(inU, outU)
        let motion = local < length / 2 ? a.animateIn : a.animateOut
        var alpha = a.opacity.value(at: local)
        if motion == .fade || motion == .scale || motion == .slide { alpha *= presence }
        guard alpha > 0.003 else { return base }
        let f = a.frame.value(at: local)
        var rect = CGRect(x: f.x * size.width, y: f.y * size.height, width: f.w * size.width, height: f.h * size.height)
        if motion == .scale { rect = rect.insetBy(dx: rect.width * (1 - (0.85 + 0.15 * presence)) / 2, dy: rect.height * (1 - (0.85 + 0.15 * presence)) / 2) }
        if motion == .slide { rect = rect.offsetBy(dx: 0, dy: (1 - presence) * size.height * 0.04) }
        let unit = min(size.width, size.height)

        switch a.kind {
        case .text:
            guard let text = a.text, !text.isEmpty, let img = TextSprite.image(text, a, size: size) else { return base }
            let placed = img.transformed(by: CGAffineTransform(translationX: rect.midX - img.extent.width / 2,
                                                               y: size.height - rect.midY - img.extent.height / 2))
            return fade(placed, alpha).composited(over: base)

        case .arrow:
            let from = CGPoint(x: rect.minX, y: rect.minY), to = CGPoint(x: rect.maxX, y: rect.maxY)
            guard let img = Drawing.arrow(from: from, to: to, width: CGFloat(a.stroke) * unit, color: a.color, size: size) else { return base }
            return fade(img, alpha).composited(over: base)

        case .box:
            guard let img = Drawing.box(rect, width: CGFloat(a.stroke) * unit, corner: CGFloat(a.corner) * min(rect.width, rect.height),
                                        color: a.color, size: size) else { return base }
            return fade(img, alpha).composited(over: base)

        case .highlight:
            let hole = Shapes.roundedRect(ci(rect, size), radius: CGFloat(a.corner) * min(rect.width, rect.height))
            let dim = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(a.amount))).cropped(to: canvas)
            let masked = dim.applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: hole])
            return fade(masked, alpha).composited(over: base)

        case .blur:
            let r = ci(rect, size)
            let sigma = max(2, a.amount * Double(unit) * 0.04)
            let blurred = base.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: r)
            let mask = Shapes.roundedRect(r, radius: CGFloat(a.corner) * min(r.width, r.height))
            return fade(Shapes.masked(blurred, by: mask), alpha).composited(over: base)

        case .pixelate:
            let r = ci(rect, size)
            let cell = max(4, a.amount * Double(unit) * 0.06)
            let px = base.clampedToExtent().applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: cell,
                                                                                       kCIInputCenterKey: CIVector(x: r.minX, y: r.minY)]).cropped(to: r)
            return fade(px, alpha).composited(over: base)

        case .spotlight:
            guard let p = cursor?.position else { return base }
            let r = CGFloat(a.radius) * unit
            let c = CGPoint(x: p.x, y: size.height - p.y)
            let g = CIFilter.radialGradient()
            g.center = c
            g.radius0 = Float(r)
            g.radius1 = Float(r * 1.35)
            g.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            g.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(a.amount))
            return fade(g.outputImage!.cropped(to: canvas), alpha).composited(over: base)

        case .magnifier:
            guard let p = cursor?.position else { return base }
            let r = CGFloat(a.radius) * unit
            let c = CGPoint(x: p.x, y: size.height - p.y)
            let z = CGFloat(max(1.2, a.amount))
            let zoomed = base.transformed(by: CGAffineTransform(translationX: -c.x, y: -c.y)
                .concatenating(CGAffineTransform(scaleX: z, y: z))
                .concatenating(CGAffineTransform(translationX: c.x, y: c.y)))
            let lens = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
            var out = Shapes.shadow(of: Shapes.circle(lens), opacity: 0.35 * alpha, sigma: Double(r) * 0.12, offset: CGVector(dx: 0, dy: -r * 0.05))
                .composited(over: base)
            out = fade(Shapes.masked(zoomed.cropped(to: lens), by: Shapes.circle(lens)), alpha).composited(over: out)
            if let ring = Drawing.box(CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r), width: max(2, unit * 0.004),
                                      corner: r, color: "#FFFFFFE6", size: size) {
                out = fade(ring, alpha).composited(over: out)
            }
            return out

        case .keystrokes:
            guard let keys = cursor?.recentKeys, !keys.isEmpty else { return base }
            let shown = keys.filter { !a.onlyShortcuts || $0.shortcut }
            guard let latest = shown.last else { return base }
            // Shortcuts show one at a time; typing shows the last few characters as one pill.
            let label: String
            if latest.shortcut { label = latest.label } else {
                label = String(shown.filter { !$0.shortcut && $0.age < 1.5 }.map(\.label).joined().suffix(18))
            }
            let life = 1.4
            guard latest.age < life, !label.isEmpty else { return base }
            let fadeOut = min(1, (life - latest.age) / 0.3), pop = a.easing.apply(min(1, latest.age / 0.12))
            var style = a
            style.background = a.background ?? "#000000B3"
            guard let img = TextSprite.image(label, style, size: size) else { return base }
            let s = 0.9 + 0.1 * pop
            let cx = rect.width > 0 ? rect.midX : size.width / 2
            let cy = rect.height > 0 ? rect.midY : size.height * 0.88
            let placed = img.transformed(by: CGAffineTransform(translationX: -img.extent.width / 2, y: -img.extent.height / 2)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: cx, y: size.height - cy)))
            return fade(placed, alpha * fadeOut).composited(over: base)
        }
    }

    /// Top-left-origin rect → Core Image (bottom-left origin).
    static func ci(_ r: CGRect, _ size: CGSize) -> CGRect { CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height) }

    static func fade(_ img: CIImage, _ alpha: Double) -> CIImage { alpha >= 0.999 ? img : Shapes.faded(img, alpha) }

    // MARK: Keystroke labels

    /// Recent key presses from a recording's events, as labels: "⌘ C", "⇧ ⌘ Z", or typed characters.
    static func recentKeys(_ events: EventLog, at t: Double, window: Double = 2) -> [(age: Double, label: String, shortcut: Bool)] {
        var out: [(Double, String, Bool)] = []
        for k in events.keys where k.phase == "down" && k.t <= t && t - k.t < window {
            let mods = Set(k.modifiers)
            let shortcut = mods.contains("cmd") || mods.contains("ctrl") || mods.contains("alt")
            let key = keyName(k)
            guard !key.isEmpty else { continue }
            if shortcut || keyNames[k.keyCode] != nil {
                var parts: [String] = []
                if mods.contains("ctrl") { parts.append("⌃") }
                if mods.contains("alt") { parts.append("⌥") }
                if mods.contains("shift") { parts.append("⇧") }
                if mods.contains("cmd") { parts.append("⌘") }
                parts.append(key)
                out.append((t - k.t, parts.joined(separator: " "), true))
            } else {
                out.append((t - k.t, k.chars, false))
            }
        }
        return out
    }

    private static let keyNames: [Int: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
    ]

    private static func keyName(_ k: EventLog.Key) -> String {
        if let n = keyNames[k.keyCode] { return n }
        let c = k.chars.trimmingCharacters(in: .controlCharacters)
        return c.count == 1 ? c.uppercased() : c
    }
}

// MARK: - Drawing helpers

/// Text rendered once per (text, style, size) and reused.
enum TextSprite {
    nonisolated(unsafe) private static var cache: [String: CIImage] = [:]
    private static let lock = NSLock()

    static func image(_ text: String, _ a: Annotation, size: CGSize) -> CIImage? {
        let key = "\(text)|\(a.fontSize)|\(a.bold)|\(a.color)|\(a.background ?? "")|\(Int(size.height))"
        lock.lock()
        if let c = cache[key] { lock.unlock(); return c }
        lock.unlock()
        let pt = max(8, CGFloat(a.fontSize) * size.height)
        let font = NSFont.systemFont(ofSize: pt, weight: a.bold ? .semibold : .regular)
        let str = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(cgColor: .hex(a.color)) ?? .white])
        let bounds = str.boundingRect(with: CGSize(width: size.width * 0.9, height: size.height), options: [.usesLineFragmentOrigin])
        let padX = a.background == nil ? 2 : pt * 0.55, padY = a.background == nil ? 2 : pt * 0.3
        let w = ceil(bounds.width + 2 * padX), h = ceil(bounds.height + 2 * padY)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let bg = a.background {
            ctx.setFillColor(.hex(bg))
            let r = min(h / 2, pt * 0.5)
            ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.fillPath()
        } else {
            // A soft shadow keeps bare text legible on any picture.
            ctx.setShadow(offset: CGSize(width: 0, height: -pt * 0.04), blur: pt * 0.18, color: CGColor(gray: 0, alpha: 0.6))
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        str.draw(with: CGRect(x: padX, y: padY, width: bounds.width + 1, height: bounds.height), options: [.usesLineFragmentOrigin])
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        let img = CIImage(cgImage: cg)
        lock.lock(); cache[key] = img; if cache.count > 400 { cache.removeAll() }; lock.unlock()
        return img
    }
}

enum Drawing {
    /// Draw into a canvas-sized bitmap with top-left coordinates.
    static func canvas(_ size: CGSize, _ draw: (CGContext) -> Void) -> CIImage? {
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        return ctx.makeImage().map { CIImage(cgImage: $0) }
    }

    static func arrow(from a: CGPoint, to b: CGPoint, width: CGFloat, color: String, size: CGSize) -> CIImage? {
        let len = hypot(b.x - a.x, b.y - a.y)
        guard len > 2 else { return nil }
        let head = max(width * 4, min(len * 0.35, width * 6))
        let ang = atan2(b.y - a.y, b.x - a.x)
        let base = CGPoint(x: b.x - cos(ang) * head * 0.8, y: b.y - sin(ang) * head * 0.8)
        let left = CGPoint(x: b.x - cos(ang - 0.45) * head, y: b.y - sin(ang - 0.45) * head)
        let right = CGPoint(x: b.x - cos(ang + 0.45) * head, y: b.y - sin(ang + 0.45) * head)
        return canvas(size) { ctx in
            ctx.setShadow(offset: CGSize(width: 0, height: width * 0.5), blur: width * 1.5, color: CGColor(gray: 0, alpha: 0.35))
            ctx.setStrokeColor(.hex(color))
            ctx.setFillColor(.hex(color))
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.move(to: a); ctx.addLine(to: base); ctx.strokePath()
            ctx.move(to: b); ctx.addLine(to: left); ctx.addLine(to: right); ctx.closePath(); ctx.fillPath()
        }
    }

    static func box(_ r: CGRect, width: CGFloat, corner: CGFloat, color: String, size: CGSize) -> CIImage? {
        guard r.width > 1, r.height > 1 else { return nil }
        return canvas(size) { ctx in
            ctx.setShadow(offset: CGSize(width: 0, height: width * 0.5), blur: width * 1.5, color: CGColor(gray: 0, alpha: 0.3))
            ctx.setStrokeColor(.hex(color))
            ctx.setLineWidth(width)
            let c = min(corner, min(r.width, r.height) / 2)
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: c, cornerHeight: c, transform: nil))
            ctx.strokePath()
        }
    }
}
