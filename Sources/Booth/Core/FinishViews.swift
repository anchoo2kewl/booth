import AppKit
import SwiftUI

// Finishing UI every mode shares: the export sheet, the audio finishing panel (leveler, fades, music), the
// captions panel, and the transcript editor. A mode supplies what's specific to it (how to build an ExportJob,
// where words come from); the views edit the project's "finish" document through AppState.

// MARK: - AppState glue

extension AppState {
    var finish: FinishSettings { project.map(FinishSettings.of) ?? FinishSettings() }

    /// Edit the open project's finish settings (saved, not part of undo).
    func updateFinish(_ edit: (inout FinishSettings) -> Void) {
        guard var p = project else { return }
        var s = FinishSettings.of(p)
        let before = s
        edit(&s)
        guard s != before else { return }
        FinishSettings.save(s, to: &p)
        project = p
        persist(debounce: true)
        if s.music != before.music || s.leveler != before.leveler || s.masterLUFS != before.masterLUFS
            || s.fadeIn != before.fadeIn || s.fadeOut != before.fadeOut { musicChanged() }
    }

    func chooseMusic() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .mp3, .mpeg4Audio, .wav]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useMusicFile(url)
    }

    func removeMusic() {
        guard var p = project else { return }
        AudioFinishing.removeMusic(from: &p)
        project = p
        persist()
        musicChanged()
    }

    /// The project's captions (the captions track).
    var captions: [Caption] { project.map { Captions.read($0.timeline) } ?? [] }

    /// Make captions from words already on the timeline, or from the script lines, with the style's rules.
    func makeCaptions(from words: [TimedWord]?) {
        guard let p = project else { return }
        let s = FinishSettings.of(p)
        let caps: [Caption]
        if let words {
            guard !words.isEmpty else { message = "No words to caption yet: transcribe first"; return }
            caps = Captions.segment(words, rules: s.captionStyle.rules)
        } else {
            caps = Captions.fromLines(p.lines, rules: s.captionStyle.rules)
        }
        updateTimeline("Make captions") { Captions.write(caps, to: &$0) }
        message = "\(caps.count) captions"
    }

    func clearCaptions() { updateTimeline("Remove captions") { $0.tracks.removeAll { $0.role == TrackRole.captions } } }

    func saveCaptionsFile(_ vtt: Bool) {
        guard let p = project else { return }
        let caps = captions
        guard !caps.isEmpty else { message = "Make captions first"; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(p.id).\(vtt ? "vtt" : "srt")"
        panel.directoryURL = MediaLibrary.exports
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let maxChars = FinishSettings.of(p).captionStyle.rules.maxCharsPerLine
        do {
            try (vtt ? Captions.vtt(caps, maxChars: maxChars) : Captions.srt(caps, maxChars: maxChars)).write(to: url, atomically: true, encoding: .utf8)
            message = "Saved \(url.lastPathComponent)"
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: Booth's export

    /// Booth's export job: the video with its takes (processed if current), finished, with its captions.
    func boothExportJob() throws -> ExportJob {
        guard let p = project else { throw ProjectError.noComposite }
        let take = p.processedIsCurrent ? p.processedURL : (p.hasComposite ? p.compositeURL : nil)
        let s = FinishSettings.of(p)
        let vo = try VoiceOverCompositor.forProject(p)
        return ExportJob(project: p, compositor: vo, soundtrack: take, naturalSize: vo.renderSize,
                         naturalFPS: StageProject.isStage(p) ? StageProject.look(p).fps : nil,
                         captions: Captions.read(p.timeline), captionStyle: s.captionStyle)
    }

    /// One click: the picture as it is (copied, not re-encoded, when Booth shows it unchanged; else H.264 at its own
    /// size) with the finished soundtrack (processed voice, music, master), into the exports folder, then shown in
    /// Finder. Returns the file it's writing.
    @discardableResult
    func quickExport() -> URL? {
        guard let p = project, p.hasComposite else { message = "Record a take first"; return nil }
        if let m = quickExporting, m.running { return nil }
        let m = boothExportModel()
        let job = try? boothExportJob()
        m.settings.format = job?.compositor.passthroughVideo == true ? .passthrough : .h264
        m.settings.burnCaptions = false
        m.settings.height = nil
        let base = (m.settings.filename(for: p) as NSString).deletingPathExtension, ext = m.settings.format.fileExtension
        var url = MediaLibrary.exports.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) { url = MediaLibrary.exports.appendingPathComponent("\(base)-\(n).\(ext)"); n += 1 }
        m.onDone = { url in NSWorkspace.shared.activateFileViewerSelecting([url]) }
        quickExporting = m
        m.export(to: url)
        return url
    }

    func boothExportModel() -> ExportModel {
        ExportModel(state: self, formats: [.passthrough, .h264, .hevc, .prores422, .prores422HQ, .gif, .m4a, .wav, .mp3]) {
            try $0.boothExportJob()
        }
    }
}

// MARK: - Export sheet

@MainActor
final class ExportModel: ObservableObject, Identifiable {
    let id = UUID()
    let state: AppState
    let formats: [ExportSettings.Format]
    let makeJob: @MainActor (AppState) throws -> ExportJob
    @Published var settings: ExportSettings
    @Published var progress: Double?
    @Published var files: [URL] = []
    @Published var error: String?
    /// Called with the file when an export finishes.
    var onDone: ((URL) -> Void)?
    private var task: Task<Void, Never>?

    init(state: AppState, formats: [ExportSettings.Format], makeJob: @escaping @MainActor (AppState) throws -> ExportJob) {
        self.state = state
        self.formats = formats
        self.makeJob = makeJob
        var s = state.finish.export
        if !formats.contains(s.format) { s.format = formats.contains(.h264) ? .h264 : formats[0] }
        settings = s
    }

    var hasCaptions: Bool { !state.captions.isEmpty }
    var running: Bool { progress != nil }

    func remember() { let s = settings; state.updateFinish { $0.export = s } }

    func chooseAndExport() {
        guard let p = state.project else { return }
        remember()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [settings.format.contentType]
        panel.directoryURL = MediaLibrary.exports
        panel.nameFieldStringValue = settings.filename(for: p)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        export(to: url)
    }

    func export(to url: URL) {
        let job: ExportJob
        do { job = try makeJob(state) } catch { self.error = error.localizedDescription; return }
        let s = settings
        error = nil
        files = []
        progress = 0
        let tracked = Jobs.shared.track(kind: "Export", title: state.project?.id ?? url.deletingPathExtension().lastPathComponent,
                                        detail: url.lastPathComponent) { [weak self] in self?.cancel() }
        task = Task {
            do {
                let out = try await ExportService.export(job, settings: s, to: url) { f in
                    Task { @MainActor [weak self] in if self?.progress != nil { self?.progress = f; tracked.progress = f } }
                }
                progress = nil
                files = out
                Jobs.shared.finish(tracked, output: url)
                state.message = "Exported \(url.lastPathComponent)"
                onDone?(url)
            } catch {
                Jobs.shared.finish(tracked, error: error)
                progress = nil
                self.error = (error is CancellationError || (error as? ExportError).map { if case .cancelled = $0 { true } else { false } } == true)
                    ? "Cancelled" : error.localizedDescription
            }
        }
    }

    func cancel() { task?.cancel() }
}

struct ExportSheet: View {
    @ObservedObject var model: ExportModel
    var done: () -> Void

    private func bind<T>(_ kp: WritableKeyPath<ExportSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: kp] }, set: { model.settings[keyPath: kp] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export").font(.title3.weight(.semibold))
            Form {
                Picker("Format", selection: bind(\.format)) {
                    ForEach(model.formats) { Text($0.title).tag($0) }
                }
                let f = model.settings.format
                if f.hasPicture && f != .passthrough {
                    Picker("Size", selection: bind(\.height)) {
                        Text("Project").tag(Int?.none)
                        Text("720p").tag(Int?.some(720)); Text("1080p").tag(Int?.some(1080))
                        Text("1440p").tag(Int?.some(1440)); Text("4K").tag(Int?.some(2160))
                    }
                }
                if f == .h264 || f == .hevc || f == .prores422 || f == .prores422HQ {
                    Picker("Frame rate", selection: bind(\.fps)) {
                        Text("Project").tag(Double?.none)
                        Text("24").tag(Double?.some(24)); Text("30").tag(Double?.some(30)); Text("60").tag(Double?.some(60))
                    }
                }
                if f == .h264 || f == .hevc {
                    Picker("Quality", selection: bind(\.quality)) {
                        ForEach(ExportSettings.Quality.allCases) { Text($0.rawValue.capitalized).tag($0) }
                    }
                }
                if f == .gif {
                    LabeledSlider("Frame rate", value: bind(\.gif.fps), range: 5...30, format: "%.0f fps")
                    LabeledSlider("Max width", value: bind(\.gif.maxWidth), range: 240...1600, format: "%.0f px")
                    Toggle("Loop", isOn: bind(\.gif.loop))
                }
                if model.hasCaptions {
                    Picker("Caption file", selection: bind(\.captionsSidecar)) {
                        Text("None").tag(ExportSettings.Sidecar.none); Text(".srt").tag(ExportSettings.Sidecar.srt)
                        Text(".vtt").tag(ExportSettings.Sidecar.vtt); Text(".srt and .vtt").tag(ExportSettings.Sidecar.both)
                    }
                    if f.hasPicture { Toggle("Burn captions into the picture", isOn: bind(\.burnCaptions)) }
                }
                TextField("File name", text: bind(\.filenameTemplate))
                    .help("{project}, {title}, {date}, {time}, {format}, {height}")
                if let p = model.state.project {
                    Text(model.settings.filename(for: p)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .disabled(model.running)

            if let prog = model.progress {
                HStack {
                    ProgressView(value: prog)
                    Text("\(Int(prog * 100))%").font(.caption.monospacedDigit()).frame(width: 40)
                    Button("Cancel") { model.cancel() }
                }
            }
            if let e = model.error { Text(e).font(.callout).foregroundStyle(.red) }
            if let first = model.files.first {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(model.files.map(\.lastPathComponent).joined(separator: ", ")).lineLimit(2)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(model.files) }
                    Button("Open") { NSWorkspace.shared.open(first) }
                }
                .font(.callout)
            }
            HStack {
                Spacer()
                Button(model.files.isEmpty ? "Close" : "Done") { model.remember(); done() }
                    .keyboardShortcut(.cancelAction)
                Button("Export…") { model.chooseAndExport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.running)
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}

/// A button that opens the export sheet for whatever job `make` builds.
struct ExportButton: View {
    let make: () -> ExportModel
    var title = "Export…"
    @StateObject private var sheet = LocalState<ExportModel?>(nil)

    var body: some View {
        Button { sheet.value = make() } label: {
            if title.isEmpty { Image(systemName: "square.and.arrow.up") } else { Label(title, systemImage: "square.and.arrow.up") }
        }
            .sheet(item: $sheet.value) { m in ExportSheet(model: m) { sheet.value = nil } }
    }
}

/// Export in one click (see AppState.quickExport), with its progress while it runs.
struct QuickExportButton: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        if let m = state.quickExporting, m.running {
            QuickExportProgress(model: m)
        } else {
            Button { state.quickExport() } label: { Label("Quick Export", systemImage: "bolt.fill") }
                .buttonStyle(.borderedProminent)
                .help("The picture as it is (no re-render) with your processed voice, the music and the master level, saved to Movies/Booth/Exports and shown in Finder")
        }
    }
}

private struct QuickExportProgress: View {
    @ObservedObject var model: ExportModel
    var body: some View {
        HStack(spacing: 6) {
            ProgressView(value: model.progress ?? 0).frame(width: 90)
            Text("\(Int(((model.progress ?? 0) * 100).rounded()))%").font(.caption.monospacedDigit())
            Button { model.cancel() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary).help("Cancel")
        }
    }
}

// MARK: - Audio finishing

struct FinishAudioSection: View {
    @EnvironmentObject var state: AppState

    private func bind<T>(_ kp: WritableKeyPath<FinishSettings, T>) -> Binding<T> {
        Binding(get: { state.finish[keyPath: kp] }, set: { v in state.updateFinish { $0[keyPath: kp] = v } })
    }

    var body: some View {
        let s = state.finish
        // One loudness model across modes: each source has its own cleanup, the mode's "Output loudness" is the one
        // master target, and finishing keeps the finished mix there. The leveler only evens out loud and quiet
        // stretches (its internal target is relative), so it has no loudness knob of its own.
        Toggle("Even out loud and quiet parts", isOn: bind(\.leveler.enabled))
            .help("A slow leveler: brings quiet stretches up and loud ones down. The output loudness stays where it's set")
        if s.leveler.enabled {
            LabeledSlider("Max boost", value: bind(\.leveler.maxGainDb), range: 0...20, format: "%.0f dB")
        }
        LabeledSlider("Fade in", value: bind(\.fadeIn), range: 0...3, format: "%.1f s")
        LabeledSlider("Fade out", value: bind(\.fadeOut), range: 0...5, format: "%.1f s")
        // Background music: made here, from the library, or a free search; balanced against the voice.
        MusicSection()
    }
}

// MARK: - Captions

struct CaptionsSection: View {
    @EnvironmentObject var state: AppState
    /// Where transcript words come from in this mode (timeline time); nil when the mode has none.
    var transcriptWords: () -> [TimedWord]?
    var hasScript: Bool

    private func bind<T>(_ kp: WritableKeyPath<FinishSettings, T>) -> Binding<T> {
        Binding(get: { state.finish[keyPath: kp] }, set: { v in state.updateFinish { $0[keyPath: kp] = v } })
    }

    var body: some View {
        let s = state.finish
        let count = state.captions.count
        if hasScript {
            Picker("From", selection: bind(\.captionSource)) {
                Text("Script lines").tag(FinishSettings.CaptionSource.script)
                Text("What was said").tag(FinishSettings.CaptionSource.transcript)
            }
        }
        Picker("Style", selection: Binding(get: { s.captionStyle.name }, set: { n in
            if let st = CaptionStyle.preset(n) { state.updateFinish { $0.captionStyle = st } }
        })) {
            ForEach(CaptionStyle.presets, id: \.name) { Text($0.name).tag($0.name) }
        }
        Picker("Position", selection: bind(\.captionStyle.position)) {
            ForEach(CaptionStyle.Position.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
        }
        LabeledSlider("Size", value: bind(\.captionStyle.size), range: 24...96, format: "%.0f")
        Toggle("Highlight the spoken word", isOn: bind(\.captionStyle.wordHighlight))
        HStack {
            Button(count == 0 ? "Make Captions" : "Remake Captions") {
                state.makeCaptions(from: hasScript && s.captionSource == .script ? nil : (transcriptWords() ?? []))
            }
            if count > 0 {
                Text("\(count) captions").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Menu("Save") {
                    Button("Captions as .srt…") { state.saveCaptionsFile(false) }
                    Button("Captions as .vtt…") { state.saveCaptionsFile(true) }
                }
                .fixedSize()
                Button { state.clearCaptions() } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
            }
        }
    }
}

// MARK: - Transcript editing

/// Words laid out like text, each one a toggle: struck through when it's marked for removal.
struct WordFlow: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > w { x = 0; y += lineH + lineSpacing; lineH = 0 }
            x += s.width + spacing
            lineH = max(lineH, s.height)
        }
        return CGSize(width: w, height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { x = bounds.minX; y += lineH + lineSpacing; lineH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            lineH = max(lineH, s.height)
        }
    }
}

/// Mark words to cut (click), find fillers and long pauses, then apply the cuts as ripple deletes. Words are on
/// whatever clock the caller uses; `apply` gets cut ranges on that same clock.
@MainActor
final class TranscriptEditModel: ObservableObject {
    @Published var marked: Set<Int> = []
    @Published var pauseOver = 1.0
    @Published var pauseTo = 0.4
    @Published var pauseCuts: [CutRange] = []

    func cuts(_ words: [TimedWord]) -> [CutRange] {
        TranscriptEdit.merge(TranscriptEdit.remove(marked, from: words) + pauseCuts)
    }

    func markFillers(_ words: [TimedWord]) { marked.formUnion(TranscriptEdit.fillers(words)) }
    func findPauses(_ words: [TimedWord]) { pauseCuts = TranscriptEdit.tightenPauses(words, longerThan: pauseOver, to: pauseTo) }
    func clear() { marked = []; pauseCuts = [] }
}

struct TranscriptEditor: View {
    let words: [TimedWord]
    @ObservedObject var model: TranscriptEditModel
    var seek: (Double) -> Void
    var apply: ([CutRange]) -> Void

    var body: some View {
        let cuts = model.cuts(words)
        let total = cuts.reduce(0) { $0 + $1.length }
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                WordFlow {
                    ForEach(words.indices, id: \.self) { i in
                        let on = model.marked.contains(i)
                        let lowConf = (words[i].p ?? 1) < 0.45
                        Text(words[i].w)
                            .strikethrough(on, color: .red)
                            .foregroundStyle(on ? Color.secondary : (lowConf ? Color.orange : Color.primary))
                            .padding(.horizontal, 2)
                            .background(on ? Color.red.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                            .onTapGesture { if on { model.marked.remove(i) } else { model.marked.insert(i) } }
                            .contextMenu { Button("Play from here") { seek(words[i].s) } }
                            .help(String(format: "%.2f s%@", words[i].s, words[i].p.map { String(format: " · confidence %.0f%%", $0 * 100) } ?? ""))
                    }
                }
                .padding(6)
            }
            .frame(minHeight: 120, maxHeight: 260)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Mark Fillers") { model.markFillers(words) }
                Button("Clear") { model.clear() }
            }
            HStack {
                Text("Pauses over")
                TextField("", value: $model.pauseOver, format: .number.precision(.fractionLength(1))).frame(width: 44)
                Text("s → ")
                TextField("", value: $model.pauseTo, format: .number.precision(.fractionLength(1))).frame(width: 44)
                Text("s")
                Button("Find") { model.findPauses(words) }
            }
            HStack {
                Text(cuts.isEmpty ? "Nothing marked" : String(format: "%d cuts · %.1f s", cuts.count, total))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("Apply Cuts") { apply(cuts); model.clear() }.disabled(cuts.isEmpty)
            }
        }
    }
}
