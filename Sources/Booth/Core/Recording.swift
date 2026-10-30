import CoreGraphics
import Foundation
import ImageIO

// Reading a Stage recording back for rendering: the `.boothrec` folder's manifest and event log (types in
// Core/Capture/RecordingFormat.swift, contract in docs/RECORDING_FORMAT.md), with the lookups renderers need.

extension RecordingManifest {
    /// Seconds on the recording clock at which a stream's first sample plays (negative = before the first screen
    /// frame). Prefers the stream's `start`, else works it out from host times.
    func start(of stream: String) -> Double {
        guard let s = streams[stream] else { return 0 }
        if let start = s.start { return start }
        return (Double(s.hostTimeStart) - Double(clock.hostTimeZero)) / 1e9
    }

    /// Pixel size of `screen.mov`.
    var screenSize: CGSize {
        let p = source.pixelSize
        return p.count == 2 ? CGSize(width: p[0], height: p[1]) : CGSize(width: 1920, height: 1080)
    }
}

extension EventLog.Click {
    var isDown: Bool { phase == "down" }
}

extension EventLog.Key {
    var isDown: Bool { phase != "up" }
}

/// A `.boothrec` folder, read.
struct RecordingDocument {
    var url: URL
    var manifest: RecordingManifest
    var events: EventLog

    var screenURL: URL? { file("screen") }
    var cameraURL: URL? { file("camera") }
    var micURL: URL? { file("mic") }
    var systemURL: URL? { file("system") }
    var size: CGSize { manifest.screenSize }
    var duration: Double { manifest.duration }

    func file(_ stream: String) -> URL? {
        guard let f = manifest.streams[stream]?.file else { return nil }
        let u = url.appendingPathComponent(f)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    static func load(_ url: URL) throws -> RecordingDocument {
        let m = try RecordingFormat.readManifest(url)
        let evURL = url.appendingPathComponent(RecordingFormat.eventsFile)
        let ev = FileManager.default.fileExists(atPath: evURL.path) ? try EventLog.read(evURL) : EventLog()
        return RecordingDocument(url: url, manifest: m, events: ev.sorted())
    }

    /// The recorded image for a cursor id (used when the cursor isn't a shape we draw ourselves).
    func cursorImage(_ id: String) -> CGImage? {
        guard let f = events.cursors[id]?.file, !f.isEmpty,
              let src = CGImageSourceCreateWithURL(url.appendingPathComponent(f) as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

extension EventLog {
    /// Every list in time order (renderers binary-search them).
    func sorted() -> EventLog {
        var e = self
        e.moves.sort { $0.t < $1.t }; e.clicks.sort { $0.t < $1.t }; e.keys.sort { $0.t < $1.t }
        e.scrolls.sort { $0.t < $1.t }; e.windows.sort { $0.t < $1.t }
        return e
    }
}
