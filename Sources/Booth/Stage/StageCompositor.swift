import AVFoundation
import CoreImage
import Foundation

// A Stage project on the shared timeline, and the compositor that renders it. The screen is the picture track
// (so Booth can voice the same project), the camera is a second video track, mic and system audio are audio
// tracks, and zoom and layout segments live on effect tracks. The look is the project's "stage" document.

enum StageProject {
    static let modeID = "stage"
    static let recordingSource = "recording"
    enum Role {
        static let camera = "camera"
        static let mic = "mic"
        static let system = "system"
    }

    /// Whether a project has a Stage recording to polish.
    static func isStage(_ p: Project) -> Bool { p.timeline.source(recordingSource) != nil }

    static func recordingURL(_ p: Project) -> URL? { p.timeline.source(recordingSource)?.url(in: p.dir) }

    static func look(_ p: Project) -> StageLook { p.document(modeID, as: StageLook.self) ?? StageLook.presets[0] }

    static func zooms(_ p: Project) -> [ZoomSegment] {
        (p.timeline.track(role: ZoomSegment.trackRole)?.clips ?? []).map(ZoomSegment.init(clip:))
    }

    static func layouts(_ p: Project) -> [LayoutSegment] {
        (p.timeline.track(role: LayoutSegment.trackRole)?.clips ?? []).map(LayoutSegment.init(clip:))
    }

    /// A project for a `.boothrec` folder: picture, camera, mic and system tracks placed on the recording clock,
    /// auto-zoom segments generated, and the default look. Not saved; `create` saves it.
    static func make(id: String, title: String, recording url: URL, look: StageLook = StageLook.presets[0]) throws -> Project {
        let doc = try RecordingDocument.load(url)
        guard let screen = doc.screenURL else { throw VideoError.noVideoTrack }
        let dur = doc.duration
        var p = Project(id: id, title: title, scriptPath: nil, videoPath: screen.path, referencePath: nil,
                        videoDuration: dur, lines: [])
        p.timeline.upsert(MediaSource(id: recordingSource, kind: .recording, path: url.path, duration: dur,
                                      width: Int(doc.size.width), height: Int(doc.size.height),
                                      frameRate: doc.manifest.streams["screen"]?.fps))
        // Streams that started before or after the first screen frame are shifted onto the recording clock.
        func place(_ stream: String, kind: Track.Kind, role: String, name: String, sourceKind: MediaSource.Kind) {
            guard let f = doc.file(stream) else { return }
            let start = doc.manifest.start(of: stream)
            let len = (try? Blocking.run { try await AVURLAsset(url: f).load(.duration).seconds }) ?? dur
            let a = max(0, start), b = min(dur, start + (len.isFinite ? len : dur))
            guard b > a else { return }
            p.timeline.upsert(MediaSource(id: stream, kind: sourceKind, path: f.path, duration: len))
            p.timeline.withTrack(role: role, kind: kind, name: name) {
                $0.clips = [Clip(id: stream, source: stream, sourceIn: a - start, start: a, end: b)]
            }
        }
        place("camera", kind: .video, role: Role.camera, name: "Camera", sourceKind: .video)
        place("mic", kind: .audio, role: Role.mic, name: "Mic", sourceKind: .audio)
        place("system", kind: .audio, role: Role.system, name: "System audio", sourceKind: .audio)
        let zooms = look.zoom.auto
            ? AutoZoom.segments(events: doc.events, duration: dur, level: look.zoom.level, includeTyping: look.zoom.includeTyping) : []
        p.timeline.withTrack(role: ZoomSegment.trackRole, kind: .effect, name: "Zoom") { $0.clips = zooms.map(\.clip) }
        p.timeline.withTrack(role: LayoutSegment.trackRole, kind: .effect, name: "Layout") { $0.clips = [] }
        try p.setDocument(modeID, look)
        return p
    }

    /// Make and save a project for a recording.
    @discardableResult
    static func create(recording url: URL, title: String? = nil) throws -> Project {
        let stem = url.deletingPathExtension().lastPathComponent
        let p = try make(id: ProjectStore.uniqueID(ProjectStore.slug(title ?? "recording-\(stem)")),
                         title: title ?? "Recording \(stem)", recording: url)
        try ProjectStore.save(p)
        return p
    }

    /// Regenerate the auto zooms (keeping manual ones) with the look's settings.
    static func regenerateZooms(_ p: inout Project) {
        guard let url = recordingURL(p), let doc = try? RecordingDocument.load(url) else { return }
        let look = look(p)
        let manual = zooms(p).filter { !$0.id.hasPrefix("auto-") }
        let auto = AutoZoom.segments(events: doc.events, duration: doc.duration, level: look.zoom.level,
                                     includeTyping: look.zoom.includeTyping)
            .filter { a in !manual.contains { $0.start < a.end && a.start < $0.end } }
        let all = (manual + auto).sorted { $0.start < $1.start }
        p.timeline.withTrack(role: ZoomSegment.trackRole, kind: .effect, name: "Zoom") { $0.clips = all.map(\.clip) }
    }
}

/// Renders a Stage project: everything in StageRenderer, plus the mic (cleaned with the look's voice preset) mixed
/// with system audio.
struct StageCompositor: Compositor {
    let renderer: StageRenderer
    let look: StageLook
    var passthroughVideo: Bool { false }

    init(project p: Project, renderer: StageRenderer) {
        self.renderer = renderer
        look = renderer.look
    }

    /// Build the scene for a project. `output` overrides the look's size (e.g. a small preview).
    static func make(_ p: Project, look: StageLook? = nil, output: CGSize? = nil, blurTaps: Int = 10) throws -> StageCompositor {
        guard let url = StageProject.recordingURL(p) else { throw VideoError.noVideoTrack }
        let doc = try RecordingDocument.load(url)
        let l = look ?? StageProject.look(p)
        let scene = StageScene(doc: doc, look: l, zooms: StageProject.zooms(p), layouts: StageProject.layouts(p), output: output)
        return StageCompositor(project: p, renderer: StageRenderer(scene: scene, blurTaps: blurTaps))
    }

    var outputSize: CGSize { renderer.scene.output }

    func renderFrame(_ r: FrameRequest) -> CIImage {
        let screen = r.layers.first { $0.track.role == TrackRole.picture }
        let camera = r.layers.first { $0.track.role == StageProject.Role.camera }
        // Recording time: the screen clip's source time (equal to timeline time until the recording is cut).
        let t = screen.map { $0.clip.sourceTime(r.time) } ?? r.time
        var img = renderer.render(t: t, screen: screen?.image, camera: camera?.image)
        // The compositor can be asked for a different size than the scene was built for (preview scaling).
        let s = renderer.scene.output
        if abs(s.width - r.renderSize.width) > 0.5 || abs(s.height - r.renderSize.height) > 0.5 {
            img = img.transformed(by: CGAffineTransform(scaleX: r.renderSize.width / s.width, y: r.renderSize.height / s.height))
        }
        return img
    }

    func renderAudio(_ project: Project, rate: Double) throws -> AudioBuffer {
        let n = Int(project.timeline.duration * rate)
        var out = [Float](repeating: 0, count: n)
        if let mic = project.timeline.track(role: StageProject.Role.mic), !mic.isMuted {
            var m = try AudioMixer.render(track: mic, of: project, rate: rate)
            if let name = look.audio.micPreset, let preset = Preset.all.first(where: { $0.name == name }) {
                m = try Processor.run(m, settings: preset.settings.withOutput(lufs: look.audio.micLUFS))
                m = AudioIO.resample(m, to: rate)
            }
            for i in 0..<min(n, m.samples.count) { out[i] += m.samples[i] }
        }
        if let sys = project.timeline.track(role: StageProject.Role.system), !sys.isMuted {
            let s = try AudioMixer.render(track: sys, of: project, rate: rate).samples
            let g = Float(DSP.dbToGain(look.audio.systemGainDb))
            for i in 0..<min(n, s.count) { out[i] += s[i] * g }
        }
        let peak = DSP.peak(out)
        if peak > 0.98 { DSP.applyGain(&out, db: DSP.gainToDb(0.98) - DSP.gainToDb(peak)) }
        return AudioBuffer(samples: out, sampleRate: rate)
    }
}
