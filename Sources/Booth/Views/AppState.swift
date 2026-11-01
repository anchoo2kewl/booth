import AppKit
import AVFoundation
import Combine
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Listen: String, CaseIterable, Identifiable {
        case composite = "My take", processed = "Processed", reference = "Reference", silent = "Video only"
        var id: String { rawValue }
    }

    struct Recording: Equatable {
        var kind: Pass.Kind
        var range: ClosedRange<Double>
        var label: String
        var line: Int?
        var words: ClosedRange<Int>?
        var file: String
        var playFrom: Double
        var startAt: CMTime
        var stopAt: Double
    }

    /// The mic capture for the take in progress.
    private var capture: MicrophoneCapture?

    // MARK: Devices
    @Published var devices: [InputDevice] = []
    @Published var deviceUID = UserDefaults.standard.string(forKey: "deviceUID") ?? "" {
        didSet { UserDefaults.standard.set(deviceUID, forKey: "deviceUID"); restartMonitor() }
    }
    @Published var channel = UserDefaults.standard.integer(forKey: "channel") {
        didSet { UserDefaults.standard.set(channel, forKey: "channel"); restartMonitor() }
    }
    let meterModel = MeterModel()
    let micTest = MicTest()
    private var recorder: Recorder?

    // MARK: Projects
    /// Where .md scripts are imported from by default (a folder of scripts, e.g. the video-artifacts repo).
    @Published var scriptsDir = ProjectStore.scriptsDir
    @Published var projects: [ProjectSummary] = []
    /// .md scripts in the scripts folder that aren't projects yet.
    @Published var importableScripts: [URL] = []
    @Published var project: Project?
    @Published var showNewProject = false
    @Published var showPasteLines = false

    // MARK: Undo
    /// Snapshots of the open project's timeline before each edit. Cleared when another project opens.
    let undo = UndoStack<Timeline>()
    private var lastTextEdit: (line: Int, at: Date)?

    // MARK: Mode
    @Published var modeID = UserDefaults.standard.string(forKey: "mode") ?? "booth"
    var mode: any BoothMode { Modes.mode(modeID) }
    @Published var presetName = "SM57"
    /// Output loudness for processing (LUFS). Saved with the project; the last value is the default for new ones.
    @Published var outputLUFS = UserDefaults.standard.object(forKey: "outputLUFS") as? Double ?? -14
    /// Plosive reduction applied when processing (remembered): on/off, how much, how sensitive.
    @Published var plosives = UserDefaults.standard.object(forKey: "plosives") as? Bool ?? true { didSet { UserDefaults.standard.set(plosives, forKey: "plosives") } }
    @Published var plosiveAmount = UserDefaults.standard.object(forKey: "plosiveAmount") as? Double ?? 14 { didSet { UserDefaults.standard.set(plosiveAmount, forKey: "plosiveAmount") } }
    @Published var plosiveSensitivity = UserDefaults.standard.object(forKey: "plosiveSensitivity") as? Double ?? 0.75 { didSet { UserDefaults.standard.set(plosiveSensitivity, forKey: "plosiveSensitivity") } }
    /// Studio sound (Studio): tone toward a broadcast voice-over, warmth, a small room. Applied to every preset that
    /// colours the voice (not Clean only or Raw).
    @Published var studio = UserDefaults.standard.object(forKey: "studio") as? Bool ?? true { didSet { UserDefaults.standard.set(studio, forKey: "studio") } }
    @Published var studioTone = UserDefaults.standard.object(forKey: "studioTone") as? Double ?? 0.8 { didSet { UserDefaults.standard.set(studioTone, forKey: "studioTone") } }
    @Published var warmth = UserDefaults.standard.object(forKey: "warmth") as? Double ?? 0.3 { didSet { UserDefaults.standard.set(warmth, forKey: "warmth") } }
    /// The running one-click export (Quick Export), if any.
    @Published var quickExporting: ExportModel?
    @Published var gapSilence = UserDefaults.standard.object(forKey: "gapSilence") as? Double ?? 1.0 { didSet { UserDefaults.standard.set(gapSilence, forKey: "gapSilence") } }
    @Published var room = UserDefaults.standard.object(forKey: "room") as? Double ?? 0.25 { didSet { UserDefaults.standard.set(room, forKey: "room") } }
    /// Loudness and peak of the project's processed audio, once it's been processed this session.
    @Published var processedLevel: Analysis?
    private var seenStamp: Date?
    private var saveTask: Task<Void, Never>?

    // MARK: Playback
    let player = AVPlayer()
    @Published var time: Double = 0
    @Published var playing = false
    @Published var listen: Listen = .composite { didSet { if oldValue != listen { reloadPlayer() } } }
    private var musicReload: Task<Void, Never>?
    /// The music or how it's mixed changed: rebuild what plays (shortly, so a slider drag rebuilds once).
    func musicChanged() {
        musicReload?.cancel()
        musicReload = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self, !Task.isCancelled, self.recording == nil else { return }
            self.reloadPlayer()
        }
    }

    /// Play back with the project's music under the take (as it'll be mixed). Recording never plays it.
    @Published var withMusic = UserDefaults.standard.object(forKey: "playWithMusic") as? Bool ?? true {
        didSet { if oldValue != withMusic { UserDefaults.standard.set(withMusic, forKey: "playWithMusic"); if recording == nil { reloadPlayer() } } }
    }
    private var stopPlaybackAt: Double?
    private var timeObserver: Any?

    // MARK: Recording
    @Published var recording: Recording?
    @Published var preroll = UserDefaults.standard.object(forKey: "preroll") as? Double ?? 2.0 {
        didSet { UserDefaults.standard.set(preroll, forKey: "preroll") }
    }

    // MARK: Selection & prompter
    @Published var selectedLine: Int?
    @Published var wordSel: ClosedRange<Int>?
    @Published var fontSize = UserDefaults.standard.object(forKey: "fontSize") as? Double ?? 44 {
        didSet { UserDefaults.standard.set(fontSize, forKey: "fontSize") }
    }
    @Published var mirror = UserDefaults.standard.bool(forKey: "mirror") {
        didSet { UserDefaults.standard.set(mirror, forKey: "mirror") }
    }

    // MARK: Status
    /// Bumped by the control socket to open the teleprompter window (only a view can call openWindow).
    @Published var prompterRequests = 0
    @Published var busy: String?
    @Published var message: String?
    @Published var fits: [Int: ProjectStore.LineFit] = [:]

    private var timers: [Timer] = []

    init() {
        refreshDevices()
        Devices.observe { [weak self] in Task { @MainActor in self?.refreshDevices() } }
        refreshProjects()
        player.automaticallyWaitsToMinimizeStalling = false
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        timers.append(Timer.scheduledTimer(withTimeInterval: 1 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.meter() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchProject() }
        })
        // Projects made elsewhere (MCP create_project, another mode) show up in the list.
        timers.append(Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if self?.recording == nil { self?.refreshProjects() } }
        })
        if let last = UserDefaults.standard.string(forKey: "lastProject"), let p = ProjectStore.load(last) {
            show(p)
        }
        // `Booth mcp` drives the running app through this socket (Core/Control.swift, ControlActions.swift).
        ControlServer.shared.start { [weak self] req in
            guard let self else { return ["error": "The app is closing"] }
            return await ControlActions.handle(req, state: self)
        }
    }

    // MARK: - Devices

    func refreshDevices() {
        let found = Devices.inputs()
        if found != devices { devices = found }
        if !devices.contains(where: { $0.uid == deviceUID }) {
            let def = Devices.defaultInputID()
            deviceUID = devices.first(where: { $0.id == def })?.uid ?? devices.first?.uid ?? ""
        } else {
            restartMonitor()
        }
    }

    var device: InputDevice? { devices.first { $0.uid == deviceUID } }

    private func restartMonitor() {
        guard recording == nil, !micTest.isRecording else { return }
        recorder?.stopMonitoring()
        recorder = nil
        guard let d = device else { return }
        let r = Recorder(device: d, channel: min(channel, max(0, d.channelCount - 1)))
        do {
            try r.startMonitoring()
            recorder = r
        } catch {
            message = "Microphone: \(error.localizedDescription)"
        }
    }

    private func meter() {
        meterModel.update(recorder.map { DSP.gainToDb($0.takePeak()) } ?? -90)
    }

    // MARK: - Scripts & projects

    func refreshProjects() {
        let all = ProjectStore.list()
        // By short name in natural order, so ciso-ep1 … ciso-ep8 sit together and in sequence.
        let fresh = all.map(ProjectSummary.init)
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        if fresh != projects { projects = fresh }
        let ids = Set(all.map(\.id))
        let paths = Set(all.compactMap(\.scriptPath))
        let scripts = ProjectStore.availableScripts(in: scriptsDir).filter {
            !paths.contains($0.path) && !ids.contains($0.deletingPathExtension().lastPathComponent)
        }
        if scripts != importableScripts { importableScripts = scripts }
    }

    // MARK: - Modes

    func switchMode(_ id: String) {
        guard recording == nil, id != modeID else { return }
        if playing { player.pause(); playing = false }
        modeID = id
        UserDefaults.standard.set(id, forKey: "mode")
    }

    func chooseScriptsFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = scriptsDir
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ProjectStore.setScriptsDir(url)
        scriptsDir = url
        refreshProjects()
    }

    func openScriptPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md")!]
        panel.directoryURL = scriptsDir
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func open(_ script: URL) {
        guard recording == nil else { return }
        Task {
            do {
                let p = try ProjectStore.save(try await ProjectStore.open(script: script))
                show(p)
                refreshProjects()
                loadReferenceIfNeeded()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    /// Open a project from the list (re-syncing its .md first, if it has one).
    func openProject(_ id: String) {
        guard recording == nil, id != project?.id else { return }
        guard var p = ProjectStore.load(id) else { message = "Couldn't read project \(id)"; refreshProjects(); return }
        if (try? ProjectStore.refresh(&p)) == true, let q = try? ProjectStore.save(p) { p = q }
        show(p)
        loadReferenceIfNeeded()
    }

    /// A new project for any video, optionally with lines, shown in Booth. Stage and Cutting Room call this to
    /// hand a finished video over for voicing.
    @discardableResult
    func newProject(video: URL, title: String? = nil, lines: [ScriptLine] = []) async throws -> Project {
        let p = try await ProjectStore.create(video: video, title: title, lines: lines)
        show(p)
        refreshProjects()
        switchMode("booth")
        return p
    }

    func renameProject(_ id: String, to newID: String?, title: String?) {
        guard recording == nil else { return }
        do {
            let p = try ProjectStore.rename(id, to: newID, title: title)
            if project?.id == id { show(p) }
            refreshProjects()
        } catch {
            message = error.localizedDescription
        }
    }

    func trashProject(_ id: String) {
        guard recording == nil else { return }
        do {
            try ProjectStore.trash(id)
            if project?.id == id { project = nil; player.replaceCurrentItem(with: nil); fits = [:] }
            refreshProjects()
            message = "Moved \(id) to the Trash"
        } catch {
            message = error.localizedDescription
        }
    }

    func show(_ p: Project) {
        var p = p
        if project?.id != p.id { undo.clear(); TakeFiles.purge(in: p) }
        // Every mode gets its tracks; Booth's are the picture, voice and script tracks.
        for m in Modes.all { m.prepare(&p) }
        project = p
        presetName = p.preset
        outputLUFS = p.outputLUFS ?? outputLUFS
        processedLevel = nil
        seenStamp = ProjectStore.modified(p.id)
        UserDefaults.standard.set(p.id, forKey: "lastProject")
        selectedLine = p.lines.first?.n
        wordSel = nil
        recomputeFit()
        reloadPlayer()
    }

    /// Picks up edits made over MCP (or anywhere else) to project.json.
    private func watchProject() {
        guard recording == nil, busy == nil, let p = project, let m = ProjectStore.modified(p.id) else { return }
        if let seen = seenStamp, m <= seen { return }
        seenStamp = m
        if var fresh = ProjectStore.load(p.id) {
            for m in Modes.all { m.prepare(&fresh) }
            // A touch without a change (or our own save) must not republish: that re-lays out the whole window.
            let enc = JSONEncoder()
            enc.outputFormatting = .sortedKeys
            if let x = try? enc.encode(fresh), let y = try? enc.encode(p), x == y { return }
            let compositeChanged = fresh.passes != p.passes
            project = fresh
            recomputeFit()
            if compositeChanged { reloadPlayer() }
        }
    }

    func persist(debounce: Bool = false) {
        guard let p = project else { return }
        saveTask?.cancel()
        recomputeFit()
        let write = { [weak self] in
            do {
                let written = try ProjectStore.save(p)
                // The save may have merged in an edit made elsewhere (MCP, another process): show it here too.
                if let self, self.project?.id == written.id, written.timeline != p.timeline || written.lines != p.lines {
                    self.project = written
                    self.recomputeFit()
                }
                self?.seenStamp = ProjectStore.modified(p.id)
            } catch {
                self?.message = error.localizedDescription
            }
        }
        if debounce {
            saveTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled, self != nil else { return }
                write()
            }
        } else {
            write()
        }
    }

    func recomputeFit() {
        guard let p = project else { fits = [:]; return }
        let new = Dictionary(uniqueKeysWithValues: ProjectStore.fit(p).map { ($0.n, $0) })
        if new != fits { fits = new }
    }

    func setText(_ text: String, line n: Int) {
        guard var p = project, let i = p.lines.firstIndex(where: { $0.n == n }), p.lines[i].text != text else { return }
        // One undo step per burst of typing in a line.
        if lastTextEdit?.line != n || Date().timeIntervalSince(lastTextEdit?.at ?? .distantPast) > 1.5 {
            undo.push(p.timeline, "Typing")
        }
        lastTextEdit = (n, Date())
        p.lines[i].text = text
        project = p
        if selectedLine == n { wordSel = nil }
        persist(debounce: true)
    }

    func revert(line n: Int) {
        guard let p = project, let l = p.line(n) else { return }
        setText(l.original, line: n)
    }

    func saveScript() {
        guard var p = project else { return }
        guard let path = p.scriptPath else { exportLinesPanel(); return }
        do {
            try ProjectStore.commit(&p)
            project = p
            seenStamp = ProjectStore.modified(p.id)
            message = "Saved lines to \(URL(fileURLWithPath: path).lastPathComponent)"
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: - Timeline edits & undo

    /// Edit the open project's timeline as one undoable step (what modes use to change tracks and clips).
    /// With `coalescing`, repeats of the same edit within a second (a slider being dragged) make one undo step.
    func updateTimeline(_ name: String, coalescing: Bool = false, _ edit: (inout Timeline) -> Void) {
        guard var p = project, recording == nil else { return }
        let before = p.timeline
        edit(&p.timeline)
        guard p.timeline != before else { return }
        let now = Date()
        if !(coalescing && lastCoalesced?.name == name && now.timeIntervalSince(lastCoalesced!.at) < 1 && undo.undoName == name) {
            undo.push(before, name)
        }
        lastCoalesced = coalescing ? (name, now) : nil
        project = p
        persist(debounce: coalescing)
    }
    private var lastCoalesced: (name: String, at: Date)?

    /// A mode with its own document (Board's motion scene) handles ⌘Z / ⇧⌘Z itself while it's showing; it returns
    /// false when it has nothing to undo, and the timeline's history is used instead.
    var modeUndo: ((_ undo: Bool) -> Bool)?

    func undoEdit() { if modeUndo?(true) != true { step(undo: true) } }
    func redoEdit() { if modeUndo?(false) != true { step(undo: false) } }

    private func step(undo isUndo: Bool) {
        guard var p = project, recording == nil else { return }
        guard let t = isUndo ? undo.undo(current: p.timeline) : undo.redo(current: p.timeline) else { return }
        let passesBefore = p.passes
        p.timeline = t
        for pass in p.passes { TakeFiles.restore(pass.file, in: p) }
        LineEdit.renumber(&p)
        project = p
        if let s = selectedLine, p.line(s) == nil { selectedLine = p.lines.last?.n }
        wordSel = nil
        lastTextEdit = nil
        persist()
        refreshProjects()
        if p.passes != passesBefore { rebuildAndTranscribe() }
    }

    // MARK: - Editing lines

    /// Run a line edit on the open project; select the line it returns, save, and refit.
    private func editLines(_ name: String, _ f: (inout Project) throws -> Int?) {
        guard recording == nil, var p = project else { return }
        let before = p.timeline
        do {
            let n = try f(&p)
            if p.timeline != before { undo.push(before, name) }
            project = p
            if let n { selectedLine = n } else if let s = selectedLine, p.line(s) == nil { selectedLine = p.lines.last?.n }
            wordSel = nil
            persist()
            refreshProjects()
        } catch {
            message = error.localizedDescription
        }
    }

    func addLine(text: String = "") {
        editLines("Add Line") { try LineEdit.add(&$0, text: text, at: time) }
    }

    func deleteLine() {
        guard let n = selectedLine else { return }
        editLines("Delete Line") { try LineEdit.delete(&$0, line: n); return nil }
    }

    func splitLine() {
        guard let n = selectedLine else { return }
        let k = wordSel?.lowerBound
        editLines("Split Line") { try LineEdit.split(&$0, line: n, beforeWord: k.flatMap { $0 > 0 ? $0 : nil }) }
    }

    func mergeLine() {
        guard let n = selectedLine else { return }
        editLines("Merge Lines") { try LineEdit.merge(&$0, line: n) }
    }

    /// Set the selected line's start or finish to the playhead (mark in / mark out).
    func markLine(start: Bool) {
        guard let n = selectedLine else { return }
        let t = time
        editLines("Set Line Time") { try LineEdit.setTimes(&$0, line: n, start: start ? t : nil, finish: start ? nil : t) }
    }

    func setLineTimes(_ n: Int, start: Double? = nil, finish: Double? = nil) {
        editLines("Set Line Time") { try LineEdit.setTimes(&$0, line: n, start: start, finish: finish) }
    }

    func nudgeLine(_ n: Int, start ds: Double = 0, finish df: Double = 0) {
        editLines("Nudge Line") { try LineEdit.nudge(&$0, line: n, start: ds, finish: df) }
    }

    /// Replace the open project's lines (asks first when it already has some).
    func replaceLines(_ lines: [ScriptLine], source: String) {
        guard var p = project, recording == nil else { return }
        if !p.lines.isEmpty {
            let a = NSAlert()
            a.messageText = "Replace the \(p.lines.count) lines in \(p.id)?"
            a.informativeText = "Lines from \(source) take their place. Your recordings stay as they are."
            a.addButton(withTitle: "Replace")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        undo.push(p.timeline, "Replace Lines")
        p.lines = lines.map { var l = $0; l.finish = min(l.finish, p.videoDuration); return l }
        LineEdit.renumber(&p)
        p.unmapped = nil
        p.structureEdited = true
        project = p
        selectedLine = p.lines.first?.n
        wordSel = nil
        persist()
        refreshProjects()
        message = "\(lines.count) line\(lines.count == 1 ? "" : "s") from \(source)"
    }

    func importLinesPanel() {
        guard let p = project else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = LineImport.fileExtensions.compactMap { .init(filenameExtension: $0) }
        panel.directoryURL = scriptsDir
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            replaceLines(try LineImport.lines(from: url, duration: p.videoDuration), source: url.lastPathComponent)
        } catch {
            message = error.localizedDescription
        }
    }

    func pasteLines(_ text: String, split: LineImport.Split) {
        guard let p = project else { return }
        let lines = LineImport.spread(LineImport.pieces(text, split: split), duration: p.videoDuration)
        guard !lines.isEmpty else { message = "Nothing to add: the text is empty"; return }
        replaceLines(lines, source: "pasted text")
    }

    func draftLinesFromSpeech() {
        guard let p = project, busy == nil else { return }
        busy = "Transcribing the video's speech…"
        Task {
            do {
                let lines = try await Task.detached { try await ProjectStore.draftLines(fromAudioOf: p.videoURL, duration: p.videoDuration) }.value
                busy = nil
                replaceLines(lines, source: "the video's speech")
            } catch {
                busy = nil
                message = error.localizedDescription
            }
        }
    }

    /// Export lines as .md, .srt, .vtt or .txt. Exporting an .md for a project without a script links it.
    func exportLinesPanel() {
        guard var p = project else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = p.id + ".md"
        panel.directoryURL = scriptsDir
        panel.allowedContentTypes = LineImport.Format.allCases.compactMap { .init(filenameExtension: $0.rawValue) }
        panel.message = "Choose .md (a Booth script), .srt or .vtt (subtitles) or .txt by the file's extension."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let format = LineImport.Format(rawValue: url.pathExtension.lowercased()) ?? .md
        do {
            if format == .md && p.scriptPath == nil {
                try ProjectStore.link(&p, script: url)
                project = p
                seenStamp = ProjectStore.modified(p.id)
                message = "Saved \(url.lastPathComponent); the project now syncs with it"
            } else {
                try LineImport.export(p, as: format, scriptDir: url.deletingLastPathComponent()).write(to: url, atomically: true, encoding: .utf8)
                message = "Exported \(url.lastPathComponent)"
            }
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: - Current line

    /// The line on the prompter: it takes over a second before its cue.
    func currentLine(at t: Double) -> ScriptLine? {
        guard let p = project else { return nil }
        return p.lines.last { $0.start - 1.0 <= t } ?? p.lines.first
    }

    func nextLine(after l: ScriptLine) -> ScriptLine? {
        guard let p = project else { return nil }
        return p.lines.first { $0.start > l.start }
    }

    var prompterLine: ScriptLine? {
        if let r = recording, let n = r.line, r.kind == .words { return project?.line(n) }
        if playing || recording != nil { return currentLine(at: time) }
        return selectedLine.flatMap { project?.line($0) } ?? currentLine(at: time)
    }

    // MARK: - Playback

    func reloadPlayer(muting: ClosedRange<Double>? = nil, forceListen: Listen? = nil) {
        guard let p = project else { player.replaceCurrentItem(with: nil); return }
        let mode = forceListen ?? listen
        Task {
            do {
                let item = try await Playback.item(p, listen: mode, muting: muting, music: withMusic && muting == nil && recording == nil,
                                                   finish: muting == nil && recording == nil)
                player.replaceCurrentItem(with: item)
                await player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func togglePlay() {
        if recording != nil { stop(); return }
        if playing { player.pause(); playing = false; stopPlaybackAt = nil; return }
        if let p = project, time >= p.videoDuration - 0.1 { seek(0) }
        stopPlaybackAt = nil
        player.play()
        playing = true
    }

    func play(line n: Int) {
        guard let p = project, let l = p.line(n), recording == nil else { return }
        let r = ProjectStore.range(p, line: l)
        seek(max(0, r.lowerBound - 0.8))
        stopPlaybackAt = r.upperBound + 0.5
        player.play()
        playing = true
    }

    func seek(_ t: Double) {
        time = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        if t != time { time = t }
        if let r = recording {
            if t >= r.stopAt { stop() }
            return
        }
        if let s = stopPlaybackAt, t >= s {
            player.pause(); playing = false; stopPlaybackAt = nil
        }
        if playing, let p = project, t >= p.videoDuration - 0.02 { playing = false }
    }

    // MARK: - Recording

    func recordFull() {
        guard let p = project else { return }
        record(kind: .full, range: 0...p.videoDuration, label: "Full pass", line: nil, words: nil)
    }

    func redub(line n: Int) {
        guard let p = project, let l = p.line(n) else { return }
        record(kind: .line, range: ProjectStore.range(p, line: l), label: "Line \(n)", line: n, words: nil)
    }

    func redubWords() {
        guard let p = project, let n = selectedLine, let l = p.line(n), let sel = wordSel else { return }
        Task {
            do {
                if p.words == nil { try await transcribe() }
                guard let p = project else { return }
                let r = try ProjectStore.range(p, line: l, words: sel)
                let words = l.words[sel].joined(separator: " ")
                record(kind: .words, range: r, label: "Line \(n): “\(words)”", line: n, words: sel)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func record(kind: Pass.Kind, range: ClosedRange<Double>, label: String, line: Int?, words: ClosedRange<Int>?) {
        guard recording == nil, !micTest.isRecording, let p = project else { return }
        guard let rec = recorder else { message = "No microphone selected"; return }
        micTest.stopPlayback()
        player.pause(); playing = false; stopPlaybackAt = nil
        let playFrom = kind == .full ? 0 : max(0, range.lowerBound - preroll)
        let stopAt = kind == .full ? p.videoDuration - 0.02 : min(p.videoDuration - 0.02, range.upperBound + 0.6)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let file = "\(f.string(from: Date()))-\(kind.rawValue).wav"

        Task {
            do {
                // Full passes record over silence; punches play the take around the gap so you hear the run-up.
                // never the music: the take is the voice alone
                let item = try await Playback.item(p, listen: kind == .full ? .silent : (p.hasComposite ? .composite : .silent),
                                                   muting: kind == .full ? nil : range, music: false)
                player.replaceCurrentItem(with: item)
                try await Playback.waitUntilReady(item)
                time = playFrom
                await player.seek(to: CMTime(seconds: playFrom, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)

                try FileManager.default.createDirectory(at: p.passesDir, withIntermediateDirectories: true)
                let mic = MicrophoneCapture(recorder: rec)
                try mic.start(writingTo: p.passesDir.appendingPathComponent(file))
                capture = mic
                await mic.waitForFirstSample()
                // Start the video on a host-clock instant shortly ahead, so the take's sample 0 maps exactly onto video time.
                let startAt = CMTimeAdd(CaptureClock.now, CMTime(seconds: 0.3, preferredTimescale: 1_000_000_000))
                player.setRate(1, time: CMTime(seconds: playFrom, preferredTimescale: 600), atHostTime: startAt)
                playing = true
                recording = Recording(kind: kind, range: range, label: label, line: line, words: words, file: file,
                                      playFrom: playFrom, startAt: startAt, stopAt: stopAt)
                if let line { selectedLine = line }
            } catch {
                _ = try? capture?.stop()
                capture = nil
                message = error.localizedDescription
                reloadPlayer()
            }
        }
    }

    /// Stops recording (or playback) and lands the pass.
    func stop() {
        guard let r = recording, var p = project, let mic = capture else {
            player.pause(); playing = false; return
        }
        player.pause()
        playing = false
        recording = nil
        capture = nil
        let result = try? mic.stop()
        let secs = result?.duration ?? 0
        let first = result?.firstSampleHostTime ?? 0
        let url = p.passesDir.appendingPathComponent(r.file)
        guard first != 0 else {
            try? FileManager.default.removeItem(at: url)
            message = "No audio arrived from the microphone"
            reloadPlayer()
            return
        }
        let start = CaptureClock.timelinePosition(firstSampleHostTime: first, playbackStartedAt: r.startAt, from: r.playFrom)
        let from = max(r.range.lowerBound, start)
        let to = min(r.range.upperBound, start + secs, p.videoDuration)
        guard to - from > 0.1 else {
            try? FileManager.default.removeItem(at: url)
            message = "Stopped before the punch-in point; nothing replaced"
            reloadPlayer()
            return
        }
        undo.push(p.timeline, "Record \(r.label)")
        p.passes.append(Pass(id: UUID().uuidString, kind: r.kind, file: r.file, start: start, from: from, to: to,
                             label: r.label, created: Date()))
        project = p
        message = String(format: "%@ recorded (%.1f s)", r.label, to - from)
        rebuildAndTranscribe()
    }

    func setPass(_ id: String, enabled: Bool) {
        guard var p = project, let i = p.passes.firstIndex(where: { $0.id == id }) else { return }
        undo.push(p.timeline, enabled ? "Enable Take" : "Disable Take")
        p.passes[i].enabled = enabled
        project = p
        rebuildAndTranscribe()
    }

    func deletePass(_ id: String) {
        guard var p = project, let i = p.passes.firstIndex(where: { $0.id == id }) else { return }
        undo.push(p.timeline, "Delete Take")
        let pass = p.passes.remove(at: i)
        TakeFiles.setAside(pass.file, in: p)
        project = p
        rebuildAndTranscribe()
    }

    private func rebuildAndTranscribe() {
        guard let p = project else { return }
        busy = "Building take…"
        Task {
            do {
                let built = try await Task.detached { () -> Project in
                    var q = p
                    try ProjectStore.rebuild(&q)
                    return q
                }.value
                project = built
                seenStamp = ProjectStore.modified(built.id)
                busy = nil
                recomputeFit()
                listen = .composite
                reloadPlayer()
                if built.hasComposite && Transcriber.modelURL != nil { try await transcribe() }
            } catch {
                busy = nil
                message = error.localizedDescription
            }
        }
    }

    func transcribe() async throws {
        guard let p = project else { return }
        busy = "Transcribing…"
        defer { busy = nil }
        let done = try await Task.detached { () -> Project in
            var q = p
            try ProjectStore.transcribe(&q)
            return q
        }.value
        // Keep any text edits made while whisper ran.
        var merged = done
        if let cur = project { merged.lines = cur.lines }
        project = merged
        persist()
        recomputeFit()
    }

    func loadReferenceIfNeeded() {
        guard let p = project, p.referenceWords == nil, p.referencePath != nil, Transcriber.modelURL != nil else { return }
        Task {
            guard let words = try? await Task.detached(operation: { try await ProjectStore.referenceWords(p) }).value,
                  var cur = project, cur.id == p.id else { return }
            cur.referenceWords = words
            project = cur
            persist()
        }
    }

    // MARK: - Mic test

    private var currentPreset: Preset { Preset.all.first { $0.name == presetName } ?? Preset.all[0] }
    private func settings(_ preset: Preset) -> ChainSettings {
        var s = preset.settings.withOutput(lufs: outputLUFS)
        s.plosiveEnabled = plosives
        s.plosiveReductionDb = plosiveAmount
        s.plosiveSensitivity = plosiveSensitivity
        if s.gapSilence > 0 { s.gapSilence = gapSilence }
        if s.studioEnabled {
            s.studioEnabled = studio
            s.studioTone = studioTone; s.warmth = warmth; s.room = room
        }
        return s
    }

    /// What processing would run now (the preset with output loudness and plosive choices), and whether the processed
    /// file already came from exactly that and the current takes (so processing again would change nothing).
    func processingSignature(_ presetName: String) -> String? {
        guard let p = project, let preset = Preset.all.first(where: { $0.name == presetName }) else { return nil }
        let take = ((try? FileManager.default.attributesOfItem(atPath: p.compositeURL.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(preset.name)|\(take)|v\(Processor.version)|" + settings(preset).signatureJSON
    }
    func alreadyProcessed(_ presetName: String) -> Bool {
        guard let p = project, p.processedIsCurrent, let sig = processingSignature(presetName),
              let done = try? String(contentsOf: p.processedURL.appendingPathExtension("settings"), encoding: .utf8) else { return false }
        return done == sig
    }

    /// Called when the output loudness slider is released: remember it, and re-render whatever was already processed.
    func outputLoudnessChanged() {
        UserDefaults.standard.set(outputLUFS, forKey: "outputLUFS")
        if var p = project, p.outputLUFS != outputLUFS {
            p.outputLUFS = outputLUFS
            project = p
            persist()
        }
        if micTest.hasClip { reprocessMicTest() }
        if let p = project, p.processedIsCurrent, busy == nil { process(presetName: presetName) }
    }

    func toggleMicTest() {
        if micTest.isRecording { micTest.finish(preset: currentPreset, settings: settings(currentPreset)); return }
        guard recording == nil else { return }
        guard let rec = recorder else { message = "No microphone selected"; return }
        player.pause(); playing = false
        micTest.start(rec, preset: currentPreset, settings: settings(currentPreset))
    }

    func reprocessMicTest() { micTest.process(preset: currentPreset, settings: settings(currentPreset)) }

    // MARK: - Polish & export

    /// Process the takes. It always starts from the raw takes (never from processed audio, so nothing is processed
    /// twice), and does nothing when the processed file already came from these takes and these settings.
    func process(presetName: String) {
        guard var p = project, p.hasComposite, let preset = Preset.all.first(where: { $0.name == presetName }) else { return }
        if alreadyProcessed(presetName) { message = "Already processed with these settings (from your raw takes)"; return }
        let signature = processingSignature(presetName)
        p.preset = preset.name
        p.outputLUFS = outputLUFS
        project = p
        persist()
        busy = "Processing…"
        let chain = settings(preset)
        Task {
            do {
                let level = try await Task.detached {
                    let out = try VoiceChainEffect(settings: chain).process(try AudioIO.load(p.compositeURL))
                    try AudioIO.save(out, to: p.processedURL, format: .pcm24)
                    try? signature?.write(to: p.processedURL.appendingPathExtension("settings"), atomically: true, encoding: .utf8)
                    return Analysis.of(out)
                }.value
                busy = nil
                processedLevel = level
                message = String(format: "Processed with \(preset.name): %.1f LUFS, peak %.1f dBFS", level.lufs, level.peakDb)
                objectWillChange.send()
                listen = .processed
                reloadPlayer()
            } catch {
                busy = nil
                message = error.localizedDescription
            }
        }
    }

}

/// Builds what the player plays: the silent video plus whichever audio is being auditioned.
@MainActor
enum Playback {
    /// `finish`: play the finished mix (master level, and the music when `music`) instead of the bare take.
    static func item(_ p: Project, listen: AppState.Listen, muting: ClosedRange<Double>?, music: Bool = false, finish: Bool = false) async throws -> AVPlayerItem {
        if listen == .reference, let ref = p.referencePath { return AVPlayerItem(url: URL(fileURLWithPath: ref)) }
        // The picture as Booth shows it: as-is, or rendered when the project needs it (a Stage look, an edit).
        let vo = try VoiceOverCompositor.forProject(p, preview: true)
        let built = try await CompositionBuilder.build(p, compositor: vo, renderSize: vo.renderSize)
        let comp = built.composition
        func make(_ asset: AVAsset) -> AVPlayerItem {
            let it = AVPlayerItem(asset: asset)
            if !vo.passthroughVideo, let v = built.videoComposition?.mutableCopy() as? AVMutableVideoComposition {
                v.instructions = [built.instruction(p, compositor: vo)]
                it.videoComposition = v
            }
            return it
        }
        let dur = CompositionBuilder.cm(p.videoDuration)
        var audioURL: URL? = switch listen {
        case .composite: p.hasComposite ? p.compositeURL : nil
        case .processed: p.processedIsCurrent ? p.processedURL : (p.hasComposite ? p.compositeURL : nil)
        default: nil
        }
        // the take as it'll be exported: finished (master level) with the music balanced against this take
        if finish, muting == nil, let take = audioURL,
           let mixed = try? await Task.detached(operation: { try MusicMix.playbackMix(p, voice: take, music: music) }).value {
            audioURL = mixed
        } else if music, listen != .reference, FinishSettings.of(p).music.sourceID != nil,
           let bed = try? await Task.detached(operation: { try MusicMix.playbackBed(p, ducked: listen != .silent) }).value {
            let a = AVURLAsset(url: bed)
            if let at = try? await a.loadTracks(withMediaType: .audio).first,
               let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let aDur = try await a.load(.duration)
                try? ct.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(aDur, dur)), of: at, at: .zero)
            }
        }
        let item: AVPlayerItem
        if let audioURL {
            let a = AVURLAsset(url: audioURL)
            if let at = try await a.loadTracks(withMediaType: .audio).first,
               let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let aDur = try await a.load(.duration)
                try ct.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(aDur, dur)), of: at, at: .zero)
                item = make(comp)
                if let muting {
                    let params = AVMutableAudioMixInputParameters(track: ct)
                    params.setVolume(1, at: .zero)
                    params.setVolume(0, at: CMTime(seconds: muting.lowerBound, preferredTimescale: 48000))
                    params.setVolume(1, at: CMTime(seconds: muting.upperBound, preferredTimescale: 48000))
                    let mix = AVMutableAudioMix()
                    mix.inputParameters = [params]
                    item.audioMix = mix
                }
                return item
            }
        }
        return make(comp)
    }

    static func waitUntilReady(_ item: AVPlayerItem) async throws {
        for _ in 0..<400 {
            switch item.status {
            case .readyToPlay: return
            case .failed: throw item.error ?? VideoError.readFailed("player")
            default: try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }
}
