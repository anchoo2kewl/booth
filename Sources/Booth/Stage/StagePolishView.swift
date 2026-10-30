import AppKit
import AVFoundation
import AVKit
import SwiftUI

// Stage's Polish view: the recording previewed exactly as it will export (same compositor), a strip showing the
// zoom and layout segments, and an inspector with every look setting. Edits land in the project (the look in
// documents["stage"], segments on their tracks) and the preview re-renders in place.

/// What Stage mode shows: the recorder, and for a project with a recording the Polish view, with a switch between.
struct StagePolishHost<Recorder: View>: View {
    @ObservedObject var state: AppState
    let recorder: Recorder
    @StateObject private var showRecorder = LocalState(false)

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Stage", selection: $showRecorder.value) {
                    Text("Record").tag(true)
                    Text("Polish").tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!hasRecording)
                Spacer()
                Button("Open a Recording…") { StagePolish.openRecordingPanel(state) }
                Button("Sample Recording") { StagePolish.openSample(state) }
                    .help("A made-up screen recording with clicks and typing, to try the polish on")
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            if let p = state.project, StageProject.isStage(p), !showRecorder.value {
                StagePolishView(state: state, projectID: p.id).id(p.id)
            } else {
                recorder
            }
        }
        .onAppear { prepare() }
        .onChange(of: state.project?.id) { _, _ in prepare() }
        .onChange(of: state.project?.timeline.sources.filter { $0.kind == .recording }.count) { _, _ in prepare() }
    }

    private var hasRecording: Bool { state.project.map(StageProject.isStage) ?? false }

    /// A recording that just landed in the project (from the recorder) gets its look, zooms and layout track.
    private func prepare() {
        guard var p = state.project, StageProject.prepare(&p) else {
            if !hasRecording { showRecorder.value = true }
            return
        }
        state.project = p
        state.persist()
        showRecorder.value = false
    }
}

@MainActor
enum StagePolish {
    static func openRecordingPanel(_ state: AppState) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = MediaLibrary.recordings
        panel.message = "Choose a .boothrec recording folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url, state)
    }

    static func open(_ url: URL, _ state: AppState) {
        do {
            let p = try StageProject.create(recording: url)
            state.refreshProjects()
            state.openProject(p.id)
        } catch {
            state.message = error.localizedDescription
        }
    }

    /// A synthetic recording (a fake desktop with scripted cursor, clicks and typing) to try the polish on.
    static func openSample(_ state: AppState) {
        state.busy = "Making a sample recording…"
        let url = ProjectStore.recordingsFolder(for: nil)
            .appendingPathComponent("sample-\(RecordingFormat.newID()).\(RecordingFormat.bundleExtension)")
        Task.detached {
            do {
                try TestRecording.make(at: url)
                await MainActor.run { state.busy = nil; open(url, state) }
            } catch {
                await MainActor.run { state.busy = nil; state.message = error.localizedDescription }
            }
        }
    }
}

// MARK: - Model

@MainActor
final class StagePolishModel: ObservableObject {
    let state: AppState
    let projectID: String
    let player = AVPlayer()
    @Published var look: StageLook
    @Published var time: Double = 0
    @Published var playing = false
    @Published var exporting: Double?
    @Published var selectedZoom: String?
    @Published var transcribing = false
    let transcriptEdit = TranscriptEditModel()
    private var item: AVPlayerItem?
    private var built: CompositionBuilder.Built?
    private var observer: Any?
    private var refreshTask: Task<Void, Never>?
    private var lookSaveTask: Task<Void, Never>?

    init(state: AppState, projectID: String) {
        self.state = state
        self.projectID = projectID
        look = state.project.map(StageProject.look) ?? StageLook.presets[0]
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.time = t.seconds
                self.playing = self.player.rate != 0
            }
        }
        Task { await self.buildItem() }
    }

    var project: Project? { state.project?.id == projectID ? state.project : nil }
    var duration: Double { project?.timeline.duration ?? 0 }
    var zooms: [ZoomSegment] { project.map(StageProject.zooms) ?? [] }

    // MARK: Recording clock ↔ timeline
    // Zooms, layouts and the transcript are timed on the recording; cuts made by editing the transcript move the
    // timeline away from it.

    private var pictureClips: [Clip] {
        (project?.timeline.track(role: TrackRole.picture)?.clips ?? project?.timeline.track(role: StageTrack.screen)?.clips ?? []).filter(\.enabled)
    }

    /// The recording time playing at timeline time `t`.
    func recordingTime(_ t: Double) -> Double {
        pictureClips.first { $0.contains(t) }.map { $0.sourceTime(t) } ?? pictureClips.last.map { $0.sourceOut } ?? t
    }

    /// Where recording time `r` plays on the timeline (or, if it was cut, where the next kept part starts).
    func timelineTime(_ r: Double) -> Double {
        let clips = pictureClips
        if let c = clips.first(where: { $0.sourceIn - 1e-6 <= r && r < $0.sourceOut }) { return c.start + (r - c.sourceIn) / c.speed }
        return clips.first { $0.sourceIn > r }?.start ?? duration
    }
    var layouts: [LayoutSegment] { project.map(StageProject.layouts) ?? [] }

    /// Preview renders at a smaller size than export (everything in the look scales with the output, so it
    /// looks the same, only cheaper).
    private func previewSize(_ l: StageLook, _ p: Project) -> CGSize {
        let src = CGSize(width: StageProject.recordingSource(p)?.width ?? 1920,
                         height: StageProject.recordingSource(p)?.height ?? 1080)
        var small = l
        small.outputHeight = min(l.outputHeight, 720)
        return small.outputSize(screen: src)
    }

    private func buildItem() async {
        guard let p = project else { return }
        do {
            let comp = try StageCompositor.make(p, look: look, output: previewSize(look, p), blurTaps: 5)
            let b = try await CompositionBuilder.build(p, compositor: comp, renderSize: comp.outputSize, fps: min(look.fps, 60))
            // Preview sound: the mic and system audio as recorded (cleanup happens on export).
            for role in [StageTrack.mic, StageTrack.system] {
                guard let tr = p.timeline.track(role: role), !tr.isMuted,
                      let ct = b.composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                // Every clip: cuts made by editing the transcript split the track.
                for c in tr.clips where c.enabled {
                    guard let src = p.timeline.source(c.source),
                          let at = try await AVURLAsset(url: src.url(in: p.dir)).loadTracks(withMediaType: .audio).first else { continue }
                    try ct.insertTimeRange(CMTimeRange(start: CompositionBuilder.cm(c.sourceIn), duration: CompositionBuilder.cm(c.duration)),
                                           of: at, at: CompositionBuilder.cm(c.start))
                }
            }
            let it = AVPlayerItem(asset: b.composition)
            it.videoComposition = b.videoComposition
            built = b
            item = it
            let t = time
            player.replaceCurrentItem(with: it)
            await player.seek(to: CompositionBuilder.cm(t), toleranceBefore: .zero, toleranceAfter: .zero)
        } catch {
            state.message = "Preview: \(error.localizedDescription)"
        }
    }

    /// Re-render with the current look and segments without rebuilding the player item.
    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard let self, !Task.isCancelled, let p = self.project, let b = self.built, let item = self.item,
                  let old = b.videoComposition else { return }
            guard let comp = try? StageCompositor.make(p, look: self.look, output: self.previewSize(self.look, p), blurTaps: 5) else { return }
            if comp.outputSize != old.renderSize { await self.buildItem(); return }
            let v = old.mutableCopy() as! AVMutableVideoComposition
            v.instructions = [TimelineInstruction(range: CMTimeRange(start: .zero, duration: CMTimeMaximum(CompositionBuilder.cm(p.timeline.duration), b.composition.duration)),
                                                  trackIDs: Array(b.trackMap.keys), project: p, trackMap: b.trackMap, compositor: comp)]
            item.videoComposition = v
            if !self.playing {
                await self.player.seek(to: CompositionBuilder.cm(self.time), toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    // MARK: Edits

    func setLook(_ l: StageLook) {
        guard l != look else { return }
        look = l
        guard var p = state.project, p.id == projectID else { return }
        try? p.setDocument(StageProject.modeID, l)
        state.project = p
        state.persist(debounce: true)
        refresh()
    }

    func apply(preset: StageLook) {
        var l = preset
        // A preset changes the style, not the user's output choices made for this project.
        l.name = preset.name
        setLook(l)
    }

    func saveLookAsPreset(named name: String) {
        var l = look
        l.name = name
        do { try l.saveAsUserPreset(); setLook(l); state.message = "Saved look \"\(name)\"" } catch { state.message = error.localizedDescription }
    }

    func editZooms(_ name: String, _ edit: (inout [ZoomSegment]) -> Void) {
        state.updateTimeline(name) { tl in
            var z = (tl.track(role: ZoomSegment.trackRole)?.clips ?? []).map(ZoomSegment.init(clip:))
            edit(&z)
            z.sort { $0.start < $1.start }
            tl.withTrack(role: ZoomSegment.trackRole, kind: .effect, name: "Zoom") { $0.clips = z.map(\.clip) }
        }
        refresh()
    }

    func editLayouts(_ name: String, _ edit: (inout [LayoutSegment]) -> Void) {
        state.updateTimeline(name) { tl in
            var l = (tl.track(role: LayoutSegment.trackRole)?.clips ?? []).map(LayoutSegment.init(clip:))
            edit(&l)
            l.sort { $0.start < $1.start }
            tl.withTrack(role: LayoutSegment.trackRole, kind: .effect, name: "Layout") { $0.clips = l.map(\.clip) }
        }
        refresh()
    }

    func regenerateZooms() {
        guard var p = state.project, p.id == projectID else { return }
        let before = p.timeline
        try? p.setDocument(StageProject.modeID, look)
        StageProject.regenerateZooms(&p)
        let new = p.timeline
        _ = before
        state.updateTimeline("Regenerate zooms") { $0 = new }
        refresh()
    }

    func addZoomAtPlayhead() {
        let t = recordingTime(time)
        editZooms("Add zoom") { z in
            let s = max(0, t - 0.3), e = min(duration, t + 3)
            z.removeAll { $0.start < e && s < $0.end && $0.start >= s }
            z.append(ZoomSegment(id: "manual-\(UUID().uuidString.prefix(8))", start: s, end: e, level: look.zoom.level))
        }
    }

    func addLayoutAtPlayhead(_ layout: LayoutSegment.Layout) {
        let t = recordingTime(time)
        editLayouts("Add layout") { l in
            l.append(LayoutSegment(start: t, end: min(duration, t + 4), layout: layout))
        }
    }

    // MARK: Transport

    func togglePlay() {
        if player.rate != 0 { player.pause() } else {
            if time >= duration - 0.05 { player.seek(to: .zero) }
            player.play()
        }
    }

    func seek(_ t: Double) {
        time = max(0, min(duration, t))
        player.seek(to: CompositionBuilder.cm(time), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Export

    /// What Stage hands the exporter: the project rendered by its look, at the look's size and frame rate.
    func exportJob() throws -> ExportJob {
        guard let p = project else { throw VideoError.noVideoTrack }
        let comp = try StageCompositor.make(p, look: look)
        let s = FinishSettings.of(p)
        return ExportJob(project: p, compositor: comp, naturalSize: comp.outputSize, naturalFPS: look.fps,
                         captions: Captions.read(p.timeline), captionStyle: s.captionStyle)
    }

    func exportModel() -> ExportModel {
        ExportModel(state: state, formats: [.h264, .hevc, .prores422, .prores422HQ, .gif, .m4a, .wav, .mp3]) { [weak self] _ in
            guard let self else { throw VideoError.noVideoTrack }
            return try self.exportJob()
        }
    }

    /// Render the polished video and open it in Booth, with lines drafted from what was said, to re-voice it.
    func sendToBooth() {
        let job: ExportJob
        do { job = try exportJob() } catch { state.message = error.localizedDescription; return }
        exporting = 0
        Task {
            do {
                try await Handoff.sendToBooth(job, state: state) { f in Task { @MainActor in self.exporting = f } }
                exporting = nil
            } catch {
                exporting = nil
                state.message = error.localizedDescription
            }
        }
    }

    // MARK: Transcript

    var transcript: Transcript? { project.flatMap(Transcript.of) }

    /// The transcript's words still on the timeline, on the recording clock (what the editor shows and cuts).
    var editableWords: [TimedWord] {
        let clips = pictureClips
        return (transcript?.words ?? []).filter { w in clips.contains { $0.sourceIn - 1e-6 <= w.s && w.s < $0.sourceOut } }
    }

    /// Words on the timeline, for captions.
    var timelineWords: [TimedWord]? { project.flatMap { p in transcript?.timelineWords(p.timeline) } }

    func transcribe() {
        guard let p = project, let url = StageProject.recordingURL(p) else { return }
        guard TranscriptionService.isAvailable else { state.message = "Transcription needs whisper: run scripts/install-models.sh"; return }
        transcribing = true
        Task {
            do {
                let words = try await Task.detached { try await Transcript.transcribe(recording: url) }.value
                transcribing = false
                guard var q = state.project, q.id == projectID else { return }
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

    /// Remove recording-clock `cuts` from the timeline (everything but zooms and layouts, which follow the
    /// recording), then rebuild the preview.
    func applyCuts(_ cuts: [CutRange]) {
        state.updateTimeline("Cut \(cuts.count) from transcript") { tl in
            let role = tl.track(role: TrackRole.picture) != nil ? TrackRole.picture : StageTrack.screen
            tl.rippleDelete(tl.timelineRanges(for: cuts, through: role), except: [ZoomSegment.trackRole, LayoutSegment.trackRole])
        }
        rebuild()
    }

    /// Rebuild the player item (after the composition itself changed, e.g. cuts).
    func rebuild() { Task { await buildItem() } }
}

// MARK: - Views

struct StagePolishView: View {
    @StateObject private var model: StagePolishModel

    init(state: AppState, projectID: String) {
        _model = StateObject(wrappedValue: StagePolishModel(state: state, projectID: projectID))
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                VideoView(player: model.player)
                    .background(Color.black)
                    .frame(minWidth: 480, minHeight: 300)
                StageTransport(model: model)
                StageSegmentStrip(model: model)
                    .frame(height: 74)
                    .padding(.horizontal, 12).padding(.bottom, 10)
            }
            StageInspector(model: model)
                .frame(minWidth: 300, idealWidth: 320, maxWidth: 380)
        }
    }
}

struct StageTransport: View {
    @ObservedObject var model: StagePolishModel

    var body: some View {
        HStack(spacing: 12) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.playing ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            Text(StageFormat.time(model.time) + " / " + StageFormat.time(model.duration))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            if let f = model.exporting {
                ProgressView(value: f).frame(width: 140)
                Text("Exporting…").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

enum StageFormat {
    static func time(_ t: Double) -> String {
        let s = max(0, t)
        return String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }
}

/// Zoom and layout segments under the preview, with the playhead; click or drag to scrub, click a zoom to select it.
struct StageSegmentStrip: View {
    @ObservedObject var model: StagePolishModel

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, d = max(model.duration, 0.01)
            let x: (Double) -> CGFloat = { CGFloat($0 / d) * w }
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5))
                // Zooms
                ForEach(model.zooms) { z in
                    let sel = model.selectedZoom == z.id
                    let zs = model.timelineTime(z.start), ze = model.timelineTime(z.end)
                    RoundedRectangle(cornerRadius: 5)
                        .fill(z.enabled ? Color.accentColor.opacity(sel ? 0.9 : 0.55) : Color.gray.opacity(0.35))
                        .overlay(alignment: .leading) {
                            Text(String(format: "%.1f×", z.level)).font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                .padding(.leading, 5).lineLimit(1)
                        }
                        .frame(width: max(4, x(ze) - x(zs)), height: 24)
                        .offset(x: x(zs), y: 6)
                        .onTapGesture { model.selectedZoom = z.id; model.seek(zs) }
                }
                // Layouts
                ForEach(model.layouts) { l in
                    RoundedRectangle(cornerRadius: 5).fill(Color.orange.opacity(0.55))
                        .overlay(alignment: .leading) {
                            Text(l.layout.title).font(.caption2).foregroundStyle(.white).padding(.leading, 5).lineLimit(1)
                        }
                        .frame(width: max(4, x(model.timelineTime(l.end)) - x(model.timelineTime(l.start))), height: 20)
                        .offset(x: x(model.timelineTime(l.start)), y: 36)
                }
                Rectangle().fill(Color.red).frame(width: 2, height: g.size.height).offset(x: x(model.time) - 1)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in model.seek(Double(v.location.x / w) * d) })
        }
    }
}

struct StageInspector: View {
    @ObservedObject var model: StagePolishModel
    @StateObject private var presetName = LocalState("")

    private func bind<T>(_ kp: WritableKeyPath<StageLook, T>) -> Binding<T> {
        Binding(get: { model.look[keyPath: kp] }, set: { var l = model.look; l[keyPath: kp] = $0; model.setLook(l) })
    }

    var body: some View {
        Form {
            Section("Look") {
                Picker("Preset", selection: Binding(get: { model.look.name }, set: { n in
                    if let l = StageLook.preset(n) { model.apply(preset: l) }
                })) {
                    ForEach(StageLook.presets.map(\.name) + StageLook.userPresets().map(\.name), id: \.self) { Text($0).tag($0) }
                    if StageLook.preset(model.look.name) == nil { Text(model.look.name).tag(model.look.name) }
                }
                HStack {
                    TextField("Name", text: $presetName.value)
                    Button("Save Look") { model.saveLookAsPreset(named: presetName.value.isEmpty ? "My look" : presetName.value) }
                }
            }
            Section("Background") {
                Picker("Kind", selection: bind(\.background.kind)) {
                    Text("Gradient").tag(StageLook.BackgroundKind.gradient)
                    Text("Colour").tag(StageLook.BackgroundKind.solid)
                    Text("Image").tag(StageLook.BackgroundKind.image)
                    Text("Blurred screen").tag(StageLook.BackgroundKind.blurredScreen)
                }
                switch model.look.background.kind {
                case .gradient:
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(38), spacing: 6), count: 6), spacing: 6) {
                        ForEach(Backdrops.gradients, id: \.name) { g in
                            RoundedRectangle(cornerRadius: 6)
                                .fill(LinearGradient(colors: [Color(cgColor: .hex(g.from)), Color(cgColor: .hex(g.to))],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 38, height: 26)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(model.look.background.gradient == g.name ? Color.accentColor : .clear, lineWidth: 2))
                                .help(g.name)
                                .onTapGesture { var l = model.look; l.background.gradient = g.name; model.setLook(l) }
                        }
                    }
                case .solid:
                    ColorPicker("Colour", selection: Binding(get: { Color(cgColor: .hex(model.look.background.color)) },
                                                            set: { var l = model.look; l.background.color = StageColor.hex($0); model.setLook(l) }))
                case .image:
                    Button(model.look.background.imagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Choose Image…") {
                        let p = NSOpenPanel()
                        p.allowedContentTypes = [.image]
                        if p.runModal() == .OK, let u = p.url { var l = model.look; l.background.imagePath = u.path; model.setLook(l) }
                    }
                case .blurredScreen:
                    EmptyView()
                }
                LabeledSlider("Blur", value: bind(\.background.blur), range: 0...100)
                Toggle("Blur while zoomed", isOn: bind(\.background.blurWhileZoomed))
                Toggle("Depth (moves with zoom)", isOn: bind(\.background.parallax))
            }
            Section("Frame") {
                LabeledSlider("Padding", value: bind(\.padding), range: 0...0.25, format: "%.0f%%", scale: 100)
                LabeledSlider("Corners", value: bind(\.cornerRadius), range: 0...64)
                LabeledSlider("Shadow", value: bind(\.shadow.intensity), range: 0...0.6, format: "%.2f")
                LabeledSlider("Shadow softness", value: bind(\.shadow.blur), range: 0...30)
                LabeledSlider("Shadow distance", value: bind(\.shadow.distance), range: 0...100)
                LabeledSlider("Rim", value: bind(\.inset), range: 0...8, format: "%.1f")
                LabeledSlider("Motion blur", value: bind(\.motionBlur), range: 0...1, format: "%.0f%%", scale: 100)
            }
            Section("Output") {
                Picker("Shape", selection: bind(\.aspect)) {
                    ForEach(StageLook.Aspect.allCases, id: \.self) { Text($0 == .auto ? "Auto" : $0.rawValue).tag($0) }
                }
                Picker("Size", selection: bind(\.outputHeight)) {
                    Text("720p").tag(720.0); Text("1080p").tag(1080.0); Text("1440p").tag(1440.0); Text("4K").tag(2160.0)
                }
                Picker("Frame rate", selection: bind(\.fps)) { Text("30").tag(30.0); Text("60").tag(60.0) }
                HStack {
                    ExportButton(make: { model.exportModel() }).disabled(model.exporting != nil)
                    Button("Voice it in Booth") { model.sendToBooth() }.disabled(model.exporting != nil)
                        .help("Export, then open the result in Booth to record a voice-over with the teleprompter")
                }
            }
            Section("Cursor") {
                Toggle("Hide cursor", isOn: bind(\.cursor.hidden))
                LabeledSlider("Size", value: bind(\.cursor.scale), range: 0.6...3.5, format: "%.1f×")
                Picker("Smoothing", selection: bind(\.cursor.smoothing)) {
                    ForEach(CursorSettings.Smoothing.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                Toggle("Hide when still", isOn: Binding(get: { model.look.cursor.hideWhenIdle != nil },
                                                        set: { var l = model.look; l.cursor.hideWhenIdle = $0 ? 2 : nil; model.setLook(l) }))
                Toggle("Hide while typing", isOn: bind(\.cursor.hideWhileTyping))
                Picker("Clicks", selection: bind(\.cursor.clickEffect)) {
                    Text("None").tag(CursorSettings.ClickEffect.none); Text("Ring").tag(CursorSettings.ClickEffect.ring)
                }
                LabeledSlider("Trail", value: bind(\.cursor.motionBlur), range: 0...1, format: "%.0f%%", scale: 100)
            }
            Section("Zoom") {
                Toggle("Zoom on clicks", isOn: bind(\.zoom.auto))
                Toggle("Zoom on typing", isOn: bind(\.zoom.includeTyping))
                LabeledSlider("Level", value: bind(\.zoom.level), range: 1.2...4, format: "%.1f×")
                Picker("Feel", selection: bind(\.zoom.feel)) {
                    ForEach(StageLook.Zoom.Feel.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                HStack {
                    Button("Regenerate") { model.regenerateZooms() }.help("Remake the automatic zooms with these settings (manual ones stay)")
                    Button("Add at Playhead") { model.addZoomAtPlayhead() }
                }
                if let id = model.selectedZoom, let z = model.zooms.first(where: { $0.id == id }) {
                    ZoomEditor(model: model, zoom: z)
                }
            }
            Section("Camera") {
                Toggle("Hide camera", isOn: bind(\.camera.hidden))
                Picker("Position", selection: bind(\.camera.anchor)) {
                    ForEach(StageLook.Anchor.allCases, id: \.self) { Text(StageFormat.anchor($0)).tag($0) }
                }
                Picker("Shape", selection: bind(\.camera.shape)) {
                    ForEach(StageLook.CameraShape.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                LabeledSlider("Size", value: bind(\.camera.size), range: 0.1...0.6, format: "%.0f%%", scale: 100)
                LabeledSlider("While zoomed", value: bind(\.camera.zoomedScale), range: 0.4...1, format: "%.0f%%", scale: 100)
                Toggle("Mirror", isOn: bind(\.camera.mirror))
                Menu("Layout at Playhead") {
                    ForEach(LayoutSegment.Layout.allCases, id: \.self) { l in Button(l.title) { model.addLayoutAtPlayhead(l) } }
                }
                ForEach(model.layouts) { l in
                    HStack {
                        Text(l.layout.title)
                        Spacer()
                        Text("\(StageFormat.time(l.start))–\(StageFormat.time(l.end))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Button { model.editLayouts("Remove layout") { $0.removeAll { $0.id == l.id } } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
            }
            Section("Audio") {
                Picker("Mic cleanup", selection: Binding(get: { model.look.audio.micPreset ?? "" },
                                                         set: { var l = model.look; l.audio.micPreset = $0.isEmpty ? nil : $0; model.setLook(l) })) {
                    Text("None").tag("")
                    ForEach(Preset.all) { Text($0.name).tag($0.name) }
                }
                LabeledSlider("Loudness", value: bind(\.audio.micLUFS), range: -24 ... -10, format: "%.0f LUFS")
                LabeledSlider("System audio", value: bind(\.audio.systemGainDb), range: -30...6, format: "%.0f dB")
                FinishAudioSection()
            }
            Section("Transcript") {
                HStack {
                    Button(model.transcript == nil ? "Transcribe" : "Transcribe Again") { model.transcribe() }
                        .disabled(model.transcribing)
                    if model.transcribing { ProgressView().controlSize(.small) }
                    Spacer()
                    if let t = model.transcript { Text("\(t.words.count) words").font(.caption).foregroundStyle(.secondary) }
                }
                if model.transcript != nil {
                    TranscriptEditor(words: model.editableWords, model: model.transcriptEdit,
                                     seek: { model.seek(model.timelineTime($0)) },
                                     apply: { model.applyCuts($0) })
                }
            }
            Section("Captions") {
                CaptionsSection(transcriptWords: { model.timelineWords }, hasScript: false)
            }
        }
        .formStyle(.grouped)
    }
}

/// Edit one zoom segment: level, follow or fixed target, instant, enabled, delete.
struct ZoomEditor: View {
    @ObservedObject var model: StagePolishModel
    let zoom: ZoomSegment

    private func edit(_ f: @escaping (inout ZoomSegment) -> Void) {
        model.editZooms("Edit zoom") { z in if let i = z.firstIndex(where: { $0.id == zoom.id }) { f(&z[i]) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Selected zoom \(StageFormat.time(zoom.start))–\(StageFormat.time(zoom.end))").font(.caption).foregroundStyle(.secondary)
            LabeledSlider("Level", value: Binding(get: { zoom.level }, set: { v in edit { $0.level = v } }), range: 1...4, format: "%.1f×")
            Picker("Aim", selection: Binding(get: { zoom.mode }, set: { m in edit { $0.mode = m } })) {
                Text("Follow the action").tag(ZoomSegment.Mode.auto); Text("Fixed point").tag(ZoomSegment.Mode.manual)
            }
            if zoom.mode == .manual {
                LabeledSlider("Across", value: Binding(get: { zoom.target.x }, set: { v in edit { $0.target.x = v } }), range: 0...1, format: "%.0f%%", scale: 100)
                LabeledSlider("Down", value: Binding(get: { zoom.target.y }, set: { v in edit { $0.target.y = v } }), range: 0...1, format: "%.0f%%", scale: 100)
            }
            Toggle("Cut in instantly", isOn: Binding(get: { zoom.instant }, set: { v in edit { $0.instant = v } }))
            Toggle("Enabled", isOn: Binding(get: { zoom.enabled }, set: { v in edit { $0.enabled = v } }))
            Button("Delete Zoom", role: .destructive) {
                model.editZooms("Delete zoom") { $0.removeAll { $0.id == zoom.id } }
                model.selectedZoom = nil
            }
        }
    }
}

struct LabeledSlider: View {
    let title: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    var format = "%.0f"
    var scale = 1.0

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String = "%.0f", scale: Double = 1) {
        self.title = title; self.value = value; self.range = range; self.format = format; self.scale = scale
    }

    var body: some View {
        HStack {
            Text(title)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue * scale))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)
        }
    }
}

extension StageFormat {
    static func anchor(_ a: StageLook.Anchor) -> String {
        switch a {
        case .topLeft: "Top left"
        case .top: "Top"
        case .topRight: "Top right"
        case .left: "Left"
        case .right: "Right"
        case .bottomLeft: "Bottom left"
        case .bottom: "Bottom"
        case .bottomRight: "Bottom right"
        }
    }
}

enum StageColor {
    static func hex(_ c: Color) -> String {
        let ns = NSColor(c).usingColorSpace(.sRGB) ?? .black
        return String(format: "#%02X%02X%02X", Int(ns.redComponent * 255), Int(ns.greenComponent * 255), Int(ns.blueComponent * 255))
    }
}
