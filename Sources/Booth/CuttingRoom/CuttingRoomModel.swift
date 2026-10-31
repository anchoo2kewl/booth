import AppKit
import AVFoundation
import Combine
import SwiftUI

// Cutting Room's state: the preview player (built from the timeline through the project's compositor), the
// selection, in/out points, the timeline's zoom, and every edit command. Edits go through AppState.updateTimeline,
// so each is one undo step; the preview rebuilds whenever the timeline changes, from any source (an edit here,
// undo, Booth, MCP).

@MainActor
final class CuttingRoomModel: ObservableObject {
    /// The app; nil for a standalone model over one project (headless snapshots).
    let state: AppState?
    private var standalone: Project?
    let player = AVPlayer()
    @Published var time: Double = 0
    @Published var playing = false
    /// Selected clip ids (timeline clips, annotations, zoom/layout segments).
    @Published var selection: Set<String> = []
    @Published var inPoint: Double?
    @Published var outPoint: Double?
    /// Timeline scale, points per second.
    @Published var pxPerSecond: Double = 80
    /// When set, the next click on the preview sets this (a zoom's target, an annotation's place).
    @Published var pickingPoint: PointPick?
    @Published var exporting: Double?
    /// Ripple when trimming and deleting by default (Option flips it while dragging).
    @Published var rippleTrim = false

    enum PointPick: Equatable { case zoomTarget(String), annotation(String) }

    private var built: CompositionBuilder.Built?
    private var builtTimeline: Timeline?
    private var builtProjectID: String?
    private var observer: Any?
    private var rebuildTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var shuttle = 0.0

    /// A model over one project with no app around it, for rendering the views headless.
    init(project: Project) {
        state = nil
        standalone = project
    }

    init(state: AppState) {
        self.state = state
        CuttingRoomCommands.current = self
        Playheads.register(self, mode: "cuttingRoom")
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                if t.seconds.isFinite { self.time = t.seconds }
                self.playing = self.player.rate != 0
                if self.playing, let out = self.outPoint, let i = self.inPoint, out > i, self.time >= out { self.player.pause() }
            }
        }
        state.$project
            .receive(on: RunLoop.main)
            .sink { [weak self] p in
                MainActor.assumeIsolated { self?.projectChanged(p) }
            }
            .store(in: &cancellables)
    }

    var project: Project? { state?.project ?? standalone }
    var timeline: Timeline? { project?.timeline }
    var duration: Double { timeline?.duration ?? 0 }
    var isStage: Bool { project.map(StageProject.isStage) ?? false }
    var timeMap: TimeMap { timeline.map { TimeMap($0) } ?? TimeMap(track: nil) }

    // MARK: Preview

    private func projectChanged(_ p: Project?) {
        guard let p else { player.replaceCurrentItem(with: nil); built = nil; builtTimeline = nil; builtProjectID = nil; return }
        if p.id != builtProjectID {
            selection = []; inPoint = nil; outPoint = nil
            var q = p
            if StageProject.migrate(&q), let state { state.project = q; state.persist(); return }
        }
        guard p.id != builtProjectID || p.timeline != builtTimeline else { return }
        if p.id == builtProjectID, let old = builtTimeline, Self.samePlayback(old, p.timeline) { refreshPicture(p); return }
        scheduleRebuild()
    }

    /// The composition only depends on the video and audio tracks, the sources and the length; when those are
    /// unchanged (an annotation, zoom or layout edit) the picture re-renders without rebuilding the player item.
    static func samePlayback(_ a: Timeline, _ b: Timeline) -> Bool {
        a.duration == b.duration && a.sources == b.sources
            && a.tracks.filter { $0.kind == .video || $0.kind == .audio } == b.tracks.filter { $0.kind == .video || $0.kind == .audio }
    }

    private func refreshPicture(_ p: Project) {
        guard let b = built, let item = player.currentItem, let old = b.videoComposition,
              let comp = try? compositor(for: p, preview: true) else { scheduleRebuild(); return }
        if let sc = comp as? StageCompositor, sc.outputSize != old.renderSize { scheduleRebuild(); return }
        let v = old.mutableCopy() as! AVMutableVideoComposition
        v.instructions = [b.instruction(p, compositor: comp)]
        item.videoComposition = v
        builtTimeline = p.timeline
        if !playing { player.seek(to: CompositionBuilder.cm(time), toleranceBefore: .zero, toleranceAfter: .zero) }
    }

    /// The compositor for the open project: Stage's for a recording, the standard one otherwise.
    func compositor(for p: Project, preview: Bool) throws -> any Compositor {
        if StageProject.isStage(p) {
            if preview {
                let look = StageProject.look(p)
                var small = look
                small.outputHeight = min(look.outputHeight, 720)
                let src = CGSize(width: StageProject.recordingSource(p)?.width ?? 1920, height: StageProject.recordingSource(p)?.height ?? 1080)
                return try StageCompositor.make(p, look: look, output: small.outputSize(screen: src), blurTaps: 4)
            }
            return try StageCompositor.make(p)
        }
        return StandardCompositor()
    }

    func scheduleRebuild() {
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.rebuild()
        }
    }

    private func rebuild() async {
        guard let p = project else { return }
        do {
            let comp = try compositor(for: p, preview: true)
            let size = (comp as? StageCompositor)?.outputSize ?? previewSize(p)
            let b = try await CompositionBuilder.build(p, compositor: comp, renderSize: size, fps: 30)
            try await CompositionBuilder.addTimelineAudio(p, to: b.composition)
            guard p.timeline == project?.timeline else { return }        // superseded while building
            let item = AVPlayerItem(asset: b.composition)
            item.videoComposition = b.videoComposition
            item.audioTimePitchAlgorithm = .spectral
            let t = min(time, max(0, p.timeline.duration - 0.01))
            let wasPlaying = playing
            built = b
            builtTimeline = p.timeline
            builtProjectID = p.id
            player.replaceCurrentItem(with: item)
            await player.seek(to: CompositionBuilder.cm(t), toleranceBefore: .zero, toleranceAfter: .zero)
            if wasPlaying { player.play() }
        } catch {
            state?.message = "Preview: \(error.localizedDescription)"
        }
    }

    /// A plain project previews at its picture's size, capped at 720p.
    private func previewSize(_ p: Project) -> CGSize {
        let src = p.timeline.tracks(.video).lazy.flatMap(\.clips).compactMap { p.timeline.source($0.source) }
            .first { $0.width != nil && $0.height != nil }
        let w = Double(src?.width ?? 1920), h = Double(src?.height ?? 1080)
        let s = min(1, 720 / h)
        return CGSize(width: (w * s / 2).rounded() * 2, height: (h * s / 2).rounded() * 2)
    }

    var renderSize: CGSize { built?.renderSize ?? CGSize(width: 1920, height: 1080) }

    // MARK: Transport

    func togglePlay() {
        shuttle = 0
        if player.rate != 0 { player.pause(); return }
        if let i = inPoint, let o = outPoint, o > i, time < i || time >= o - 0.02 { seek(i) }
        else if time >= duration - 0.05 { seek(0) }
        player.play()
    }

    func seek(_ t: Double) {
        time = max(0, min(duration, t))
        player.seek(to: CompositionBuilder.cm(time), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func step(frames n: Int) { player.pause(); seek(time + Double(n) / 30) }

    /// J/K/L: L plays forward, faster each press; J backward (or steps back when reverse play isn't possible); K stops.
    func shuttle(_ key: Character) {
        switch key {
        case "k": shuttle = 0; player.pause()
        case "l": shuttle = shuttle <= 0 ? 1 : min(shuttle * 2, 8); player.rate = Float(shuttle)
        case "j":
            if player.currentItem?.canPlayReverse == true {
                shuttle = shuttle >= 0 ? -1 : max(shuttle * 2, -8); player.rate = Float(shuttle)
            } else {
                player.pause(); seek(time - 1)
            }
        default: break
        }
    }

    // MARK: Selection

    func clip(_ id: String) -> (track: Track, clip: Clip)? {
        guard let tl = timeline, let r = TimelineEdit.find(tl, id) else { return nil }
        return (tl.tracks[r.track], tl.tracks[r.track].clips[r.clip])
    }

    var selectedClip: (track: Track, clip: Clip)? { selection.count == 1 ? clip(selection.first!) : nil }

    func select(_ id: String, extend: Bool) {
        if extend { if selection.contains(id) { selection.remove(id) } else { selection.insert(id) } } else { selection = [id] }
    }

    // MARK: Edits

    func edit(_ name: String, coalescing: Bool = false, _ f: (inout Timeline) -> Void) {
        state?.updateTimeline(name, coalescing: coalescing, f)
    }

    /// Timeline-clock clips in the selection (segments on the recording clock are edited separately).
    private var selectedTimelineClips: [String] {
        selection.filter { id in clip(id).map { !$0.track.onSourceClock } ?? false }.sorted()
    }

    func splitAtPlayhead() {
        let t = time
        let ids = selectedTimelineClips
        edit("Split") { TimelineEdit.split(&$0, at: t, only: ids.isEmpty ? nil : ids) }
    }

    func deleteSelection(ripple: Bool) {
        let ids = selectedTimelineClips
        let segs = selection.filter { id in clip(id)?.track.onSourceClock ?? false }
        guard !ids.isEmpty || !segs.isEmpty else {
            if let i = inPoint, let o = outPoint, o > i { deleteInOut(ripple: ripple) }
            return
        }
        edit(ripple ? "Ripple Delete" : "Delete") { tl in
            if !ids.isEmpty { TimelineEdit.delete(&tl, ids, ripple: ripple) }
            for i in tl.tracks.indices where tl.tracks[i].onSourceClock { tl.tracks[i].clips.removeAll { segs.contains($0.id) } }
        }
        selection = []
    }

    /// Take the in–out range out of every unlocked track.
    func deleteInOut(ripple: Bool) {
        guard let i = inPoint, let o = outPoint, o > i, let tl = timeline else { return }
        let tracks = Set(tl.tracks.indices.filter { !tl.tracks[$0].isLocked && !tl.tracks[$0].onSourceClock })
        edit(ripple ? "Ripple Delete Range" : "Delete Range") { TimelineEdit.removeRange(&$0, i, o, tracks: tracks, ripple: ripple) }
        outPoint = nil
        if ripple { seek(i) }
    }

    func closeGaps() {
        guard let tl = timeline else { return }
        let i = selectedClip.flatMap { s in tl.tracks.firstIndex { $0.id == s.track.id } }
            ?? tl.tracks.firstIndex { $0.role == TrackRole.picture } ?? 0
        edit("Close Gaps") { TimelineEdit.closeGaps(&$0, track: i) }
    }

    func setSpeed(_ s: Double) {
        guard let c = selectedClip, !c.track.onSourceClock else { return }
        edit("Speed \(String(format: "%g", s))×") { TimelineEdit.setSpeed(&$0, c.clip.id, s) }
    }

    func freezeAtPlayhead(seconds: Double = 2) {
        guard let tl = timeline else { return }
        let t = time
        let target = selectedClip.map(\.clip.id)
            ?? tl.tracks(.video).first { $0.role == TrackRole.picture }?.clips.first { $0.contains(t) }?.id
        guard let id = target else { return }
        edit("Freeze Frame") { TimelineEdit.freeze(&$0, id, at: t, duration: seconds) }
    }

    func extendFrame(seconds: Double = 2) {
        guard let c = selectedClip else { return }
        edit("Extend Frame") { TimelineEdit.extendFrame(&$0, c.clip.id, by: seconds) }
    }

    func toggleEnabled() {
        let ids = Array(selection)
        guard let first = ids.first.flatMap(clip) else { return }
        let on = !first.clip.enabled
        edit(on ? "Enable" : "Disable") { tl in
            TimelineEdit.setEnabled(&tl, ids, on)
            for i in tl.tracks.indices where tl.tracks[i].onSourceClock {
                for j in tl.tracks[i].clips.indices where ids.contains(tl.tracks[i].clips[j].id) { tl.tracks[i].clips[j].enabled = on }
            }
        }
    }

    func separateAudio() {
        guard let c = selectedClip else { return }
        edit("Separate Audio") { TimelineEdit.separateAudio(&$0, c.clip.id) }
    }

    func addMarker() {
        let t = time
        edit("Add Marker") { TimelineEdit.addMarker(&$0, at: t) }
    }

    func toggleMagnetic() {
        edit("Magnetic Timeline") { tl in
            tl.magnetic = tl.magnetic == true ? nil : true
            TimelineEdit.finish(&tl)
        }
    }

    func setTrack(_ id: String, _ f: @escaping (inout Track) -> Void) {
        edit("Track") { tl in if let i = tl.tracks.firstIndex(where: { $0.id == id }) { f(&tl.tracks[i]) } }
    }

    func setTransition(_ t: Transition?, on clipID: String) {
        edit(t == nil ? "Remove Transition" : "Transition") { tl in
            guard let r = TimelineEdit.find(tl, clipID) else { return }
            Transition.set(t, on: &tl.tracks[r.track].clips[r.clip])
        }
    }

    /// Change one clip in place (annotations, segments, labels) as one undo step.
    func updateClip(_ id: String, _ name: String, coalescing: Bool = false, _ f: @escaping (inout Clip) -> Void) {
        edit(name, coalescing: coalescing) { tl in
            guard let r = TimelineEdit.find(tl, id) else { return }
            f(&tl.tracks[r.track].clips[r.clip])
        }
    }

    // MARK: Moving and trimming from the timeline

    /// Move a timeline clip (and its links) to start at `newStart`, snapped to edges, markers and the playhead.
    func moveClip(_ id: String, to newStart: Double, toTrack: String? = nil, snapTolerance: Double) {
        guard let c = clip(id) else { return }
        if c.track.onSourceClock { moveSegment(id, to: newStart); return }
        guard let tl = timeline else { return }
        let ids = TimelineEdit.groupIDs(tl, [id])
        let targets = TimelineEdit.snapTargets(tl, excluding: ids, playhead: time)
        var s = TimelineEdit.snap(newStart, targets: targets, tolerance: snapTolerance)
        // Snap the clip's end too, when that's closer.
        let e = TimelineEdit.snap(newStart + c.clip.duration, targets: targets, tolerance: snapTolerance)
        if abs(e - (newStart + c.clip.duration)) < abs(s - newStart) { s = e - c.clip.duration }
        let d = s - c.clip.start
        guard abs(d) > 1e-6 || toTrack != nil else { return }
        edit("Move") { TimelineEdit.move(&$0, [id], by: d, toTrack: toTrack) }
    }

    func trimClip(_ id: String, edge: TimelineEdit.Edge, to t: Double, ripple: Bool, snapTolerance: Double) {
        guard let c = clip(id) else { return }
        if c.track.onSourceClock { trimSegment(id, edge: edge, to: t); return }
        guard let tl = timeline else { return }
        let targets = TimelineEdit.snapTargets(tl, excluding: TimelineEdit.groupIDs(tl, [id]), playhead: time)
        let s = TimelineEdit.snap(t, targets: targets, tolerance: snapTolerance)
        edit(ripple ? "Ripple Trim" : "Trim") { TimelineEdit.trim(&$0, id, edge: edge, to: s, ripple: ripple) }
    }

    // Segments on the recording clock: moved and trimmed in recording time, through the time map.

    func moveSegment(_ id: String, to timelineStart: Double) {
        guard let c = clip(id) else { return }
        let s = timeMap.nearestSource(at: timelineStart)
        let len = c.clip.duration
        updateClip(id, "Move Segment") { $0.start = max(0, s); $0.end = max(0, s) + len }
    }

    func trimSegment(_ id: String, edge: TimelineEdit.Edge, to t: Double) {
        let s = timeMap.nearestSource(at: t)
        updateClip(id, "Trim Segment") { c in
            if edge == .start { c.start = min(s, c.end - ZoomSegment.minimumLength) } else { c.end = max(s, c.start + ZoomSegment.minimumLength) }
        }
    }

    // MARK: Adding things

    func addAnnotation(_ kind: Annotation.Kind) {
        let t = time
        let len: Double = kind.needsRecording ? max(2, min(6, duration - t)) : 3
        let frame: Rect
        switch kind {
        case .text: frame = Rect(x: 0.3, y: 0.08, w: 0.4, h: 0.1)
        case .arrow: frame = Rect(x: 0.35, y: 0.35, w: 0.15, h: 0.15)
        case .keystrokes: frame = Rect(x: 0.5, y: 0.88, w: 0, h: 0)
        case .spotlight, .magnifier: frame = Rect(x: 0, y: 0, w: 0, h: 0)
        default: frame = Rect(x: 0.35, y: 0.35, w: 0.3, h: 0.2)
        }
        let a = Annotation(kind: kind, frame: frame, text: kind == .text ? "Your text" : nil)
        var c = a.clip(start: t, end: min(max(duration, t + len), t + len))
        if c.end <= c.start { c.end = c.start + len }
        let id = c.id
        edit("Add \(kind.title)") { tl in
            // The first annotation track with room at this time; another one when they're all busy.
            let role = Overlays.freeTrackRole(tl, start: c.start, end: c.end)
            let n = role == Overlays.trackRole ? "Annotations" : "Annotations \(role.split(separator: "-").last ?? "")"
            tl.withTrack(role: role, kind: .overlay, name: n) { $0.clips.append(c); $0.clips.sort { $0.start < $1.start } }
        }
        selection = [id]
    }

    func addZoomAtPlayhead() {
        guard isStage, let p = project else { return }
        let s = timeMap.nearestSource(at: time)
        let level = StageProject.look(p).zoom.level
        let rec = StageProject.recordingSource(p)?.duration ?? duration
        let z = ZoomSegment(id: "manual-\(UUID().uuidString.prefix(8))", start: max(0, s - 0.3), end: min(rec, s + 3), level: level, mode: .manual)
        edit("Add Zoom") { tl in
            tl.withTrack(role: ZoomSegment.trackRole, kind: .effect, name: "Zoom") {
                $0.clock = Track.sourceClock
                $0.clips.append(z.clip)
                $0.clips.sort { $0.start < $1.start }
            }
        }
        selection = [z.id]
    }

    func addLayoutAtPlayhead(_ layout: LayoutSegment.Layout) {
        guard isStage, let p = project else { return }
        let s = timeMap.nearestSource(at: time)
        let rec = StageProject.recordingSource(p)?.duration ?? duration
        let l = LayoutSegment(start: s, end: min(rec, s + 4), layout: layout)
        edit("Add Layout") { tl in
            tl.withTrack(role: LayoutSegment.trackRole, kind: .effect, name: "Layout") {
                $0.clock = Track.sourceClock
                $0.clips.append(l.clip)
                $0.clips.sort { $0.start < $1.start }
            }
        }
        selection = [l.id]
    }

    /// A click on the preview, in 0…1 of the frame (top-left origin), while picking a point.
    func pickedPoint(_ p: CGPoint) {
        guard let pick = pickingPoint else { return }
        pickingPoint = nil
        switch pick {
        case let .zoomTarget(id):
            updateClip(id, "Zoom Target") { c in
                var z = ZoomSegment(clip: c)
                z.mode = .manual
                z.target = p
                c = z.clip
            }
        case let .annotation(id):
            updateClip(id, "Place Annotation") { c in
                guard var a = Annotation(clip: c) else { return }
                let local = max(0, self.time - c.start)
                var f = a.frame.value(at: local)
                if a.kind == .arrow { f.x = p.x - f.w; f.y = p.y - f.h } else { f.x = p.x - f.w / 2; f.y = p.y - f.h / 2 }
                if a.frame.isAnimated { a.frame.set(f, at: local) } else { a.frame = Param(f) }
                Annotation.set(a, on: &c)
            }
        }
    }

    // MARK: Export (the shared export sheet and hand-off; see Core/ExportEncoder.swift, FinishViews.swift)

    /// What Cutting Room hands the exporter: the edit rendered by its compositor (Stage's look for Stage projects),
    /// with the project's captions and finishing.
    func exportJob() throws -> ExportJob {
        guard let p = project else { throw ExportError.noPicture }
        let comp = try compositor(for: p, preview: false)
        let s = FinishSettings.of(p)
        return ExportJob(project: p, compositor: comp, naturalSize: (comp as? StageCompositor)?.outputSize,
                         naturalFPS: StageProject.isStage(p) ? StageProject.look(p).fps : nil,
                         captions: Captions.read(p.timeline), captionStyle: s.captionStyle)
    }

    func exportModel() -> ExportModel? {
        guard let state else { return nil }
        return ExportModel(state: state, formats: [.h264, .hevc, .prores422, .prores422HQ, .gif, .m4a, .wav, .mp3]) { [weak self] _ in
            guard let self else { throw ExportError.noPicture }
            return try self.exportJob()
        }
    }

    /// Export the edit and open it in Booth as a new project to voice, with lines drafted from what was said.
    func sendToBooth() {
        guard let state else { return }
        let job: ExportJob
        do { job = try exportJob() } catch { state.message = error.localizedDescription; return }
        exporting = 0
        Task {
            do {
                try await Handoff.sendToBooth(job, state: state) { f in Task { @MainActor in self.exporting = f } }
                exporting = nil
                state.switchMode("booth")
            } catch {
                exporting = nil
                state.message = error.localizedDescription
            }
        }
    }

    // MARK: Transcript (edit by text)

    @Published var transcribing = false
    let transcriptEdit = TranscriptEditModel()

    var transcript: Transcript? { project.flatMap(Transcript.of) }

    /// Transcript words still in the edit, on the picture's source clock (what the editor shows and cuts).
    var editableWords: [TimedWord] {
        guard let tl = timeline else { return [] }
        let map = TimeMap(tl)
        return (transcript?.words ?? []).filter { !map.timeline($0.s).isEmpty }
    }

    /// Words on the timeline, for captions.
    var timelineWords: [TimedWord]? { project.flatMap { p in transcript?.timelineWords(p.timeline) } }

    /// Transcribe what's said: a Stage recording's mic (else system audio), or the picture's own sound. Words are
    /// kept on the picture's source clock, so they survive every cut.
    func transcribe() {
        guard let state, let p = project else { return }
        guard TranscriptionService.isAvailable else { state.message = "Transcription needs whisper: run scripts/install-models.sh"; return }
        let recording = StageProject.recordingURL(p)
        let picture = Transcript.pictureSourceURL(p)
        transcribing = true
        Task {
            do {
                let words: [TimedWord]
                if let recording {
                    words = try await Task.detached { try await Transcript.transcribe(recording: recording) }.value
                } else if let picture {
                    words = try await Task.detached { try await Transcript.transcribe(media: picture) }.value
                } else {
                    throw LineImport.ImportError.noSpeech
                }
                transcribing = false
                guard var q = state.project, q.id == p.id else { return }
                Transcript.save(Transcript(words: words), to: &q)
                state.project = q
                state.persist()
                state.message = "\(words.count) words"
            } catch {
                transcribing = false
                state.message = "Transcribe: \(error.localizedDescription)"
            }
        }
    }

    /// Remove source-clock `cuts` (words, fillers, pauses) from the edit as one undoable ripple delete. Linked
    /// streams cut together; zooms and layouts follow the picture.
    func applyTranscriptCuts(_ cuts: [CutRange]) {
        guard let state, !cuts.isEmpty else { return }
        state.updateTimeline("Cut \(cuts.count) from transcript") { Self.cutTranscript(&$0, cuts) }
        transcriptEdit.clear()
    }

    /// The timeline edit behind `applyTranscriptCuts`: source-clock ranges of the picture, ripple-deleted from the
    /// edit through the shared edit model.
    nonisolated static func cutTranscript(_ tl: inout Timeline, _ cuts: [CutRange]) {
        let role = tl.track(role: TrackRole.picture) != nil ? TrackRole.picture : StageTrack.screen
        tl.rippleDelete(tl.timelineRanges(for: cuts, through: role))
    }

    /// Where a source-clock time plays in the edit (or where the next kept part starts).
    func timelineTime(source s: Double) -> Double {
        guard let tl = timeline else { return s }
        let map = TimeMap(tl)
        return map.timeline(s).first ?? map.pieces.first { $0.sourceIn > s }?.start ?? tl.duration
    }

    // MARK: Keys

    /// Keys while the timeline has focus. Returns false for keys it doesn't use.
    func handleKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = e.charactersIgnoringModifiers?.lowercased() ?? ""
        switch (e.keyCode, chars) {
        case (51, _), (117, _):                                   // ⌫ / ⌦
            deleteSelection(ripple: mods.contains(.shift)); return true
        case (49, _): togglePlay(); return true                   // space
        case (123, _): step(frames: mods.contains(.shift) ? -30 : -1); return true
        case (124, _): step(frames: mods.contains(.shift) ? 30 : 1); return true
        default: break
        }
        guard mods.subtracting([.shift, .capsLock, .numericPad, .function]).isEmpty else { return false }
        switch chars {
        case "s": splitAtPlayhead()
        case "j", "k", "l": shuttle(Character(chars))
        case "i": inPoint = time; if let o = outPoint, o <= time { outPoint = nil }
        case "o": outPoint = time; if let i = inPoint, i >= time { inPoint = nil }
        case "m": addMarker()
        case "x": inPoint = nil; outPoint = nil
        case "=", "+": pxPerSecond = min(800, pxPerSecond * 1.25)
        case "-": pxPerSecond = max(4, pxPerSecond / 1.25)
        default: return false
        }
        return true
    }
}
