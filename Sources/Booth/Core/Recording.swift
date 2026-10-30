import CoreGraphics
import Foundation
import ImageIO

// A Stage recording on disk: a `.boothrec` folder of separate streams plus the cursor/click/key log, as described in
// docs/RECORDING_FORMAT.md. This is the reader every renderer uses; the capture layer writes the same format.

struct RecordingManifest: Codable, Hashable {
    struct Source: Codable, Hashable {
        var kind: String
        var displayID: UInt32?
        var windowID: UInt32?
        var app: String?
        var title: String?
        var rectPoints: [Double]?
        var scale: Double?
        var pixelSize: [Double]?
    }
    struct Clock: Codable, Hashable { var hostTimeZero: UInt64 }
    struct Stream: Codable, Hashable {
        var file: String
        var hostTimeStart: UInt64?
        var fps: Double?
        var device: String?
        /// Seconds on the recording clock where the stream starts (= hostTimeStart − hostTimeZero), when given.
        var start: Double?
        /// Seconds of the stream after pauses are cut, when given.
        var duration: Double?
    }
    struct Marker: Codable, Hashable { var t: Double; var label: String? }

    var version: Int
    var id: String
    var created: String?
    var source: Source
    var clock: Clock
    var duration: Double
    var streams: [String: Stream]
    var markers: [Marker]?

    /// Seconds on the recording clock at which a stream's first sample plays (negative = before the first screen frame).
    func start(of stream: String) -> Double {
        if let s = streams[stream]?.start { return s }
        guard let h = streams[stream]?.hostTimeStart else { return 0 }
        return (Double(h) - Double(clock.hostTimeZero)) / 1e9
    }

    var pixelSize: CGSize {
        guard let p = source.pixelSize, p.count == 2 else { return CGSize(width: 1920, height: 1080) }
        return CGSize(width: p[0], height: p[1])
    }
}

/// The event log. Rows are stored as compact JSON arrays (see the format doc); here they're typed.
struct RecordingEvents: Hashable {
    struct Move: Hashable { var t: Double; var x: Double; var y: Double; var cursor: String }
    enum Button: String { case left, right, other }
    struct Click: Hashable { var t: Double; var x: Double; var y: Double; var button: Button; var down: Bool; var count: Int }
    struct Key: Hashable { var t: Double; var code: Int; var chars: String; var modifiers: [String]; var down: Bool }
    struct Scroll: Hashable { var t: Double; var x: Double; var y: Double; var dx: Double; var dy: Double }
    struct Window: Hashable { var t: Double; var bundleID: String; var app: String; var title: String; var rect: CGRect }
    struct Cursor: Codable, Hashable {
        var file: String?
        var hotspot: [Double]?
        var size: [Double]?
        var system: String?
    }

    var moves: [Move] = []
    var clicks: [Click] = []
    var keys: [Key] = []
    var scrolls: [Scroll] = []
    var windows: [Window] = []
    var cursors: [String: Cursor] = [:]
}

extension RecordingEvents: Codable {
    private enum K: String, CodingKey { case version, moves, clicks, keys, scrolls, windows, cursors }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        func rows(_ k: K) throws -> [[JSONValue]] { try c.decodeIfPresent([[JSONValue]].self, forKey: k) ?? [] }
        moves = try rows(.moves).compactMap { r in
            guard r.count >= 3, let t = r[0].double, let x = r[1].double, let y = r[2].double else { return nil }
            return Move(t: t, x: x, y: y, cursor: r.count > 3 ? r[3].string ?? "" : "")
        }
        clicks = try rows(.clicks).compactMap { r in
            guard r.count >= 5, let t = r[0].double, let x = r[1].double, let y = r[2].double else { return nil }
            return Click(t: t, x: x, y: y, button: Button(rawValue: r[3].string ?? "left") ?? .other,
                         down: r[4].string == "down", count: r.count > 5 ? Int(r[5].double ?? 1) : 1)
        }
        keys = try rows(.keys).compactMap { r in
            guard r.count >= 2, let t = r[0].double else { return nil }
            return Key(t: t, code: Int(r[1].double ?? 0), chars: r.count > 2 ? r[2].string ?? "" : "",
                       modifiers: r.count > 3 ? (r[3].array ?? []).compactMap(\.string) : [],
                       down: r.count > 4 ? r[4].string != "up" : true)
        }
        scrolls = try rows(.scrolls).compactMap { r in
            guard r.count >= 5, let t = r[0].double else { return nil }
            return Scroll(t: t, x: r[1].double ?? 0, y: r[2].double ?? 0, dx: r[3].double ?? 0, dy: r[4].double ?? 0)
        }
        windows = try rows(.windows).compactMap { r in
            guard r.count >= 5, let t = r[0].double, let a = r[4].array, a.count == 4 else { return nil }
            let v = a.map { $0.double ?? 0 }
            return Window(t: t, bundleID: r[1].string ?? "", app: r[2].string ?? "", title: r[3].string ?? "",
                          rect: CGRect(x: v[0], y: v[1], width: v[2], height: v[3]))
        }
        cursors = try c.decodeIfPresent([String: Cursor].self, forKey: .cursors) ?? [:]
        moves.sort { $0.t < $1.t }; clicks.sort { $0.t < $1.t }; keys.sort { $0.t < $1.t }
        scrolls.sort { $0.t < $1.t }; windows.sort { $0.t < $1.t }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(1, forKey: .version)
        try c.encode(moves.map { [JSONValue.number($0.t), .number($0.x), .number($0.y), .string($0.cursor)] }, forKey: .moves)
        try c.encode(clicks.map { [JSONValue.number($0.t), .number($0.x), .number($0.y), .string($0.button.rawValue),
                                   .string($0.down ? "down" : "up"), .number(Double($0.count))] }, forKey: .clicks)
        try c.encode(keys.map { [JSONValue.number($0.t), .number(Double($0.code)), .string($0.chars),
                                 .array($0.modifiers.map { .string($0) }), .string($0.down ? "down" : "up")] }, forKey: .keys)
        try c.encode(scrolls.map { [JSONValue.number($0.t), .number($0.x), .number($0.y), .number($0.dx), .number($0.dy)] }, forKey: .scrolls)
        try c.encode(windows.map { [JSONValue.number($0.t), .string($0.bundleID), .string($0.app), .string($0.title),
                                    .array([.number($0.rect.minX), .number($0.rect.minY), .number($0.rect.width), .number($0.rect.height)])] },
                     forKey: .windows)
        try c.encode(cursors, forKey: .cursors)
    }
}

/// A `.boothrec` folder, read.
struct RecordingDocument {
    var url: URL
    var manifest: RecordingManifest
    var events: RecordingEvents

    var screenURL: URL? { file("screen") }
    var cameraURL: URL? { file("camera") }
    var micURL: URL? { file("mic") }
    var systemURL: URL? { file("system") }
    var size: CGSize { manifest.pixelSize }
    var duration: Double { manifest.duration }

    func file(_ stream: String) -> URL? {
        guard let f = manifest.streams[stream]?.file else { return nil }
        let u = url.appendingPathComponent(f)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    static func load(_ url: URL) throws -> RecordingDocument {
        let dec = JSONDecoder()
        let m = try dec.decode(RecordingManifest.self, from: Data(contentsOf: url.appendingPathComponent("recording.json")))
        let evURL = url.appendingPathComponent("events.json")
        let ev = FileManager.default.fileExists(atPath: evURL.path)
            ? try dec.decode(RecordingEvents.self, from: Data(contentsOf: evURL)) : RecordingEvents()
        return RecordingDocument(url: url, manifest: m, events: ev)
    }

    /// The recorded image for a cursor id, if the log has one (used when the cursor isn't a known system shape).
    func cursorImage(_ id: String) -> CGImage? {
        guard let f = events.cursors[id]?.file,
              let src = CGImageSourceCreateWithURL(url.appendingPathComponent(f) as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}
