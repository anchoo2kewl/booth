import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

// Draws one polished frame of a Stage recording: background, shadow, the framed (and zoomed) screen, click rings,
// the redrawn cursor, and the camera. Core Image on the GPU; every input is a function of time, so frames can be
// rendered in any order and always come out the same.

final class StageRenderer: @unchecked Sendable {
    let scene: StageScene
    /// Motion-blur taps: more for export, fewer for interactive preview.
    var blurTaps: Int
    private var backgroundCache: CIImage?
    private let lock = NSLock()
    private var recordedCursors: [String: CursorSprite] = [:]

    init(scene: StageScene, blurTaps: Int = 10) {
        self.scene = scene
        self.blurTaps = blurTaps
    }

    var look: StageLook { scene.look }
    var size: CGSize { scene.output }
    /// Pixels at the output size per pixel at 1080p (corner radii, shadow and blur are specified at 1080p).
    private var k: CGFloat { min(size.width, size.height) / 1080 }

    /// The frame at recording time `t`. `screen` and `camera` are the source frames for that time (y up, origin 0).
    func render(t: Double, screen: CIImage?, camera: CIImage?) -> CIImage {
        let canvas = CGRect(origin: .zero, size: size)
        let g = scene.geometry(at: t)
        let fps = look.fps
        let prev = scene.geometry(at: max(0, t - 1 / fps))

        var out = background(screen: screen, zoom: g.zoom)
        if g.cameraOpacity < 0.999 || scene.layout(at: t) != .cameraOnly {
            if let screen {
                out = drawScreen(screen, rect: g.screen, previous: prev.screen, clip: g.clip, over: out)
            }
            out = drawClicks(t: t, g: g, over: out)
            out = drawCursor(t: t, g: g, previous: prev, over: out)
        }
        if let camera, g.cameraOpacity > 0.01 {
            out = drawCamera(camera, rect: g.camera, round: g.cameraRound, opacity: g.cameraOpacity, over: out)
        }
        return out.cropped(to: canvas)
    }

    // MARK: Coordinates

    /// A top-left-origin rect in output pixels → Core Image (bottom-left origin).
    private func ci(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height) }

    /// A point in recording pixels → output pixels (top-left origin), through the screen rect.
    private func map(_ p: CGPoint, _ screenRect: CGRect) -> CGPoint {
        CGPoint(x: screenRect.minX + p.x / scene.screenSize.width * screenRect.width,
                y: screenRect.minY + p.y / scene.screenSize.height * screenRect.height)
    }

    /// `image` scaled to fill `rect` (Core Image coordinates), cropped to it.
    private func cover(_ image: CIImage, _ rect: CGRect) -> CIImage {
        let e = image.extent
        let s = max(rect.width / e.width, rect.height / e.height)
        let w = e.width * s, h = e.height * s
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: rect.midX - w / 2, y: rect.midY - h / 2)))
            .cropped(to: rect)
    }

    // MARK: Background

    private func background(screen: CIImage?, zoom: Double) -> CIImage {
        let canvas = CGRect(origin: .zero, size: size)
        let bg = look.background
        var img: CIImage
        if bg.kind == .blurredScreen, let screen {
            img = cover(screen, canvas)
            img = Shapes.blurred(img, sigma: max(20, Double(size.width) * 0.05 * max(bg.blur, 40) / 100 * 0.5), crop: canvas)
            img = img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.15, kCIInputBrightnessKey: -0.12])
        } else {
            img = staticBackground()
        }
        // Depth: the background moves with the zoom at an eighth of the scale.
        if bg.parallax, zoom > 1.001 {
            let s = 1 + (zoom - 1) * 0.125
            img = img.transformed(by: CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: size.width / 2, y: size.height / 2)))
        }
        if bg.blur == 0, bg.blurWhileZoomed, zoom > 1.01 {
            img = Shapes.blurred(img, sigma: Double(8 * k) * min(zoom - 1, 1.5), crop: canvas)
        }
        return img.cropped(to: canvas)
    }

    private func staticBackground() -> CIImage {
        lock.lock(); defer { lock.unlock() }
        if let b = backgroundCache { return b }
        let canvas = CGRect(origin: .zero, size: size)
        let bg = look.background
        var img: CIImage
        switch bg.kind {
        case .solid, .blurredScreen:
            img = CIImage(color: CIColor(cgColor: .hex(bg.color))).cropped(to: canvas)
        case .image:
            if let p = bg.imagePath, let i = CIImage(contentsOf: URL(fileURLWithPath: p)) {
                img = cover(i, canvas)
            } else {
                img = Self.gradient(Backdrops.gradient(bg.gradient), canvas)
            }
        case .gradient:
            img = Self.gradient(Backdrops.gradient(bg.gradient), canvas)
        }
        if bg.blur > 0 { img = Shapes.blurred(img, sigma: Double(size.width) * 0.05 * bg.blur / 100 * 0.5, crop: canvas) }
        // Render once into a bitmap-backed image so later frames don't recompute the gradient graph.
        let ctx = CIContext(options: [.cacheIntermediates: false])
        if let cg = ctx.createCGImage(img, from: canvas) { img = CIImage(cgImage: cg) }
        backgroundCache = img
        return img
    }

    /// A gradient backdrop: a diagonal base with soft colour glows.
    static func gradient(_ g: Backdrops.Gradient, _ canvas: CGRect) -> CIImage {
        let lin = CIFilter.linearGradient()
        lin.point0 = CGPoint(x: canvas.minX, y: canvas.maxY)
        lin.point1 = CGPoint(x: canvas.maxX, y: canvas.minY)
        lin.color0 = CIColor(cgColor: .hex(g.from))
        lin.color1 = CIColor(cgColor: .hex(g.to))
        var img = lin.outputImage!.cropped(to: canvas)
        let diag = hypot(canvas.width, canvas.height)
        for glow in g.glows {
            let c = CIColor(cgColor: .hex(glow.color))
            let r = CIFilter.radialGradient()
            r.center = CGPoint(x: canvas.minX + glow.x * canvas.width, y: canvas.maxY - glow.y * canvas.height)
            r.radius0 = 0
            r.radius1 = Float(glow.r * diag)
            // Premultiplied colours (see drawClicks): fade to (0, 0, 0, 0), not to transparent colour.
            r.color0 = CIColor(red: c.red * 0.6, green: c.green * 0.6, blue: c.blue * 0.6, alpha: 0.6)
            r.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            img = r.outputImage!.cropped(to: canvas).composited(over: img)
        }
        return img
    }

    // MARK: Screen

    private var cornerRadius: CGFloat { look.padding <= 0.0001 ? 0 : CGFloat(look.cornerRadius) * k }

    /// The screen placed in `rect` (top-left origin), masked to its rounded shape.
    private func screenLayer(_ screen: CIImage, _ rect: CGRect, clip: CGRect? = nil) -> (image: CIImage, mask: CIImage) {
        let r = ci(rect)
        let visible = clip.map { ci(rect.intersection($0)) } ?? r
        let e = screen.extent
        let placed = screen.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: r.width / e.width, y: r.height / e.height))
            .concatenating(CGAffineTransform(translationX: r.minX, y: r.minY)))
        let mask = Shapes.roundedRect(visible, radius: cornerRadius)
        return (Shapes.masked(placed, by: mask), mask)
    }

    private func drawScreen(_ screen: CIImage, rect: CGRect, previous: CGRect, clip: CGRect?, over base: CIImage) -> CIImage {
        var out = base
        let (layer, mask) = screenLayer(screen, rect, clip: clip)
        if look.shadow.intensity > 0, look.padding > 0 {
            let a = look.shadow.angle * .pi / 180
            let d = CGFloat(look.shadow.distance) * k
            let sh = Shapes.shadow(of: mask, opacity: look.shadow.intensity * 1.6,
                                   sigma: Double(look.shadow.blur * 1.6 * k),
                                   offset: CGVector(dx: cos(a) * d, dy: -sin(a) * d))
            out = sh.composited(over: out)
            // A tight contact shadow keeps the edge crisp against light backgrounds.
            let contact = Shapes.shadow(of: mask, opacity: look.shadow.intensity * 0.5, sigma: Double(2 * k),
                                        offset: CGVector(dx: 0, dy: -1 * k))
            out = contact.composited(over: out)
        }
        // Motion blur while the camera moves: average the screen along its path since the last frame.
        let dx = rect.midX - previous.midX, dy = rect.midY - previous.midY, dw = rect.width - previous.width
        let moved = max(abs(dx), abs(dy), abs(dw))
        if look.motionBlur > 0, moved * CGFloat(look.motionBlur) > 1.5 {
            let n = max(3, min(blurTaps, Int(min(CGFloat(blurTaps), moved * CGFloat(look.motionBlur) / 2)) + 2))
            var acc: CIImage?
            for i in 0..<n {
                let u = CGFloat(i) / CGFloat(n - 1) * CGFloat(look.motionBlur)
                let r = CGRect(x: rect.minX - (rect.minX - previous.minX) * u, y: rect.minY - (rect.minY - previous.minY) * u,
                               width: rect.width - (rect.width - previous.width) * u,
                               height: rect.height - (rect.height - previous.height) * u)
                let tap = Shapes.faded(screenLayer(screen, r, clip: clip).image, 1 / Double(n))
                acc = acc.map { tap.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? tap
            }
            out = acc!.composited(over: out)
        } else {
            out = layer.composited(over: out)
        }
        if look.inset > 0 {
            let r = ci(clip.map { rect.intersection($0) } ?? rect), w = CGFloat(look.inset) * k
            let outer = Shapes.roundedRect(r, radius: cornerRadius)
            let inner = Shapes.roundedRect(r.insetBy(dx: w, dy: w), radius: max(0, cornerRadius - w))
            let rim = outer.applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: inner])
            let grey = CIImage(color: CIColor(red: 0.55, green: 0.55, blue: 0.55, alpha: 1)).cropped(to: r)
            out = Shapes.faded(Shapes.masked(grey, by: rim), 0.3).composited(over: out)
        }
        return out
    }

    // MARK: Cursor

    private func sprite(for id: String, height: CGFloat) -> CursorSprite {
        let info = scene.doc.events.cursors[id]
        // Our own drawing for standard cursors (ids are system names when recognised).
        if look.cursor.redrawSystemCursors, let shape = CursorShape(system: info?.system ?? id) {
            return scaled(CursorArt.sprite(shape, height: bucket(height)), to: height)
        }
        lock.lock()
        let cached = recordedCursors[id]
        lock.unlock()
        if let c = cached { return scaled(c, to: height, from: 256) }
        if let info, let img = scene.doc.cursorImage(id) {
            // Size and hotspot are in pixels of the PNG, which is drawn at 2× the cursor's point size.
            let sz = info.size.width > 0 ? info.size : CGSize(width: img.width, height: img.height)
            // On our grid 32 units are 24 points; this cursor is sz.height / 2 points tall.
            let s = CursorArt.sprite(recorded: img, hotspot: info.hotspot, recordedSize: sz, height: 256 * (sz.height / 2) / 24)
            lock.lock(); recordedCursors[id] = s; lock.unlock()
            return scaled(s, to: height, from: 256)
        }
        return scaled(CursorArt.sprite(.arrow, height: bucket(height)), to: height)
    }

    /// Cursor art is drawn at a few sizes and scaled down, so a zooming cursor doesn't redraw every frame.
    private func bucket(_ h: CGFloat) -> CGFloat { max(16, (h / 16).rounded(.up) * 16) }

    private func scaled(_ s: CursorSprite, to height: CGFloat, from base: CGFloat? = nil) -> CursorSprite {
        let drawn = base ?? bucket(height)
        let f = height / drawn
        guard abs(f - 1) > 0.001 else { return s }
        return CursorSprite(image: s.image.transformed(by: CGAffineTransform(scaleX: f, y: f)),
                            size: CGSize(width: s.size.width * f, height: s.size.height * f),
                            hotspot: CGPoint(x: s.hotspot.x * f, y: s.hotspot.y * f))
    }

    /// The cursor's height on the 32-unit grid, in output pixels: a 24-point pointer at the recording's scale,
    /// times the look's cursor scale, scaled with the screen.
    private func cursorHeight(_ screenRect: CGRect) -> CGFloat {
        let displayScale = CGFloat(scene.doc.manifest.source.scale)
        let source = 32 * 0.75 * displayScale * CGFloat(look.cursor.scale)
        return source * screenRect.height / scene.screenSize.height
    }

    private func placed(_ s: CursorSprite, at p: CGPoint, scale: Double) -> CIImage {
        // Scale about the hotspot (the press shrinks the cursor toward its tip).
        let f = CGFloat(scale)
        let img = s.image.transformed(by: CGAffineTransform(translationX: -s.hotspot.x, y: -(s.size.height - s.hotspot.y))
            .concatenating(CGAffineTransform(scaleX: f, y: f))
            .concatenating(CGAffineTransform(translationX: p.x, y: size.height - p.y)))
        return img
    }

    private func drawCursor(t: Double, g: StageGeometry, previous: StageGeometry, over base: CIImage) -> CIImage {
        guard let st = scene.cursor.state(at: t), st.opacity > 0.01 else { return base }
        let p = map(st.position, g.screen)
        let s = sprite(for: st.cursorID, height: cursorHeight(g.screen))
        var img = placed(s, at: p, scale: st.scale)
        // Trail on fast moves: average a few copies back along the motion since the last frame.
        if look.cursor.motionBlur > 0, let prevState = scene.cursor.state(at: max(0, t - 1 / look.fps)) {
            let q = map(prevState.position, previous.screen)
            let dist = hypot(p.x - q.x, p.y - q.y) * CGFloat(look.cursor.motionBlur)
            if dist > 3 {
                let n = max(3, min(blurTaps + 2, Int(min(CGFloat(blurTaps + 2), dist / 3)) + 2))
                var acc: CIImage?
                for i in 0..<n {
                    let u = CGFloat(i) / CGFloat(n - 1) * CGFloat(look.cursor.motionBlur)
                    let tap = Shapes.faded(placed(s, at: CGPoint(x: p.x - (p.x - q.x) * u, y: p.y - (p.y - q.y) * u), scale: st.scale),
                                           1 / Double(n))
                    acc = acc.map { tap.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? tap
                }
                img = acc!
            }
        }
        return Shapes.faded(img, st.opacity).composited(over: base)
    }

    /// Where the cursor's hotspot is on the output at recording time `t` (top-left origin), nil while it's hidden.
    func cursorPoint(t: Double) -> CGPoint? {
        guard let st = scene.cursor.state(at: t), st.opacity > 0.05 else { return nil }
        return map(st.position, scene.geometry(at: t).screen)
    }

    private func drawClicks(t: Double, g: StageGeometry, over base: CIImage) -> CIImage {
        if look.cursor.clickEffect == .ripple { return drawRipples(t: t, g: g, over: base) }
        guard look.cursor.clickEffect == .ring, let st = scene.cursor.state(at: t), !st.clicks.isEmpty else { return base }
        var out = base
        let unit = min(size.width, size.height)
        for c in st.clicks {
            let u = c.age / CursorTrack.ringDuration
            let e = 1 - pow(1 - u, 3)                                          // ease out
            let fade = smoothstep(0, 0.15, u) * (1 - smoothstep(0.2, 1, u))
            let r = unit * (0.006 + 0.034 * CGFloat(e)) * CGFloat(max(1, min(g.zoom, 2.5)) * 0.8 + 0.2)
            let p = map(c.position, g.screen)
            let center = CGPoint(x: p.x, y: size.height - p.y)
            let w = max(1.5, 0.0028 * unit)
            func circle(_ radius: CGFloat) -> CIImage {
                Shapes.circle(CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
            }
            func fill(_ mask: CIImage, white: Bool, _ alpha: Double) -> CIImage {
                let v: CGFloat = white ? 1 : 0
                return Shapes.faded(Shapes.masked(CIImage(color: CIColor(red: v, green: v, blue: v)).cropped(to: mask.extent), by: mask), alpha)
            }
            // A soft dark halo just outside the ring (a radial falloff, kept outside it), a faint disc, a crisp rim.
            let grad = CIFilter.radialGradient()
            grad.center = center
            grad.radius0 = Float(r); grad.radius1 = Float(r + 4 * w)
            grad.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 0.16 * fade)      // premultiplied black
            grad.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            guard let haloImage = grad.outputImage else { continue }
            let halo = haloImage.cropped(to: circle(r + 4 * w).extent)
                .applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: circle(r)])
            let disc = fill(circle(r), white: true, 0.16 * fade)
            let rimMask = circle(r + w / 2).applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: circle(max(0.5, r - w / 2))])
            let rim = fill(rimMask, white: true, 0.85 * fade)
            out = rim.composited(over: disc.composited(over: halo.composited(over: out)))
        }
        return out
    }

    /// Two thin rings that spread out one after the other from each click.
    private func drawRipples(t: Double, g: StageGeometry, over base: CIImage) -> CIImage {
        guard let st = scene.cursor.state(at: t), !st.clicks.isEmpty else { return base }
        var out = base
        let unit = min(size.width, size.height)
        for c in st.clicks {
            let p = map(c.position, g.screen)
            let center = CGPoint(x: p.x, y: size.height - p.y)
            for (k, lag) in [0.0, 0.12].enumerated() {
                let u = (c.age - lag) / (CursorTrack.ringDuration - 0.12)
                guard u > 0, u < 1 else { continue }
                let e = 1 - pow(1 - u, 2)
                let r = unit * (0.01 + 0.05 * CGFloat(e)) * CGFloat(max(1, min(g.zoom, 2.5)) * 0.7 + 0.3)
                let w = max(1.2, 0.002 * unit * CGFloat(1 - u * 0.6))
                let outer = Shapes.circle(CGRect(x: center.x - r - w / 2, y: center.y - r - w / 2, width: 2 * r + w, height: 2 * r + w))
                let inner = Shapes.circle(CGRect(x: center.x - r + w / 2, y: center.y - r + w / 2, width: max(1, 2 * r - w), height: max(1, 2 * r - w)))
                let ring = outer.applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: inner])
                let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: ring.extent)
                out = Shapes.faded(Shapes.masked(white, by: ring), (1 - u) * (k == 0 ? 0.9 : 0.55)).composited(over: out)
            }
        }
        return out
    }

    private func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let u = min(max((x - a) / (b - a), 0), 1)
        return u * u * (3 - 2 * u)
    }

    // MARK: Camera

    private func drawCamera(_ camera: CIImage, rect: CGRect, round: Double, opacity: Double, over base: CIImage) -> CIImage {
        let r = ci(rect)
        guard r.width > 2, r.height > 2 else { return base }
        var cam = camera
        if look.camera.mirror {
            let e = cam.extent
            cam = cam.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -(e.minX + e.maxX), y: 0))
        }
        let filled = cover(cam, r)
        let radius = CGFloat(round) * min(r.width, r.height)
        let full = r.width >= size.width - 1 && r.height >= size.height - 1
        let mask = round >= 0.499 ? Shapes.circle(r) : Shapes.roundedRect(r, radius: radius)
        var out = base
        if !full {
            let sh = Shapes.shadow(of: mask, opacity: 0.35 * opacity, sigma: Double(14 * k), offset: CGVector(dx: 0, dy: -6 * k))
            out = sh.composited(over: out)
            // A thin light rim lifts the bubble off busy backgrounds.
            let rim = Shapes.faded(Shapes.masked(CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1)).cropped(to: r.insetBy(dx: -2 * k, dy: -2 * k)),
                                                 by: round >= 0.499 ? Shapes.circle(r.insetBy(dx: -1.5 * k, dy: -1.5 * k))
                                                    : Shapes.roundedRect(r.insetBy(dx: -1.5 * k, dy: -1.5 * k), radius: radius + 1.5 * k)),
                                   0.18 * opacity)
            out = rim.composited(over: out)
        }
        let layer = full ? filled : Shapes.masked(filled, by: mask)
        return Shapes.faded(layer, opacity).composited(over: out)
    }
}
