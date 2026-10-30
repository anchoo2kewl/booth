import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

// Shape masks for compositing: rounded rectangles with continuous (squircle) corners, drawn per pixel on the GPU so
// they're sharp at any size and cost nothing to resize from frame to frame.

enum Shapes {
    /// Coverage of a rounded rectangle: inside 1, outside 0, about one pixel of antialiasing. Corners are
    /// superellipses with exponent `n` (2 = circular arcs, 4 = continuous "squircle" corners).
    private static let kernel: CIColorKernel? = {
        let src = """
        kernel vec4 boothRoundedRect(vec4 rect, float r, float n) {
            vec2 p = destCoord();
            vec2 lo = rect.xy + vec2(r);
            vec2 hi = rect.xy + rect.zw - vec2(r);
            vec2 c = clamp(p, lo, hi);
            vec2 d = abs(p - c) / r;
            float m = pow(pow(d.x, n) + pow(d.y, n), 1.0 / n);
            float a = clamp((1.0 - m) * r + 0.5, 0.0, 1.0);
            return vec4(a, a, a, a);
        }
        """
        return CIColorKernel(source: src)
    }()

    /// A white mask of `rect` (Core Image coordinates, y up) with corner `radius` in pixels.
    /// `continuous` corners are drawn as superellipses scaled to look like a circular corner of the same radius.
    static func roundedRect(_ rect: CGRect, radius: CGFloat, continuous: Bool = true) -> CIImage {
        let maxR = min(rect.width, rect.height) / 2
        var r = max(0.5, min(radius, maxR))
        var n: CGFloat = 2
        if continuous, radius > 0.5 {
            // A superellipse corner hugs the edges longer than an arc; give it more room so the curve reads the same.
            r = min(maxR, radius * 1.5)
            n = r >= maxR * 0.999 ? 2 : 4
        }
        let ext = rect.insetBy(dx: -2, dy: -2)
        if let k = kernel,
           let out = k.apply(extent: ext, arguments: [CIVector(cgRect: rect), r, n]) {
            return out
        }
        // Fallback: circular corners from the built-in generator.
        let g = CIFilter.roundedRectangleGenerator()
        g.extent = rect
        g.radius = Float(min(radius, maxR))
        g.color = .white
        return g.outputImage ?? CIImage(color: .white).cropped(to: rect)
    }

    /// A circle mask (Core Image coordinates).
    static func circle(_ rect: CGRect) -> CIImage {
        let side = min(rect.width, rect.height)
        let sq = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        return roundedRect(sq, radius: side / 2, continuous: false)
    }

    /// `image` kept only where `mask` is white.
    static func masked(_ image: CIImage, by mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithAlphaMask()
        f.inputImage = image
        f.backgroundImage = CIImage.empty()
        f.maskImage = mask
        return f.outputImage ?? image
    }

    /// Multiply an image's opacity.
    static func faded(_ image: CIImage, _ alpha: Double) -> CIImage {
        if alpha >= 0.999 { return image }
        let f = CIFilter.colorMatrix()
        f.inputImage = image
        let a = CGFloat(max(0, alpha))
        f.rVector = CIVector(x: a, y: 0, z: 0, w: 0)
        f.gVector = CIVector(x: 0, y: a, z: 0, w: 0)
        f.bVector = CIVector(x: 0, y: 0, z: a, w: 0)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: a)
        return f.outputImage ?? image
    }

    /// A Gaussian blur that doesn't darken the edges (the image is extended before blurring, then cropped back).
    static func blurred(_ image: CIImage, sigma: Double, crop: CGRect? = nil) -> CIImage {
        guard sigma > 0.3 else { return image }
        let rect = crop ?? image.extent
        return image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: rect)
    }

    /// A shadow for a mask: the mask in black at `opacity`, blurred and offset.
    static func shadow(of mask: CIImage, opacity: Double, sigma: Double, offset: CGVector) -> CIImage {
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: mask.extent)
        let shape = faded(masked(black, by: mask), opacity)
        let pad = sigma * 3
        let blurred = sigma > 0.3 ? shape.applyingGaussianBlur(sigma: sigma).cropped(to: mask.extent.insetBy(dx: -pad, dy: -pad)) : shape
        return blurred.transformed(by: CGAffineTransform(translationX: offset.dx, y: offset.dy))
    }
}
