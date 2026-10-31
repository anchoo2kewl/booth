import CoreGraphics
import Foundation

// Colour themes for diagrams turned into motion scenes: the drawing's colours remapped by hue family into a brand
// palette (or kept as drawn).

// MARK: - Theme

struct DiagramTheme: Codable, Hashable {
    var name: String
    var background: String
    var dots: String
    /// Soft background blobs (screen-anchored, a little parallax).
    var glow: [String]
    /// Label and text colour; nil = the element's stroke colour (as go-draw draws it).
    var ink: String?
    /// Remap the drawing's colours into this palette (by hue family); false = keep them.
    var remap: Bool
    var fontWeight: Double = 0.23   // NSFont.Weight raw value (0.23 ≈ semibold)
    var accent: String

    static let brand = DiagramTheme(name: "brand", background: "#F2F1EA", dots: "#D9DDD3", glow: ["#DCE9DF", "#EFE4D6"],
                                    ink: "#1F2A24", remap: true, accent: "#2E7D5B")
    static let source = DiagramTheme(name: "source", background: "#F8F8F8", dots: "#DADADE", glow: [],
                                     ink: nil, remap: false, fontWeight: 0, accent: "#6366F1")
    static let dark = DiagramTheme(name: "dark", background: "#14161A", dots: "#2A2E35", glow: ["#1C2A26", "#2A2018"],
                                   ink: "#ECEFF1", remap: true, accent: "#5FD3A4")
    static let all = [brand, source, dark]
    static func named(_ n: String?) -> DiagramTheme { all.first { $0.name == n } ?? brand }

    var isDark: Bool { name == "dark" }

    /// The themed stroke and fill for a source colour, as CSS hex.
    func stroke(_ hex: String?) -> String {
        let c = DiagramColor.parse(hex) ?? DiagramColor(r: 0.12, g: 0.12, b: 0.18, a: 1)
        return (remap ? family(c).stroke : c).hex
    }

    func fill(_ hex: String?) -> String? {
        guard let hex, hex != "transparent", let c = DiagramColor.parse(hex), c.a > 0 else { return nil }
        return (remap ? family(c).fill : c).hex
    }

    func text(_ stroke: String?) -> String {
        if let ink { return ink }
        return self.stroke(stroke)
    }

    private func family(_ c: DiagramColor) -> (stroke: DiagramColor, fill: DiagramColor) {
        let (h, s, v) = c.hsv
        let dark = isDark
        func pair(_ s: String, _ lf: String, _ df: String) -> (DiagramColor, DiagramColor) {
            (DiagramColor.parse(s)!, DiagramColor.parse(dark ? df : lf)!)
        }
        if s < 0.18 || v < 0.15 {
            return dark ? (DiagramColor.parse("#C9CFCB")!, DiagramColor.parse("#20242A")!) : (DiagramColor.parse("#3A4640")!, DiagramColor.parse("#FBFBF7")!)
        }
        switch h {
        case 0..<15, 345...360: return pair(dark ? "#F08A63" : "#B4532A", "#F6E4DA", "#3A221A")       // red → rust
        case 15..<50: return pair(dark ? "#E8C26A" : "#A97A22", "#F5ECD7", "#33291A")                 // amber → ochre
        case 50..<170: return pair(dark ? "#7FD6A8" : "#3F7F5F", "#E4EFE6", "#1C2E25")                // green → sage
        case 170..<250: return pair(dark ? "#5FD3A4" : "#2E7D5B", "#E2EEE7", "#18302A")               // blue → brand green
        case 250..<300: return pair(dark ? "#79C7CB" : "#2F6F73", "#E1EDEE", "#192C2E")               // violet → teal
        default: return pair(dark ? "#F29B86" : "#C0654A", "#F7E7E1", "#3A2420")                      // pink → soft rust
        }
    }
}

struct DiagramColor: Hashable {
    var r: Double, g: Double, b: Double, a: Double

    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var hex: String {
        let h = String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
        return a < 1 ? String(format: "rgba(%d,%d,%d,%.3f)", Int(r * 255), Int(g * 255), Int(b * 255), a) : h
    }

    static func parse(_ s: String?) -> DiagramColor? {
        guard var h = s?.trimmingCharacters(in: .whitespaces).lowercased(), !h.isEmpty, h != "transparent" else { return nil }
        if h.hasPrefix("rgba(") || h.hasPrefix("rgb(") {
            let n = h.drop { $0 != "(" }.dropFirst().prefix { $0 != ")" }.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard n.count >= 3 else { return nil }
            return DiagramColor(r: n[0] / 255, g: n[1] / 255, b: n[2] / 255, a: n.count > 3 ? n[3] : 1)
        }
        guard h.hasPrefix("#") else { return nil }
        h.removeFirst()
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6 || h.count == 8, let v = UInt64(h, radix: 16) else { return nil }
        if h.count == 8 {
            return DiagramColor(r: Double((v >> 24) & 255) / 255, g: Double((v >> 16) & 255) / 255, b: Double((v >> 8) & 255) / 255, a: Double(v & 255) / 255)
        }
        return DiagramColor(r: Double((v >> 16) & 255) / 255, g: Double((v >> 8) & 255) / 255, b: Double(v & 255) / 255, a: 1)
    }

    /// Hue in degrees, saturation and value.
    var hsv: (Double, Double, Double) {
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        var h = 0.0
        if d > 0 {
            if mx == r { h = 60 * ((g - b) / d).truncatingRemainder(dividingBy: 6) }
            else if mx == g { h = 60 * ((b - r) / d + 2) }
            else { h = 60 * ((r - g) / d + 4) }
        }
        if h < 0 { h += 360 }
        return (h, mx == 0 ? 0 : d / mx, mx)
    }
}

