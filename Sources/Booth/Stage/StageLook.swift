import CoreGraphics
import Foundation

// A Look is every polish setting for a Stage recording in one place: background, frame, cursor, zoom, camera and
// audio. It's stored with the project (project.documents["stage"]) and can be saved as a preset (JSON), so one
// click gives a recording a finished style.

struct StageLook: Codable, Hashable {
    var name = "Custom"

    // MARK: Background
    enum BackgroundKind: String, Codable, CaseIterable { case gradient, solid, image, blurredScreen }
    struct Background: Codable, Hashable {
        var kind = BackgroundKind.gradient
        /// One of `Backdrops.gradients`.
        var gradient = "Lagoon"
        /// Hex colour for `solid`.
        var color = "#1C1F26"
        var imagePath: String?
        /// 0…100; 100 blurs by 5% of the output width.
        var blur = 0.0
        /// Blur the background a little while zoomed in (only when `blur` is 0).
        var blurWhileZoomed = true
        /// Move the background with the zoom, at an eighth of its scale, for depth.
        var parallax = true
    }
    var background = Background()

    // MARK: Frame
    struct Shadow: Codable, Hashable {
        /// 0…0.6
        var intensity = 0.3
        /// Offset in pixels at 1080p.
        var distance = 25.0
        /// Direction the shadow falls, degrees clockwise from the right (90 = straight down).
        var angle = 90.0
        /// Softness, 0…30.
        var blur = 20.0
    }
    /// Space around the screen, as a fraction of the output's shorter side. 0…0.25.
    var padding = 0.1
    /// Corner radius in pixels at 1080p. Corners are continuous (squircle), not circular arcs.
    var cornerRadius = 16.0
    var shadow = Shadow()
    /// A thin rim around the screen (pixels at 1080p, 0 = none).
    var inset = 0.0

    // MARK: Output
    enum Aspect: String, Codable, CaseIterable {
        case auto, wide = "16:9", square = "1:1", classic = "4:3", vertical = "9:16", portrait = "4:5"
        var ratio: Double? {
            switch self {
            case .auto: nil
            case .wide: 16.0 / 9
            case .square: 1
            case .classic: 4.0 / 3
            case .vertical: 9.0 / 16
            case .portrait: 4.0 / 5
            }
        }
    }
    var aspect = Aspect.auto
    /// Output height in pixels (720, 1080, 1440, 2160).
    var outputHeight = 1080.0
    var fps = 60.0

    // MARK: Cursor & zoom
    var cursor = CursorSettings()
    struct Zoom: Codable, Hashable {
        var auto = true
        var level = 2.0
        var includeTyping = true
        enum Feel: String, Codable, CaseIterable { case lively, focused, gentle }
        var feel = Feel.lively
        var spring: SpringConfig {
            switch feel {
            case .lively: .camera
            case .focused: .cameraFocused
            case .gentle: .cameraGentle
            }
        }
    }
    var zoom = Zoom()
    /// Motion blur on the screen while the camera moves, 0…1.
    var motionBlur = 0.5

    // MARK: Camera
    enum Anchor: String, Codable, CaseIterable {
        case topLeft, top, topRight, left, right, bottomLeft, bottom, bottomRight
    }
    enum CameraShape: String, Codable, CaseIterable { case circle, rounded, square }
    struct Camera: Codable, Hashable {
        var hidden = false
        var anchor = Anchor.bottomRight
        /// Width (or diameter) as a fraction of the output's shorter side.
        var size = 0.26
        var shape = CameraShape.circle
        var mirror = true
        /// Scale while zoomed in, so the camera gets out of the way.
        var zoomedScale = 0.8
    }
    var camera = Camera()

    // MARK: Audio
    struct Audio: Codable, Hashable {
        /// A voice-chain preset name (Booth's presets), or nil to leave the mic as recorded.
        var micPreset: String? = "SM57"
        var micLUFS = -14.0
        /// System audio level relative to the mic, dB.
        var systemGainDb = -6.0
    }
    var audio = Audio()

    // MARK: Derived sizes

    /// Output size for a recording of `screen` pixels. `outputHeight` is the short side (so "1080" is 1920×1080 wide
    /// and 1080×1920 vertical); both sides are even and fit within 3840×2160 (or 2160×3840).
    func outputSize(screen: CGSize) -> CGSize {
        let ratio: Double
        if let r = aspect.ratio {
            ratio = r
        } else {
            // Auto: the recording's shape plus the padding around it.
            let s = Double(screen.width / max(screen.height, 1))
            ratio = (s + 2 * padding) / (1 + 2 * padding)
        }
        let short = outputHeight
        var w = ratio >= 1 ? short * ratio : short
        var h = ratio >= 1 ? short : short / ratio
        let k = min(1, 3840 / max(w, h), 2160 / min(w, h))
        w *= k; h *= k
        return CGSize(width: (w / 2).rounded(.down) * 2, height: (h / 2).rounded(.down) * 2)
    }
}

// MARK: - Presets

extension StageLook {
    /// Built-in looks. Each is plain data, saved and shared as JSON like any user preset.
    static let presets: [StageLook] = {
        var clean = StageLook(); clean.name = "Lagoon"
        var dusk = StageLook(); dusk.name = "Dusk"; dusk.background.gradient = "Dusk"
        var ink = StageLook(); ink.name = "Ink"; ink.background.gradient = "Ink"; ink.shadow.intensity = 0.45
        var paper = StageLook(); paper.name = "Paper"; paper.background.kind = .solid; paper.background.color = "#ECE9E2"
        paper.shadow.intensity = 0.22; paper.cornerRadius = 12
        var focus = StageLook(); focus.name = "Close-up"; focus.background.gradient = "Ember"; focus.padding = 0.06
        focus.zoom.level = 2.4; focus.zoom.feel = .focused
        var calm = StageLook(); calm.name = "Calm"; calm.background.gradient = "Moss"; calm.zoom.feel = .gentle
        calm.cursor.smoothing = .smooth
        var vertical = StageLook(); vertical.name = "Vertical"; vertical.aspect = .vertical; vertical.background.gradient = "Orchid"
        vertical.padding = 0.05; vertical.zoom.level = 2.2; vertical.camera.anchor = .bottom; vertical.camera.size = 0.4
        var square = StageLook(); square.name = "Square"; square.aspect = .square; square.background.gradient = "Aurora"
        var blurred = StageLook(); blurred.name = "Glass"; blurred.background.kind = .blurredScreen; blurred.background.blur = 60
        var raw = StageLook(); raw.name = "Plain"; raw.padding = 0; raw.cornerRadius = 0; raw.shadow.intensity = 0
        raw.background.kind = .solid; raw.background.color = "#000000"; raw.zoom.auto = false; raw.motionBlur = 0
        raw.cursor.smoothing = .none; raw.cursor.clickEffect = .none; raw.cursor.motionBlur = 0; raw.audio.micPreset = nil
        return [clean, dusk, ink, paper, focus, calm, vertical, square, blurred, raw]
    }()

    static func preset(_ name: String) -> StageLook? {
        presets.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } ?? userPresets().first { $0.name == name }
    }

    static var userPresetsDir: URL {
        Processor.supportDir.appendingPathComponent("Looks", isDirectory: true)
    }

    static func userPresets() -> [StageLook] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: userPresetsDir, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" }.compactMap { try? load($0) }.sorted { $0.name < $1.name }
    }

    static func load(_ url: URL) throws -> StageLook { try JSONDecoder().decode(StageLook.self, from: Data(contentsOf: url)) }

    func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    func saveAsUserPreset() throws {
        try FileManager.default.createDirectory(at: Self.userPresetsDir, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-")
        try save(to: Self.userPresetsDir.appendingPathComponent("\(safe).json"))
    }
}

// MARK: - Backdrops

/// Booth's own background gradients: each is a base linear gradient plus soft glows, generated (no image files).
enum Backdrops {
    struct Gradient: Hashable {
        var name: String
        /// Base gradient, top-left to bottom-right.
        var from: String
        var to: String
        /// Glows: colour, centre (0…1, top-left origin), radius as a fraction of the diagonal.
        var glows: [(color: String, x: Double, y: Double, r: Double)]

        static func == (a: Gradient, b: Gradient) -> Bool { a.name == b.name }
        func hash(into h: inout Hasher) { h.combine(name) }
    }

    static let gradients: [Gradient] = [
        Gradient(name: "Lagoon", from: "#0E3B5C", to: "#0A8F8A", glows: [("#3FD0C9", 0.85, 0.15, 0.55), ("#1A4E9C", 0.1, 0.9, 0.6)]),
        Gradient(name: "Dusk", from: "#2B1B4A", to: "#C2556B", glows: [("#F29E6D", 0.9, 0.85, 0.5), ("#5B3C9E", 0.15, 0.1, 0.6)]),
        Gradient(name: "Ink", from: "#0B0D12", to: "#1D2433", glows: [("#3B4C7A", 0.8, 0.2, 0.6), ("#162238", 0.2, 0.9, 0.5)]),
        Gradient(name: "Ember", from: "#3A0F12", to: "#E0652B", glows: [("#FFB36B", 0.8, 0.2, 0.5), ("#7A1E2C", 0.1, 0.8, 0.6)]),
        Gradient(name: "Moss", from: "#16301F", to: "#6E9B57", glows: [("#B8D98A", 0.85, 0.2, 0.45), ("#1E4A3A", 0.15, 0.85, 0.6)]),
        Gradient(name: "Orchid", from: "#3B1E5E", to: "#D46FB4", glows: [("#F7B5E0", 0.85, 0.15, 0.45), ("#4A2C8F", 0.1, 0.9, 0.6)]),
        Gradient(name: "Aurora", from: "#0C1F3A", to: "#2E8F6E", glows: [("#7CF0C2", 0.75, 0.2, 0.5), ("#6A4BC4", 0.2, 0.25, 0.45)]),
        Gradient(name: "Sand", from: "#C9B69A", to: "#E9DCC6", glows: [("#F6EEDF", 0.8, 0.2, 0.5), ("#B59B78", 0.15, 0.9, 0.5)]),
        Gradient(name: "Slate", from: "#2A2F38", to: "#5B6576", glows: [("#8D99AE", 0.85, 0.15, 0.5), ("#1E222A", 0.1, 0.9, 0.6)]),
        Gradient(name: "Peach", from: "#F4A88C", to: "#F6D3A8", glows: [("#FFE9CF", 0.85, 0.2, 0.5), ("#E8817A", 0.1, 0.85, 0.55)]),
        Gradient(name: "Sky", from: "#3C7BD9", to: "#8EC5F5", glows: [("#D9EEFF", 0.85, 0.15, 0.5), ("#2F5FB8", 0.1, 0.9, 0.55)]),
        Gradient(name: "Night", from: "#05060A", to: "#141A2B", glows: [("#2C3E70", 0.85, 0.85, 0.55), ("#3A1F4D", 0.15, 0.1, 0.5)]),
    ]

    static func gradient(_ name: String) -> Gradient { gradients.first { $0.name == name } ?? gradients[0] }
}

extension CGColor {
    /// "#RRGGBB" or "#RRGGBBAA".
    static func hex(_ s: String) -> CGColor {
        var h = s.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        let v = UInt64(h, radix: 16) ?? 0
        let r, g, b, a: Double
        if h.count == 8 {
            r = Double((v >> 24) & 0xFF) / 255; g = Double((v >> 16) & 0xFF) / 255
            b = Double((v >> 8) & 0xFF) / 255; a = Double(v & 0xFF) / 255
        } else {
            r = Double((v >> 16) & 0xFF) / 255; g = Double((v >> 8) & 0xFF) / 255; b = Double(v & 0xFF) / 255; a = 1
        }
        return CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
}
