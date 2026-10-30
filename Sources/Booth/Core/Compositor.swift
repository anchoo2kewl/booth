import AVFoundation
import CoreImage
import Foundation

// Rendering a timeline. A Compositor decides what the picture looks like at time t and what the mix sounds like;
// CompositionBuilder turns a timeline into an AVComposition (one composition track per timeline video track) that
// both preview (AVPlayerItem) and export (ExportService) play through. When the compositor leaves the picture
// untouched, no video composition is attached at all, so playback and export pass the source frames straight through.

/// One visible video clip's frame at the time being rendered.
struct FrameLayer {
    var track: Track
    var clip: Clip
    var image: CIImage
}

struct FrameRequest {
    var time: TimelineTime
    var renderSize: CGSize
    /// Bottom to top, in track order.
    var layers: [FrameLayer]
}

protocol Compositor: Sendable {
    /// True when the picture is a source video shown as-is: export copies it without re-encoding.
    var passthroughVideo: Bool { get }
    /// The project's mixed soundtrack for the whole timeline.
    func renderAudio(_ project: Project, rate: Double) throws -> AudioBuffer
    /// The picture at `request.time`.
    func renderFrame(_ request: FrameRequest) -> CIImage
}

/// Booth's compositor: the video untouched, and the voice track's takes laid in order with short crossfades
/// (a later take covers an earlier one where they overlap).
struct VoiceOverCompositor: Compositor {
    var passthroughVideo: Bool { true }

    func renderAudio(_ project: Project, rate: Double) throws -> AudioBuffer {
        guard let voice = project.timeline.track(role: TrackRole.voice) else {
            return AudioBuffer(samples: [Float](repeating: 0, count: Int(project.videoDuration * rate)), sampleRate: rate)
        }
        return try AudioMixer.render(track: voice, of: project, rate: rate)
    }

    func renderFrame(_ request: FrameRequest) -> CIImage { request.layers.last?.image ?? CIImage.black }
}

/// The general compositor: every visible video track drawn bottom to top (each frame fitted to the render size,
/// then its clip's and track's effects), and every unmuted audio track mixed.
struct StandardCompositor: Compositor {
    var passthroughVideo: Bool { false }
    var background = CIImage.black

    func renderAudio(_ project: Project, rate: Double) throws -> AudioBuffer {
        let n = Int(project.timeline.duration * rate)
        var out = [Float](repeating: 0, count: n)
        for t in project.timeline.tracks(.audio) where !t.isMuted {
            let s = try AudioMixer.render(track: t, of: project, rate: rate).samples
            for i in 0..<min(n, s.count) { out[i] += s[i] }
        }
        return AudioBuffer(samples: out, sampleRate: rate)
    }

    func renderFrame(_ r: FrameRequest) -> CIImage {
        let canvas = CGRect(origin: .zero, size: r.renderSize)
        var out = background.cropped(to: canvas)
        for layer in r.layers {
            let local = r.time - layer.clip.start
            var img = Self.fit(layer.image, in: canvas)
            img = VideoEffects.apply(layer.clip.effects ?? [], to: img, time: r.time, localTime: local, size: r.renderSize)
            img = VideoEffects.apply(layer.track.effects ?? [], to: img, time: r.time, localTime: r.time, size: r.renderSize)
            out = img.composited(over: out)
        }
        return out.cropped(to: canvas)
    }

    /// Scale to fit inside `rect`, centred.
    static func fit(_ image: CIImage, in rect: CGRect) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        let s = min(rect.width / e.width, rect.height / e.height)
        let w = e.width * s, h = e.height * s
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: rect.midX - w / 2, y: rect.midY - h / 2)))
    }
}

extension CIImage {
    static var black: CIImage { CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16)) }
}

// MARK: - Audio mixing

enum AudioMixer {
    static let crossfade = 0.015

    /// One audio track rendered over the whole timeline: clips laid in order onto silence, each covering what's
    /// under it, with `crossfade` ramps at its edges. (This is exactly Booth's take compositing.)
    static func render(track: Track, of project: Project, rate fs: Double) throws -> AudioBuffer {
        var out = [Float](repeating: 0, count: Int(project.timeline.duration * fs))
        let xf = max(1, Int(crossfade * fs))
        for clip in track.clips where clip.enabled {
            guard let source = project.timeline.source(clip.source) else { continue }
            let src = try load(source, project: project, rate: fs)
            let a = Int((clip.start * fs).rounded()), b = Int((clip.end * fs).rounded())
            let shift = Int(((clip.start - clip.sourceIn) * fs).rounded())
            let lo = max(0, a - xf), hi = min(out.count, b + xf)
            guard hi > lo else { continue }
            for i in lo..<hi {
                let rise = Float(i - (a - xf)) / Float(2 * xf)
                let fall = Float((b + xf) - i) / Float(2 * xf)
                let w = max(0, min(1, min(rise, fall)))
                let s: Float
                if clip.speed == 1 {
                    let j = i - shift
                    s = j >= 0 && j < src.count ? src[j] : 0
                } else {
                    // Varispeed (pitch follows speed): read the source at `speed` samples per output sample.
                    let x = clip.sourceIn * fs + Double(i - a) * clip.speed
                    let j = Int(x.rounded(.down)), f = Float(x - Double(j))
                    s = j >= 0 && j + 1 < src.count ? src[j] * (1 - f) + src[j + 1] * f : 0
                }
                out[i] = out[i] * (1 - w) + s * w
            }
        }
        return AudioBuffer(samples: out, sampleRate: fs)
    }

    /// A source's audio as mono at `rate`.
    static func load(_ source: MediaSource, project: Project, rate: Double) throws -> [Float] {
        let url = source.url(in: project.dir)
        if source.kind == .audio || ["wav", "aif", "aiff", "caf"].contains(url.pathExtension.lowercased()) {
            return AudioIO.resample(try AudioIO.load(url), to: rate).samples
        }
        return try Blocking.run { try await VideoAudio.decode(url, rate: rate) }.samples
    }
}

/// Bridge for synchronous code (MCP calls, offline renders) that needs an async AVFoundation API.
enum Blocking {
    static func run<T>(_ f: @escaping () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<T, Error>?
        Task.detached {
            do { result = .success(try await f()) } catch { result = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return try result!.get()
    }
}

// MARK: - Building compositions

enum CompositionBuilder {
    struct Built {
        var composition: AVMutableComposition
        var videoComposition: AVMutableVideoComposition?
        /// Composition track id → timeline track id, for the custom compositor.
        var trackMap: [CMPersistentTrackID: String]
        var renderSize: CGSize
    }

    /// The picture: one composition track per visible timeline video track, each clip at its place (speed applied).
    /// When the compositor isn't a passthrough, a video composition renders every frame through it.
    static func build(_ p: Project, compositor: any Compositor, renderSize: CGSize? = nil, fps forcedFPS: Double? = nil) async throws -> Built {
        let comp = AVMutableComposition()
        var map: [CMPersistentTrackID: String] = [:]
        var natural: CGSize?
        var fps: Double = 30
        for track in p.timeline.tracks(.video) where track.hidden != true {
            guard let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            map[ct.trackID] = track.id
            for clip in track.clips where clip.enabled {
                guard let src = p.timeline.source(clip.source), src.kind == .video else { continue }
                let asset = AVURLAsset(url: src.url(in: p.dir))
                guard let vt = try await asset.loadTracks(withMediaType: .video).first else { continue }
                let range = CMTimeRange(start: cm(clip.sourceIn), end: cm(clip.sourceOut))
                try ct.insertTimeRange(range, of: vt, at: cm(clip.start))
                if clip.speed != 1 {
                    ct.scaleTimeRange(CMTimeRange(start: cm(clip.start), duration: range.duration), toDuration: cm(clip.duration))
                }
                if natural == nil {
                    ct.preferredTransform = try await vt.load(.preferredTransform)
                    let s = try await vt.load(.naturalSize).applying(ct.preferredTransform)
                    natural = CGSize(width: abs(s.width), height: abs(s.height))
                    let f = try await vt.load(.nominalFrameRate)
                    if f > 0 { fps = Double(f) }
                }
            }
        }
        let size = renderSize ?? natural ?? CGSize(width: 1920, height: 1080)
        if let forcedFPS, forcedFPS > 0 { fps = forcedFPS }
        var vc: AVMutableVideoComposition?
        if !compositor.passthroughVideo {
            let v = AVMutableVideoComposition()
            v.customVideoCompositorClass = TimelineVideoCompositing.self
            v.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
            v.renderSize = size
            v.instructions = [TimelineInstruction(range: CMTimeRange(start: .zero, duration: CMTimeMaximum(cm(p.timeline.duration), comp.duration)),
                                                  trackIDs: Array(map.keys), project: p, trackMap: map, compositor: compositor)]
            vc = v
        }
        return Built(composition: comp, videoComposition: vc, trackMap: map, renderSize: size)
    }

    /// Add a finished soundtrack (e.g. Booth's take, processed) to a composition from `at` on.
    @discardableResult
    static func addAudio(_ url: URL, to comp: AVMutableComposition, at: Double = 0, limit: Double) async throws -> AVMutableCompositionTrack? {
        let a = AVURLAsset(url: url)
        guard let at0 = try await a.loadTracks(withMediaType: .audio).first,
              let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        let dur = try await a.load(.duration)
        try ct.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(dur, cm(limit - at))), of: at0, at: cm(at))
        return ct
    }

    static func cm(_ t: Double) -> CMTime { CMTime(seconds: t, preferredTimescale: 60000) }
}

/// Carries what the custom compositor needs for one stretch of the timeline.
final class TimelineInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let project: Project
    let trackMap: [CMPersistentTrackID: String]
    let compositor: any Compositor

    init(range: CMTimeRange, trackIDs: [CMPersistentTrackID], project: Project, trackMap: [CMPersistentTrackID: String],
         compositor: any Compositor) {
        timeRange = range
        requiredSourceTrackIDs = trackIDs.map { NSNumber(value: $0) }
        self.project = project
        self.trackMap = trackMap
        self.compositor = compositor
    }
}

/// AVFoundation's hook into our compositor: each frame request becomes a FrameRequest of CIImages.
final class TimelineVideoCompositing: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let attrs: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    var sourcePixelBufferAttributes: [String: any Sendable]? { attrs }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { attrs }
    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let ins = request.videoCompositionInstruction as? TimelineInstruction,
              let out = request.renderContext.newPixelBuffer() else {
            request.finish(with: NSError(domain: "Booth", code: 1, userInfo: [NSLocalizedDescriptionKey: "No instruction or buffer"]))
            return
        }
        let t = request.compositionTime.seconds
        let size = request.renderContext.size
        var layers: [FrameLayer] = []
        // Keep timeline track order (bottom to top), not the order AVFoundation lists sources in.
        let byTrack = Dictionary(uniqueKeysWithValues: ins.trackMap.map { ($1, $0) })
        for track in ins.project.timeline.tracks(.video) {
            guard let cid = byTrack[track.id], let buf = request.sourceFrame(byTrackID: cid),
                  let clip = track.clips.first(where: { $0.enabled && $0.contains(t) }) else { continue }
            layers.append(FrameLayer(track: track, clip: clip, image: CIImage(cvPixelBuffer: buf)))
        }
        let img = ins.compositor.renderFrame(FrameRequest(time: t, renderSize: size, layers: layers))
        ciContext.render(img, to: out, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        request.finish(withComposedVideoFrame: out)
    }
}
