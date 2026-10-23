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
    @Published var scriptsDir = ProjectStore.scriptsDir
    @Published var scripts: [URL] = []
    @Published var projectIDs: Set<String> = []
    @Published var project: Project?
    @Published var presetName = "SM57"
    /// Output loudness for processing (LUFS). Saved with the project; the last value is the default for new ones.
    @Published var outputLUFS = UserDefaults.standard.object(forKey: "outputLUFS") as? Double ?? -14
    /// Loudness and peak of the project's processed audio, once it's been processed this session.
    @Published var processedLevel: Analysis?
    private var seenStamp: Date?
    private var saveTask: Task<Void, Never>?

    // MARK: Playback
    let player = AVPlayer()
    @Published var time: Double = 0
    @Published var playing = false
    @Published var listen: Listen = .composite { didSet { if oldValue != listen { reloadPlayer() } } }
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
    @Published var busy: String?
    @Published var message: String?
    @Published var fits: [Int: ProjectStore.LineFit] = [:]

    private var timers: [Timer] = []

    init() {
        refreshDevices()
        Devices.observe { [weak self] in Task { @MainActor in self?.refreshDevices() } }
        refreshScripts()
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
        if let last = UserDefaults.standard.string(forKey: "lastProject"), let p = ProjectStore.load(last) {
            show(p)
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

    func refreshScripts() {
        scripts = ProjectStore.availableScripts(in: scriptsDir)
        projectIDs = Set(ProjectStore.list().map(\.id))
    }

    func chooseScriptsFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = scriptsDir
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ProjectStore.setScriptsDir(url)
        scriptsDir = url
        refreshScripts()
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
                let p = try await ProjectStore.open(script: script)
                try ProjectStore.save(p)
                show(p)
                refreshScripts()
                loadReferenceIfNeeded()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func show(_ p: Project) {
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
        if let fresh = ProjectStore.load(p.id) {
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
                try ProjectStore.save(p)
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
        guard let p = project else { return }
        do {
            try ScriptParser.writeBack(p.lines, to: URL(fileURLWithPath: p.scriptPath))
            message = "Saved edits to \(URL(fileURLWithPath: p.scriptPath).lastPathComponent)"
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
                let item = try await Playback.item(p, listen: mode, muting: muting)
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
                let item = try await Playback.item(p, listen: kind == .full ? .silent : (p.hasComposite ? .composite : .silent),
                                                   muting: kind == .full ? nil : range)
                player.replaceCurrentItem(with: item)
                try await Playback.waitUntilReady(item)
                time = playFrom
                await player.seek(to: CMTime(seconds: playFrom, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)

                try FileManager.default.createDirectory(at: p.passesDir, withIntermediateDirectories: true)
                try rec.startRecording(to: p.passesDir.appendingPathComponent(file))
                for _ in 0..<200 where rec.firstSampleHostTime == 0 {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                // Start the video on a host-clock instant shortly ahead, so the take's sample 0 maps exactly onto video time.
                let startAt = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.3, preferredTimescale: 1_000_000_000))
                player.setRate(1, time: CMTime(seconds: playFrom, preferredTimescale: 600), atHostTime: startAt)
                playing = true
                recording = Recording(kind: kind, range: range, label: label, line: line, words: words, file: file,
                                      playFrom: playFrom, startAt: startAt, stopAt: stopAt)
                if let line { selectedLine = line }
            } catch {
                _ = try? rec.stopRecording()
                message = error.localizedDescription
                reloadPlayer()
            }
        }
    }

    /// Stops recording (or playback) and lands the pass.
    func stop() {
        guard let r = recording, var p = project, let rec = recorder else {
            player.pause(); playing = false; return
        }
        player.pause()
        playing = false
        recording = nil
        let secs = (try? rec.stopRecording()) ?? 0
        let first = rec.firstSampleHostTime
        let url = p.passesDir.appendingPathComponent(r.file)
        guard first != 0 else {
            try? FileManager.default.removeItem(at: url)
            message = "No audio arrived from the microphone"
            reloadPlayer()
            return
        }
        let firstT = CMClockMakeHostTimeFromSystemUnits(first)
        let start = r.playFrom + CMTimeGetSeconds(CMTimeSubtract(firstT, r.startAt))
        let from = max(r.range.lowerBound, start)
        let to = min(r.range.upperBound, start + secs, p.videoDuration)
        guard to - from > 0.1 else {
            try? FileManager.default.removeItem(at: url)
            message = "Stopped before the punch-in point; nothing replaced"
            reloadPlayer()
            return
        }
        p.passes.append(Pass(id: UUID().uuidString, kind: r.kind, file: r.file, start: start, from: from, to: to,
                             label: r.label, created: Date()))
        project = p
        message = String(format: "%@ recorded (%.1f s)", r.label, to - from)
        rebuildAndTranscribe()
    }

    func setPass(_ id: String, enabled: Bool) {
        guard var p = project, let i = p.passes.firstIndex(where: { $0.id == id }) else { return }
        p.passes[i].enabled = enabled
        project = p
        rebuildAndTranscribe()
    }

    func deletePass(_ id: String) {
        guard var p = project, let i = p.passes.firstIndex(where: { $0.id == id }) else { return }
        let pass = p.passes.remove(at: i)
        try? FileManager.default.trashItem(at: p.passesDir.appendingPathComponent(pass.file), resultingItemURL: nil)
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
    private func settings(_ preset: Preset) -> ChainSettings { preset.settings.withOutput(lufs: outputLUFS) }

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

    func process(presetName: String) {
        guard var p = project, p.hasComposite, let preset = Preset.all.first(where: { $0.name == presetName }) else { return }
        p.preset = preset.name
        p.outputLUFS = outputLUFS
        project = p
        persist()
        busy = "Processing…"
        let chain = settings(preset)
        Task {
            do {
                let level = try await Task.detached {
                    let out = try Processor.run(try AudioIO.load(p.compositeURL), settings: chain)
                    try AudioIO.save(out, to: p.processedURL, format: .pcm24)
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

    func exportVideo() {
        guard let p = project, p.hasComposite else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ExportPaths.defaultURL(p).lastPathComponent
        panel.directoryURL = ExportPaths.defaultURL(p).deletingLastPathComponent()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let take = p.processedIsCurrent ? p.processedURL : p.compositeURL
        busy = "Exporting… 0%"
        Task {
            do {
                try await Export.run(videoURL: p.videoURL, takeURL: take, to: dest, options: ExportOptions()) { f in
                    Task { @MainActor [weak self] in self?.busy = "Exporting… \(Int(f * 100))%" }
                }
                busy = nil
                message = "Exported \(dest.lastPathComponent)" + (p.processedIsCurrent ? "" : " (unprocessed take)")
                NSWorkspace.shared.activateFileViewerSelecting([dest])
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
    static func item(_ p: Project, listen: AppState.Listen, muting: ClosedRange<Double>?) async throws -> AVPlayerItem {
        if listen == .reference, let ref = p.referencePath { return AVPlayerItem(url: URL(fileURLWithPath: ref)) }
        let video = AVURLAsset(url: p.videoURL)
        let comp = AVMutableComposition()
        let dur = try await video.load(.duration)
        if let vt = try await video.loadTracks(withMediaType: .video).first,
           let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try ct.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vt, at: .zero)
            ct.preferredTransform = try await vt.load(.preferredTransform)
        }
        let audioURL: URL? = switch listen {
        case .composite: p.hasComposite ? p.compositeURL : nil
        case .processed: p.processedIsCurrent ? p.processedURL : (p.hasComposite ? p.compositeURL : nil)
        default: nil
        }
        let item: AVPlayerItem
        if let audioURL {
            let a = AVURLAsset(url: audioURL)
            if let at = try await a.loadTracks(withMediaType: .audio).first,
               let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let aDur = try await a.load(.duration)
                try ct.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(aDur, dur)), of: at, at: .zero)
                item = AVPlayerItem(asset: comp)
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
        return AVPlayerItem(asset: comp)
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
