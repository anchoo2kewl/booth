// Draws Booth's app icon (a studio microphone on a deep blue rounded square) into an .iconset.
//   swiftc scripts/make-icon.swift -o .build/make-icon && .build/make-icon <out.iconset>
import AppKit

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    let s = CGFloat(px) / 1024
    cg.scaleBy(x: s, y: s)

    // Body: Apple's icon grid puts the rounded square at 824 pt inside 1024, with a soft drop shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    cg.addPath(shape)
    cg.setFillColor(NSColor.black.cgColor)
    cg.fillPath()
    cg.restoreGState()

    cg.saveGState()
    cg.addPath(shape)
    cg.clip()
    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                        colors: [NSColor(red: 0.16, green: 0.20, blue: 0.42, alpha: 1).cgColor,
                                 NSColor(red: 0.05, green: 0.06, blue: 0.16, alpha: 1).cgColor] as CFArray,
                        locations: [0, 1])!
    cg.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // A warm glow behind the mic, like a lit booth.
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [NSColor(red: 1, green: 0.55, blue: 0.25, alpha: 0.45).cgColor,
                                   NSColor(red: 1, green: 0.55, blue: 0.25, alpha: 0).cgColor] as CFArray,
                          locations: [0, 1])!
    cg.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 590), startRadius: 0,
                          endCenter: CGPoint(x: 512, y: 590), endRadius: 360, options: [])

    // Sound waves either side of the head.
    cg.setLineCap(.round)
    cg.setStrokeColor(NSColor(red: 1, green: 0.72, blue: 0.45, alpha: 0.9).cgColor)
    for (r, a) in [(205.0, 0.9), (275.0, 0.55)] {
        cg.setLineWidth(26)
        cg.setAlpha(a)
        for side in [0.0, Double.pi] {
            cg.addArc(center: CGPoint(x: 512, y: 600), radius: r, startAngle: side - 0.5, endAngle: side + 0.5, clockwise: false)
            cg.strokePath()
        }
    }
    cg.setAlpha(1)

    // Microphone: capsule head with grille slots, cradle, stem, base.
    let white = NSColor(white: 0.97, alpha: 1).cgColor
    let head = CGRect(x: 512 - 105, y: 470, width: 210, height: 330)
    cg.addPath(CGPath(roundedRect: head, cornerWidth: 105, cornerHeight: 105, transform: nil))
    cg.setFillColor(white)
    cg.fillPath()
    cg.setStrokeColor(NSColor(red: 0.16, green: 0.20, blue: 0.42, alpha: 0.55).cgColor)
    cg.setLineWidth(14)
    for y in stride(from: 560.0, through: 720.0, by: 40) {
        cg.move(to: CGPoint(x: 512 - 62, y: y))
        cg.addLine(to: CGPoint(x: 512 + 62, y: y))
    }
    cg.strokePath()

    cg.setStrokeColor(white)
    cg.setLineWidth(30)
    cg.addArc(center: CGPoint(x: 512, y: 590), radius: 150, startAngle: .pi * 1.08, endAngle: .pi * 1.92, clockwise: false)
    cg.strokePath()
    cg.move(to: CGPoint(x: 512, y: 440))
    cg.addLine(to: CGPoint(x: 512, y: 300))
    cg.strokePath()
    cg.move(to: CGPoint(x: 512 - 110, y: 285))
    cg.addLine(to: CGPoint(x: 512 + 110, y: 285))
    cg.strokePath()
    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Booth.iconset")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
print(out.path)
