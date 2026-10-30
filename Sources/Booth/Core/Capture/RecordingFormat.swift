import CoreGraphics
import Foundation

// The folder a Stage recording is written to, and read back from by the compositor. The contract is
// docs/RECORDING_FORMAT.md: keep the two in step.

enum RecordingFormat {
    static let version = 1
    static let bundleExtension = "boothrec"
    static let manifestFile = "recording.json"
    static let eventsFile = "events.json"
    static let cursorsDir = "cursors"

    enum Stream: String, CaseIterable {
        case screen, camera, mic, system
        var file: String {
            switch self {
            case .screen: return "screen.mov"
            case .camera: return "camera.mov"
            case .mic: return "mic.wav"
            case .system: return "system.m4a"
            }
        }
    }

    static func newID(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func readManifest(_ bundle: URL) throws -> RecordingManifest {
        try decoder.decode(RecordingManifest.self, from: Data(contentsOf: bundle.appendingPathComponent(manifestFile)))
    }
}

/// `recording.json`.
struct RecordingManifest: Codable {
    struct Source: Codable {
        var kind: String                // display | window | region
        var displayID: UInt32?
        var windowID: UInt32?
        var app: String?
        var title: String?
        /// The captured area in global screen points (origin top-left of the main display), at the start.
        var rectPoints: [Double]
        var scale: Double
        var pixelSize: [Int]
    }

    struct Clock: Codable {
        /// Host time of the first screen frame, in nanoseconds of the host clock.
        var hostTimeZero: UInt64
    }

    struct Stream: Codable {
        var file: String
        /// Host time of the stream's first sample, in nanoseconds of the host clock.
        var hostTimeStart: UInt64
        var fps: Double?
        var device: String?
        /// Where the stream's first sample sits on the recording clock (hostTimeStart − hostTimeZero), in seconds.
        var start: Double?
        var duration: Double?
    }

    struct Marker: Codable { var t: Double; var label: String }
    struct Pause: Codable { var wallStart: Date; var wallEnd: Date }

    var version = RecordingFormat.version
    var id: String
    var created: Date
    var source: Source
    var clock: Clock
    var duration: Double
    var streams: [String: Stream]
    var markers: [Marker] = []
    var pauses: [Pause] = []

    func stream(_ s: RecordingFormat.Stream) -> Stream? { streams[s.rawValue] }
}

/// Maps global screen points to pixels of `screen.mov`. A window capture follows the window, so its area can move:
/// `areas` holds the captured area over time (host ticks), and a point is mapped with the area current at its time.
struct CaptureGeometry {
    var scale: Double
    var areas: [(host: UInt64, rect: CGRect)]

    init(rect: CGRect, scale: Double, host: UInt64 = 0) {
        self.scale = scale
        areas = [(host, rect)]
    }

    mutating func moved(to rect: CGRect, at host: UInt64) {
        if areas.last?.rect != rect { areas.append((host, rect)) }
    }

    func area(at host: UInt64) -> CGRect {
        var r = areas[0].rect
        for a in areas where a.host <= host { r = a.rect }
        return r
    }

    /// A global point (top-left origin) as pixels of the captured video.
    func pixel(_ p: CGPoint, at host: UInt64) -> CGPoint {
        let a = area(at: host)
        return CGPoint(x: (p.x - a.minX) * scale, y: (p.y - a.minY) * scale)
    }

    func pixelRect(_ r: CGRect, at host: UInt64) -> CGRect {
        let o = pixel(r.origin, at: host)
        return CGRect(x: o.x, y: o.y, width: r.width * scale, height: r.height * scale)
    }
}

/// `events.json`: what the cursor, mouse, keyboard and windows did, on the recording clock, in video pixels.
struct EventLog {
    struct Move { var t: Double; var x: Double; var y: Double; var cursor: String }
    struct Click { var t: Double; var x: Double; var y: Double; var button: String; var phase: String; var count: Int }
    struct Key { var t: Double; var keyCode: Int; var chars: String; var modifiers: [String]; var phase: String }
    struct Scroll { var t: Double; var x: Double; var y: Double; var dx: Double; var dy: Double }
    struct Window { var t: Double; var bundleID: String; var app: String; var title: String; var rect: CGRect }
    struct Cursor { var file: String; var hotspot: CGPoint; var size: CGSize; var system: String? }

    var moves: [Move] = []
    var clicks: [Click] = []
    var keys: [Key] = []
    var scrolls: [Scroll] = []
    var windows: [Window] = []
    var cursors: [String: Cursor] = [:]

    private static func r(_ v: Double, _ places: Double) -> Double { (v * places).rounded() / places }

    func jsonObject() -> [String: Any] {
        let t = { Self.r($0, 10000) }, p = { Self.r($0, 100) }
        return [
            "version": RecordingFormat.version,
            "moves": moves.map { [t($0.t), p($0.x), p($0.y), $0.cursor] as [Any] },
            "clicks": clicks.map { [t($0.t), p($0.x), p($0.y), $0.button, $0.phase, $0.count] as [Any] },
            "keys": keys.map { [t($0.t), $0.keyCode, $0.chars, $0.modifiers, $0.phase] as [Any] },
            "scrolls": scrolls.map { [t($0.t), p($0.x), p($0.y), p($0.dx), p($0.dy)] as [Any] },
            "windows": windows.map {
                [t($0.t), $0.bundleID, $0.app, $0.title,
                 [p($0.rect.minX), p($0.rect.minY), p($0.rect.width), p($0.rect.height)]] as [Any]
            },
            "cursors": cursors.mapValues { c -> [String: Any] in
                var o: [String: Any] = ["file": c.file, "hotspot": [p(c.hotspot.x), p(c.hotspot.y)],
                                        "size": [p(c.size.width), p(c.size.height)]]
                if let s = c.system { o["system"] = s }
                return o
            },
        ]
    }

    func write(to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject(), options: [.sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    static func read(_ url: URL) throws -> EventLog {
        guard let o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { return EventLog() }
        func rows(_ k: String) -> [[Any]] { o[k] as? [[Any]] ?? [] }
        func d(_ v: Any) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        var e = EventLog()
        e.moves = rows("moves").map { Move(t: d($0[0]), x: d($0[1]), y: d($0[2]), cursor: $0[3] as? String ?? "") }
        e.clicks = rows("clicks").map {
            Click(t: d($0[0]), x: d($0[1]), y: d($0[2]), button: $0[3] as? String ?? "", phase: $0[4] as? String ?? "",
                  count: Int(d($0[5])))
        }
        e.keys = rows("keys").map {
            Key(t: d($0[0]), keyCode: Int(d($0[1])), chars: $0[2] as? String ?? "", modifiers: $0[3] as? [String] ?? [],
                phase: $0[4] as? String ?? "")
        }
        e.scrolls = rows("scrolls").map { Scroll(t: d($0[0]), x: d($0[1]), y: d($0[2]), dx: d($0[3]), dy: d($0[4])) }
        e.windows = rows("windows").map {
            let r = ($0[4] as? [Any] ?? []).map(d)
            return Window(t: d($0[0]), bundleID: $0[1] as? String ?? "", app: $0[2] as? String ?? "", title: $0[3] as? String ?? "",
                          rect: r.count == 4 ? CGRect(x: r[0], y: r[1], width: r[2], height: r[3]) : .zero)
        }
        for (k, v) in o["cursors"] as? [String: [String: Any]] ?? [:] {
            let h = (v["hotspot"] as? [Any] ?? []).map(d), s = (v["size"] as? [Any] ?? []).map(d)
            e.cursors[k] = Cursor(file: v["file"] as? String ?? "", hotspot: h.count == 2 ? CGPoint(x: h[0], y: h[1]) : .zero,
                                  size: s.count == 2 ? CGSize(width: s[0], height: s[1]) : .zero, system: v["system"] as? String)
        }
        return e
    }
}

/// Events as captured: host ticks and global points. `finish` puts them on the recording clock and in video pixels.
struct RawEventLog {
    struct Move { var host: UInt64; var point: CGPoint; var cursor: String }
    struct Click { var host: UInt64; var point: CGPoint; var button: String; var phase: String; var count: Int }
    struct Key { var host: UInt64; var keyCode: Int; var chars: String; var modifiers: [String]; var phase: String }
    struct Scroll { var host: UInt64; var point: CGPoint; var dx: Double; var dy: Double }
    struct Window { var host: UInt64; var bundleID: String; var app: String; var title: String; var rect: CGRect }

    var moves: [Move] = []
    var clicks: [Click] = []
    var keys: [Key] = []
    var scrolls: [Scroll] = []
    var windows: [Window] = []
    var cursors: [String: EventLog.Cursor] = [:]

    /// Times relative to `zero` (host ticks) with paused spans removed; events inside a pause are dropped.
    func finish(zero: UInt64, geometry: CaptureGeometry, pauses: PauseLedger) -> EventLog {
        func t(_ h: UInt64) -> Double? {
            if pauses.isPaused(h) { return nil }
            let paused = pauses.pausedTicks(before: h)
            return h >= paused ? CaptureClock.seconds(h - paused, minus: zero) : CaptureClock.seconds(h, minus: zero)
        }
        var e = EventLog()
        e.moves = moves.compactMap { m in
            t(m.host).map { let p = geometry.pixel(m.point, at: m.host); return .init(t: $0, x: p.x, y: p.y, cursor: m.cursor) }
        }
        e.clicks = clicks.compactMap { c in
            t(c.host).map {
                let p = geometry.pixel(c.point, at: c.host)
                return .init(t: $0, x: p.x, y: p.y, button: c.button, phase: c.phase, count: c.count)
            }
        }
        e.keys = keys.compactMap { k in t(k.host).map { .init(t: $0, keyCode: k.keyCode, chars: k.chars, modifiers: k.modifiers, phase: k.phase) } }
        e.scrolls = scrolls.compactMap { s in
            t(s.host).map { let p = geometry.pixel(s.point, at: s.host); return .init(t: $0, x: p.x, y: p.y, dx: s.dx, dy: s.dy) }
        }
        e.windows = windows.compactMap { w in
            t(w.host).map { .init(t: $0, bundleID: w.bundleID, app: w.app, title: w.title, rect: geometry.pixelRect(w.rect, at: w.host)) }
        }
        e.cursors = cursors
        return e
    }
}
