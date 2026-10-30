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
    /// The image is a transition between two clips, already fitted to the render size.
    var transitioned = false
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
    /// Annotations and other overlay-track clips drawn over the finished picture (Cutting Room's callouts, blur boxes,
    /// keystrokes). Compositors that know where the cursor is (Stage) pass it on for cursor effects.
    func renderOverlays(_ image: CIImage, project: Project, time: TimelineTime, size: CGSize) -> CIImage
}

extension Compositor {
    func renderOverlays(_ image: CIImage, project: Project, time: TimelineTime, size: CGSize) -> CIImage {
        Overlays.render(over: image, project: project, time: time, size: size, cursor: nil)
    }
}

/// Booth's compositor: the voice track's takes laid in order with short crossfades (a later take covers an earlier
/// one where they overlap), over the picture. The picture is the video untouched, or, for a project that needs
/// rendering (a Stage recording, or an edit with callouts or several picture tracks), `picture`'s rendering of it.
struct VoiceOverCompositor: Compositor {
    var picture: (any Compositor)? = nil
    /// The rendered picture's size (a Stage look's output); nil = the source video's.
    var renderSize: CGSize? = nil
    var passthroughVideo: Bool { picture?.passthroughVideo ?? true }

    func renderAudio(_ project: Project, rate: Double) throws -> AudioBuffer {
        guard let voice = project.timeline.track(role: TrackRole.voice) else {
            return AudioBuffer(samples: [Float](repeating: 0, count: Int(project.videoDuration * rate)), sampleRate: rate)
        }
        return try AudioMixer.render(track: voice, of: project, rate: rate)
    }

    func renderFrame(_ request: FrameRequest) -> CIImage {
        picture?.renderFrame(request) ?? request.layers.last?.image ?? CIImage.black
    }

    func renderOverlays(_ image: CIImage, project: Project, time: TimelineTime, size: CGSize) -> CIImage {
        guard let picture else { return Overlays.render(over: image, project: project, time: time, size: size, cursor: nil) }
        return picture.renderOverlays(image, project: project, time: time, size: size)
    }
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
        var cache: [String: [Float]] = [:]
        // A frozen frame is silent: its sound isn't played (what's under it stays).
        for clip in track.clips where clip.enabled && !clip.isFreeze {
            guard let source = project.timeline.source(clip.source) else { continue }
            let src: [Float]
            if let c = cache[source.id] { src = c } else { src = try load(source, project: project, rate: fs); cache[source.id] = src }
            let a = Int((clip.start * fs).rounded()), b = Int((clip.end * fs).rounded())
            let shift = Int(((clip.start - clip.sourceIn) * fs).rounded())
            let lo = max(0, a - xf), hi = min(out.count, b + xf)
            guard hi > lo else { continue }
            // At another speed, the clip's source (plus the crossfade margins) is time-stretched with its pitch kept;
            // stretched[0] lands at sample a − xf.
            var stretched: [Float] = []
            if clip.speed != 1 {
                let i0 = Int(((clip.sourceIn * fs) - Double(xf) * clip.speed).rounded(.down))
                let i1 = Int(((clip.sourceOut * fs) + Double(xf) * clip.speed).rounded(.up))
                var seg = [Float](repeating: 0, count: max(0, i1 - i0))
                for k in seg.indices where i0 + k >= 0 && i0 + k < src.count { seg[k] = src[i0 + k] }
                stretched = try TimeStretch.stretch(seg, rate: fs, speed: clip.speed)
            }
            for i in lo..<hi {
                let rise = Float(i - (a - xf)) / Float(2 * xf)
                let fall = Float((b + xf) - i) / Float(2 * xf)
                let w = max(0, min(1, min(rise, fall)))
                let s: Float
                if clip.speed == 1 {
                    let j = i - shift
                    s = j >= 0 && j < src.count ? src[j] : 0
                } else {
                    let j = i - (a - xf)
                    s = j >= 0 && j < stretched.count ? stretched[j] : 0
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
        /// Clip id → the composition track that carries it.
        var clipTracks: [String: CMPersistentTrackID] = [:]

        /// The instruction that renders `p` through `compositor` over the whole composition.
        func instruction(_ p: Project, compositor: any Compositor) -> TimelineInstruction {
            TimelineInstruction(range: CMTimeRange(start: .zero, duration: CMTimeMaximum(CompositionBuilder.cm(p.timeline.duration), composition.duration)),
                                trackIDs: Array(trackMap.keys), project: p, trackMap: trackMap, compositor: compositor, clipTracks: clipTracks)
        }
    }

    /// The picture: composition tracks per visible timeline video track (two, alternating, when the track has
    /// transitions), each clip at its place with speed applied and frozen frames held. When the compositor isn't a
    /// passthrough, a video composition renders every frame through it.
    static func build(_ p: Project, compositor: any Compositor, renderSize: CGSize? = nil, fps forcedFPS: Double? = nil) async throws -> Built {
        let comp = AVMutableComposition()
        var map: [CMPersistentTrackID: String] = [:]
        var clipTracks: [String: CMPersistentTrackID] = [:]
        var natural: CGSize?
        var fps: Double = 30
        // Tracks by source id. The assets are kept too: a track is only usable while its asset is alive.
        var assets: [String: AVAssetTrack] = [:]
        var keep: [AVURLAsset] = []
        defer { _ = keep }
        for track in p.timeline.tracks(.video) where track.hidden != true {
            let placements = TransitionPlan.place(track) { p.timeline.source($0) }
            var lanes: [Int: AVMutableCompositionTrack] = [:]
            for pl in placements {
                let clip = pl.clip
                guard let src = p.timeline.source(clip.source), src.kind == .video else { continue }
                let vt: AVAssetTrack
                if let cached = assets[src.id] { vt = cached } else {
                    let asset = AVURLAsset(url: src.url(in: p.dir))
                    guard let t = try await asset.loadTracks(withMediaType: .video).first else { continue }
                    keep.append(asset)
                    assets[src.id] = t
                    vt = t
                }
                if lanes[pl.lane] == nil {
                    guard let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                    map[ct.trackID] = track.id
                    lanes[pl.lane] = ct
                }
                let ct = lanes[pl.lane]!
                clipTracks[clip.id] = ct.trackID
                let at = clip.start - pl.pre, length = clip.duration + pl.pre + pl.post
                let range: CMTimeRange
                if clip.isFreeze {
                    // One frame, held for the clip's length.
                    let f = Double(try await vt.load(.nominalFrameRate))
                    range = CMTimeRange(start: cm(clip.sourceIn), duration: cm(1 / max(f, 24)))
                } else {
                    range = CMTimeRange(start: cm(clip.sourceIn - pl.pre * clip.speed), end: cm(clip.sourceOut + pl.post * clip.speed))
                }
                try ct.insertTimeRange(range, of: vt, at: cm(at))
                if clip.isFreeze || clip.speed != 1 {
                    ct.scaleTimeRange(CMTimeRange(start: cm(at), duration: range.duration), toDuration: cm(length))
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
        var built = Built(composition: comp, videoComposition: nil, trackMap: map, renderSize: size, clipTracks: clipTracks)
        if !compositor.passthroughVideo {
            let v = AVMutableVideoComposition()
            v.customVideoCompositorClass = TimelineVideoCompositing.self
            v.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
            v.renderSize = size
            v.instructions = [built.instruction(p, compositor: compositor)]
            built.videoComposition = v
        }
        return built
    }

    /// Every unmuted audio track's clips as composition audio tracks (speed applied; set the player item's
    /// `audioTimePitchAlgorithm` to keep pitch), for previews that play the sources instead of a rendered mix.
    static func addTimelineAudio(_ p: Project, to comp: AVMutableComposition, roles: Set<String>? = nil) async throws {
        var assets: [String: AVAssetTrack] = [:]
        var keep: [AVURLAsset] = []
        defer { _ = keep }
        for track in p.timeline.tracks(.audio) where !track.isMuted && (roles == nil || roles!.contains(track.role ?? "")) {
            guard let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            for clip in track.clips.sorted(by: { $0.start < $1.start }) where clip.enabled && !clip.isFreeze {
                guard let src = p.timeline.source(clip.source) else { continue }
                let at: AVAssetTrack
                if let c = assets[src.id] { at = c } else {
                    let asset = AVURLAsset(url: src.url(in: p.dir))
                    guard let t = try await asset.loadTracks(withMediaType: .audio).first else { continue }
                    keep.append(asset)
                    assets[src.id] = t
                    at = t
                }
                let range = CMTimeRange(start: cm(clip.sourceIn), end: cm(clip.sourceOut))
                // A later clip on the same track replaces what's under it.
                ct.removeTimeRange(CMTimeRange(start: cm(clip.start), duration: cm(clip.duration)))
                try ct.insertTimeRange(range, of: at, at: cm(clip.start))
                if clip.speed != 1 { ct.scaleTimeRange(CMTimeRange(start: cm(clip.start), duration: range.duration), toDuration: cm(clip.duration)) }
            }
        }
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
    let clipTracks: [String: CMPersistentTrackID]
    /// Each visible video track's clip placements (lanes and transition handles), by timeline track id.
    let placements: [String: [ClipPlacement]]

    init(range: CMTimeRange, trackIDs: [CMPersistentTrackID], project: Project, trackMap: [CMPersistentTrackID: String],
         compositor: any Compositor, clipTracks: [String: CMPersistentTrackID] = [:]) {
        timeRange = range
        requiredSourceTrackIDs = trackIDs.map { NSNumber(value: $0) }
        self.project = project
        self.trackMap = trackMap
        self.compositor = compositor
        self.clipTracks = clipTracks
        var pl: [String: [ClipPlacement]] = [:]
        for t in project.timeline.tracks(.video) where t.hidden != true {
            pl[t.id] = TransitionPlan.place(t) { project.timeline.source($0) }
        }
        placements = pl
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
        let byTrack = Dictionary(ins.trackMap.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        func frame(_ clip: Clip, _ track: Track) -> CIImage? {
            guard let cid = ins.clipTracks[clip.id] ?? byTrack[track.id], let buf = request.sourceFrame(byTrackID: cid) else { return nil }
            return CIImage(cvPixelBuffer: buf)
        }
        for track in ins.project.timeline.tracks(.video) where track.hidden != true {
            if let pl = ins.placements[track.id], let tr = TransitionPlan.active(pl, at: t) {
                // Two clips at once: both fitted to the frame, mixed, and handed on as the dominant clip's layer.
                guard let a = frame(tr.from.clip, track), let b = frame(tr.to.clip, track) else { continue }
                // Mixed at the outgoing frame's own size, so a compositor that frames the picture (Stage) still can.
                let canvas = CGRect(origin: .zero, size: a.extent.size)
                let mixed = tr.transition.render(from: StandardCompositor.fit(a, in: canvas), to: StandardCompositor.fit(b, in: canvas), u: tr.u, size: canvas.size)
                layers.append(FrameLayer(track: track, clip: tr.u < 0.5 ? tr.from.clip : tr.to.clip, image: mixed, transitioned: true))
                continue
            }
            guard let clip = track.clips.last(where: { $0.enabled && $0.contains(t) }), let img = frame(clip, track) else { continue }
            layers.append(FrameLayer(track: track, clip: clip, image: img))
        }
        var img = ins.compositor.renderFrame(FrameRequest(time: t, renderSize: size, layers: layers))
        img = ins.compositor.renderOverlays(img, project: ins.project, time: t, size: size)
        ciContext.render(img, to: out, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        request.finish(withComposedVideoFrame: out)
    }
}
