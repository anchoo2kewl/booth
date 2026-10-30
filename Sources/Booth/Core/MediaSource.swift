import AppKit
import AVFoundation
import Foundation

/// A file a timeline plays from: a video, an audio file, an image, or a recording bundle (a folder of streams
/// captured together, e.g. Stage's screen + camera + mic + cursor events).
struct MediaSource: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case video, audio, image, recording }

    var id: String
    var kind: Kind
    /// Absolute path, or a path relative to the project folder when `relative` is true (files the project owns,
    /// like takes, so the project folder can move).
    var path: String
    var relative: Bool?
    var duration: Double?
    var hasVideo: Bool?
    var hasAudio: Bool?
    var width: Int?
    var height: Int?
    var frameRate: Double?
    /// Anything else worth keeping: codec, capture settings, display scale, …
    var metadata: [String: JSONValue]?

    func url(in projectDir: URL) -> URL {
        relative == true ? projectDir.appendingPathComponent(path) : URL(fileURLWithPath: path)
    }

    /// Read a file's duration, tracks and picture format.
    static func probe(_ url: URL, id: String, relativeTo dir: URL? = nil) async throws -> MediaSource {
        let path: String, relative: Bool?
        if let dir, url.path.hasPrefix(dir.path + "/") {
            path = String(url.path.dropFirst(dir.path.count + 1)); relative = true
        } else {
            path = url.path; relative = nil
        }
        let ext = url.pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "heic", "tiff", "gif"].contains(ext) {
            let img = NSImage(contentsOf: url)
            return MediaSource(id: id, kind: .image, path: path, relative: relative, hasVideo: true, hasAudio: false,
                               width: img.map { Int($0.size.width) }, height: img.map { Int($0.size.height) })
        }
        if FileManager.default.fileExists(atPath: url.appendingPathComponent("recording.json").path) {
            return MediaSource(id: id, kind: .recording, path: path, relative: relative)
        }
        let asset = AVURLAsset(url: url)
        let dur = try await asset.load(.duration).seconds
        let v = try await asset.loadTracks(withMediaType: .video).first
        let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        var s = MediaSource(id: id, kind: v == nil ? .audio : .video, path: path, relative: relative,
                            duration: dur.isFinite ? dur : nil, hasVideo: v != nil, hasAudio: hasAudio)
        if let v {
            let size = try await v.load(.naturalSize).applying(try await v.load(.preferredTransform))
            s.width = Int(abs(size.width).rounded())
            s.height = Int(abs(size.height).rounded())
            let fps = try await v.load(.nominalFrameRate)
            s.frameRate = fps > 0 ? Double(fps) : nil
        }
        return s
    }
}
