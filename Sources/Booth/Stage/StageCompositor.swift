import AVFoundation
import CoreImage
import Foundation

// A Stage project on the shared timeline, and the compositor that renders it. The screen is the picture track
// (so Booth can voice the same project), the camera is a second video track, mic and system audio are audio
// tracks, and zoom and layout segments live on effect tracks. The look is the project's "stage" document.

enum StageProject {
    static let modeID = "stage"

    /// Whether a project has a Stage recording to polish.
    static func isStage(_ p: Project) -> Bool { recordingSource(p) != nil }

    /// The recording the picture comes from: the one the picture clip points at, else the newest.
    static func recordingSource(_ p: Project) -> MediaSource? {
        let pic = p.timeline.track(role: TrackRole.picture)?.clips.first?.params?["recording"]?.string
            ?? p.timeline.track(role: StageTrack.screen)?.clips.first?.params?["recording"]?.string
        return p.timeline.source(pic) ?? p.timeline.sources.first { $0.kind == .recording }
    }

    static func recordingURL(_ p: Project) -> URL? { recordingSource(p)?.url(in: p.dir) }

    static func look(_ p: Project) -> StageLook { p.document(modeID, as: StageLook.self) ?? StageLook.presets[0] }

    static func zooms(_ p: Project) -> [ZoomSegment] {
        (p.timeline.track(role: ZoomSegment.trackRole)?.clips ?? []).map(ZoomSegment.init(clip:))
    }

    static func layouts(_ p: Project) -> [LayoutSegment] {
        (p.timeline.track(role: LayoutSegment.trackRole)?.clips ?? []).map(LayoutSegment.init(clip:))
    }

    /// Give a project with a recording what polishing needs: the look, auto zooms, a layout track. A no-op when
    /// they're there already (so a recording made into a project by the recorder is ready to polish).
    @discardableResult
    static func prepare(_ p: inout Project) -> Bool {
        guard isStage(p) else { return false }
        var changed = false
        if p.document(modeID, as: StageLook.self) == nil { try? p.setDocument(modeID, StageLook.presets[0]); changed = true }
        if p.timeline.track(role: ZoomSegment.trackRole) == nil { regenerateZooms(&p); changed = true }
        if p.timeline.track(role: LayoutSegment.trackRole) == nil {
            p.timeline.withTrack(role: LayoutSegment.trackRole, kind: .effect, name: "Layout") { $0.clips = [] }
            changed = true
        }
        if migrate(&p) { changed = true }
        return changed
    }

    /// Bring a project made by an earlier build up to date (a no-op when it already is):
    /// - Zoom and layout segments are in recording time (`Track.sourceClock`). Earlier builds stored them in
    ///   timeline time, which was the same thing because a recording couldn't be cut yet, so only the flag changes.
    /// - A recording's screen, camera, mic and system audio clips are linked, so edits keep them together.
    @discardableResult
    static func migrate(_ p: inout Project) -> Bool {
        var changed = false
        for i in p.timeline.tracks.indices where [ZoomSegment.trackRole, LayoutSegment.trackRole].contains(p.timeline.tracks[i].role ?? "") {
            if p.timeline.tracks[i].clock != Track.sourceClock { p.timeline.tracks[i].clock = Track.sourceClock; changed = true }
        }
        for i in p.timeline.tracks.indices {
            for j in p.timeline.tracks[i].clips.indices where p.timeline.tracks[i].clips[j].link == nil {
                if let rec = p.timeline.tracks[i].clips[j].params?["recording"]?.string {
                    p.timeline.tracks[i].clips[j].link = rec
                    changed = true
                }
            }
        }
        return changed
    }

    /// An unsaved project for a `.boothrec` folder (left where it is), ready to polish. For headless renders.
    static func make(id: String, title: String, recording url: URL, look: StageLook = StageLook.presets[0]) throws -> Project {
        let m = try RecordingFormat.readManifest(url)
        guard m.streams["screen"] != nil else { throw VideoError.noVideoTrack }
        var p = Project(id: id, title: title, scriptPath: nil, videoPath: url.appendingPathComponent(RecordingFormat.Stream.screen.file).path,
                        referencePath: nil, videoDuration: max(m.duration, 0.1), lines: [])
        p.addRecording(url, manifest: m, asPicture: true)
        try p.setDocument(modeID, look)
        prepare(&p)
        return p
    }

    /// A new saved project from a recording (moved into the project, as the recorder does), ready to polish.
    @discardableResult
    static func create(recording url: URL, title: String? = nil) throws -> Project {
        var p = try ProjectStore.create(recording: url, title: title)
        prepare(&p)
        try ProjectStore.save(p)
        return p
    }

    /// Regenerate the auto zooms (keeping manual ones) with the look's settings.
    static func regenerateZooms(_ p: inout Project) {
        guard let url = recordingURL(p), let doc = try? RecordingDocument.load(url) else { return }
        let look = look(p)
        let manual = zooms(p).filter { !$0.id.hasPrefix("auto-") }
        let auto = (look.zoom.auto ? AutoZoom.segments(events: doc.events, duration: doc.duration, level: look.zoom.level,
                                                       includeTyping: look.zoom.includeTyping) : [])
            .filter { a in !manual.contains { $0.start < a.end && a.start < $0.end } }
        let all = (manual + auto).sorted { $0.start < $1.start }
        p.timeline.withTrack(role: ZoomSegment.trackRole, kind: .effect, name: "Zoom") {
            $0.clips = all.map(\.clip)
            $0.clock = Track.sourceClock
        }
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
        let screen = r.layers.first { $0.track.role == TrackRole.picture || $0.track.role == StageTrack.screen }
        let camera = r.layers.first { $0.track.role == StageTrack.camera }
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

    /// Annotations, with the cursor's place on the output so spotlight, magnifier and keystrokes can follow it.
    func renderOverlays(_ image: CIImage, project: Project, time: TimelineTime, size: CGSize) -> CIImage {
        let needsCursor = project.timeline.tracks(.overlay).contains { $0.clips.contains { c in c.contains(time) && (Annotation(clip: c)?.kind.needsRecording ?? false) } }
        var ctx: CursorContext?
        if needsCursor, let t = TimeMap(project.timeline).source(at: time) {
            var p = renderer.cursorPoint(t: t)
            let s = renderer.scene.output
            if let q = p, abs(s.width - size.width) > 0.5 { p = CGPoint(x: q.x * size.width / s.width, y: q.y * size.height / s.height) }
            ctx = CursorContext(position: p, sourceTime: t, recentKeys: Overlays.recentKeys(renderer.scene.doc.events, at: t))
        }
        return Overlays.render(over: image, project: project, time: time, size: size, cursor: ctx)
    }

    func renderAudio(_ project: Project, rate: Double) throws -> AudioBuffer {
        let n = Int(project.timeline.duration * rate)
        var out = [Float](repeating: 0, count: n)
        if let mic = project.timeline.track(role: StageTrack.mic), !mic.isMuted {
            var m = try AudioMixer.render(track: mic, of: project, rate: rate)
            if let name = look.audio.micPreset, let preset = Preset.all.first(where: { $0.name == name }) {
                m = try Processor.run(m, settings: preset.settings.withOutput(lufs: look.audio.micLUFS))
                m = AudioIO.resample(m, to: rate)
            }
            for i in 0..<min(n, m.samples.count) { out[i] += m.samples[i] }
        }
        if let sys = project.timeline.track(role: StageTrack.system), !sys.isMuted {
            let s = try AudioMixer.render(track: sys, of: project, rate: rate).samples
            let g = Float(DSP.dbToGain(look.audio.systemGainDb))
            for i in 0..<min(n, s.count) { out[i] += s[i] * g }
        }
        if look.cursor.clickSound == true { ClickSound.add(to: &out, rate: rate, clicks: renderer.scene.doc.events.clicks, map: TimeMap(project.timeline)) }
        let peak = DSP.peak(out)
        if peak > 0.98 { DSP.applyGain(&out, db: DSP.gainToDb(0.98) - DSP.gainToDb(peak)) }
        return AudioBuffer(samples: out, sampleRate: rate)
    }
}

/// A short, soft mouse click, laid on the soundtrack at each press (through the time map, so cut clicks are gone).
enum ClickSound {
    static func add(to out: inout [Float], rate: Double, clicks: [EventLog.Click], map: TimeMap, gainDb: Double = -16) {
        let n = Int(rate * 0.025)
        var tick = [Float](repeating: 0, count: n)
        var seed: UInt32 = 12345
        for i in 0..<n {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = Float(Int32(bitPattern: seed)) / Float(Int32.max)
            let t = Double(i) / rate
            let env = Float(exp(-t * 320))
            tick[i] = env * (0.55 * noise + 0.45 * Float(sin(2 * .pi * 2300 * t)))
        }
        let g = Float(DSP.dbToGain(gainDb))
        for c in clicks where c.phase == "down" {
            for at in map.timeline(c.t) {
                let a = Int(at * rate)
                for i in 0..<n where a + i >= 0 && a + i < out.count { out[a + i] += tick[i] * g }
            }
        }
    }
}
