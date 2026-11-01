import AppKit
import AVFoundation
import SwiftUI

// The music part of the shared finishing panel (Booth, Stage, Cutting Room): where the bed comes from (made here,
// the user's library, or a free search), how it sits under the voice, and a report and preview to check it.

// MARK: - AppState glue

extension AppState {
    /// Make a bed for the open project (its length, sections and speech from the lines) and use it.
    func generateMusic(_ base: MusicSpec) {
        guard let p0 = project else { return }
        let spec = MusicMix.spec(for: p0, base: base)
        let dir = p0.dir.appendingPathComponent("music", isDirectory: true)
        busy = "Making music…"
        Task {
            do {
                _ = try await Task.detached { try MusicGenerator.file(spec, in: dir) }.value
                guard var p = project, p.id == p0.id else { busy = nil; return }
                try await MusicMix.useGenerated(spec, in: &p)
                project = p
                persist()
                musicChanged()
                message = "Music: \(spec.summary)"
            } catch {
                message = "Music: \(error.localizedDescription)"
            }
            busy = nil
        }
    }

    func useMusicFile(_ url: URL, bpm: Double? = nil) {
        guard var p = project else { return }
        Task {
            do {
                try await MusicMix.use(url, in: &p, bpm: bpm)
                project = p
                persist()
                musicChanged()
                message = "Music: \(url.deletingPathExtension().lastPathComponent)"
            } catch {
                message = "Music: \(error.localizedDescription)"
            }
        }
    }

    /// A section of a YouTube video's sound, looped under the film.
    func useYouTube(_ url: String, start: Double, length: Double) {
        guard var p = project else { return }
        busy = "Getting the YouTube section…"
        Task {
            do {
                try await MusicMix.useYouTube(url, start: start, length: length, in: &p)
                project = p
                persist()
                musicChanged()
                message = "Music: \(FinishSettings.of(p).music.youtube?.title ?? "YouTube"), looped"
            } catch {
                message = error.localizedDescription
            }
            busy = nil
        }
    }

    func downloadAndUseMusic(_ hit: MusicHit, allowAttribution: Bool) {
        busy = "Downloading \(hit.title)…"
        Task {
            do {
                let url = try await MusicLibrary.download(hit, allowAttribution: allowAttribution)
                busy = nil
                useMusicFile(url)
            } catch {
                busy = nil
                message = "Music: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Model

@MainActor
final class MusicPanelModel: ObservableObject {
    enum Source: String, CaseIterable, Identifiable { case generate = "Make", library = "Yours", search = "Free", youtube = "YouTube"; var id: String { rawValue } }

    @Published var source = Source.generate
    @Published var owner = MusicKeep.owner
    /// "Kept" once this music is in the library (cleared when the music changes).
    @Published var kept: String?

    @MainActor func keep(_ state: AppState) {
        guard let p = state.project else { return }
        kept = "Keeping…"
        Task { @MainActor in
            do {
                let u = try await MusicKeep.keep(p)
                kept = "Kept"
                state.message = "Kept \(u.deletingPathExtension().lastPathComponent) in the library"
                loadLibrary()
            } catch { kept = nil; state.message = error.localizedDescription }
        }
    }
    @Published var spec = MusicSpec()
    @Published var tracks: [LibraryTrack] = []
    @Published var loadingLibrary = false
    @Published var query = "calm ambient piano"
    @Published var allowAttribution = false
    @Published var hits: [MusicHit] = []
    @Published var searching = false
    /// nil = every provider (Jamendo only with its key)
    @Published var provider: MusicProvider? = .openverse
    @Published var ytURL = ""
    @Published var ytStart = "0:00"
    @Published var ytLength = 45.0
    @Published var error: String?
    @Published var playing: String?
    @Published var report: MixReport?
    @Published var checking = false
    private var player: AVPlayer?

    func loadLibrary() {
        loadingLibrary = true
        Task {
            let t = await Task.detached { MusicLibrary.index() }.value
            tracks = t
            loadingLibrary = false
        }
    }

    func search() {
        searching = true
        error = nil
        let q = query, by = allowAttribution
        let which = provider.map { [$0] } ?? MusicProvider.allCases.filter { $0 != .jamendo || MusicProvider.jamendoClientID != nil }
        Task {
            var out: [MusicHit] = [], failed: [String] = []
            for pr in which {
                do { out += try await pr.search(q, allowAttribution: by, count: which.count > 1 ? 6 : 12) }
                catch { failed.append(pr == .jamendo && MusicProvider.jamendoClientID == nil ? "Jamendo needs a client id" : "\(pr.title): \(error.localizedDescription)") }
            }
            hits = out
            self.error = failed.isEmpty ? nil : failed.joined(separator: " · ")
            if out.isEmpty && failed.isEmpty && !by && provider == .ccmixter { self.error = "ccMixter is CC BY only: turn on Include CC BY" }
            searching = false
        }
    }

    func toggle(_ id: String, url: URL) {
        if playing == id { stop(); return }
        player = AVPlayer(url: url)
        player?.play()
        playing = id
    }

    func stop() { player?.pause(); player = nil; playing = nil }

    func check(_ state: AppState) {
        guard let p = state.project else { return }
        checking = true
        Task {
            report = try? await Task.detached { try MusicMix.report(p) }.value
            checking = false
        }
    }

    func listen(_ state: AppState) {
        guard let p = state.project else { return }
        if playing == "mix" { stop(); return }
        let from = max(0, state.time - 2)
        checking = true
        Task {
            do {
                let url = try await Task.detached { try MusicMix.preview(p, from: from, to: from + 15) }.value
                toggle("mix", url: url)
            } catch { self.error = error.localizedDescription }
            checking = false
        }
    }
}

// MARK: - View

struct MusicSection: View {
    @EnvironmentObject var state: AppState
    @StateObject private var model = MusicPanelModel()

    private func bind<T>(_ kp: WritableKeyPath<FinishSettings, T>) -> Binding<T> {
        Binding(get: { state.finish[keyPath: kp] }, set: { v in state.updateFinish { $0[keyPath: kp] = v } })
    }

    private func specBind<T>(_ kp: WritableKeyPath<MusicSpec, T>) -> Binding<T> {
        Binding(get: { model.spec[keyPath: kp] }, set: { model.spec[keyPath: kp] = $0 })
    }

    var body: some View {
        let s = state.finish
        if let id = s.music.sourceID, let src = state.project?.timeline.source(id) {
            current(s, name: s.music.generated?.summary ?? URL(fileURLWithPath: src.path).deletingPathExtension().lastPathComponent)
        }
        Picker("Music", selection: $model.source) {
            ForEach(MusicPanelModel.Source.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        switch model.source {
        case .generate: generate(s)
        case .library: library
        case .search: search
        case .youtube: youtube
        }
        if let e = model.error { Text(e).font(.caption).foregroundStyle(.red) }
    }

    // The bed in use and how it sits under the voice.
    @ViewBuilder private func current(_ s: FinishSettings, name: String) -> some View {
        HStack {
            Image(systemName: "music.note")
            Text(name).lineLimit(1)
            Spacer()
            Button { state.removeMusic() } label: { Image(systemName: "trash") }.buttonStyle(.borderless).help("Remove the music")
        }
        if let c = state.project?.credits.first(where: { $0.role == "music" }) {
            Text("Credit: \(c.attribution)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        Toggle("Balance against the voice", isOn: bind(\.music.autoBalance))
            .help("Sets the music from the voice's loudness while speaking, so it sits the same way in every project")
        if s.music.autoBalance {
            LabeledSlider("Music under voice", value: bind(\.music.bedDb), range: -26 ... -2, format: "%.0f LU")
                .help("How far under your voice the music sits while you speak, as you hear it (−12 is a full, clear balance); it comes back up in the pauses. Higher = louder music")
        } else {
            LabeledSlider("Music level", value: bind(\.music.gainDb), range: -40 ... -6, format: "%.0f dB")
        }
        Toggle("Duck under the voice", isOn: bind(\.music.duck.enabled))
        if s.music.duck.enabled {
            LabeledSlider("Louder in pauses by", value: bind(\.music.duck.depthDb), range: 0...15, format: "%.0f dB")
                .help("How much the music rises when nobody is speaking (0 keeps it at the level it has under the voice)")
            LabeledSlider("Duck in", value: bind(\.music.duck.attack), range: 0.05...0.6, format: "%.2f s")
            LabeledSlider("Recover", value: bind(\.music.duck.release), range: 0.2...3, format: "%.1f s")
            LabeledSlider("Make room for words", value: bind(\.music.duck.speechBandDb), range: 0...9, format: "%.0f dB")
                .help("While you speak, the music's speech band (300 Hz–4 kHz) goes down this much more, so it can stay full and loud without covering words")
        }
        LabeledSlider("Clear the voice band", value: bind(\.music.voiceDipDb), range: -6...0, format: "%.1f dB")
            .help("A gentle dip around 3 kHz on the music, where speech is clearest")
        LabeledSlider("Master", value: bind(\.masterLUFS), range: FinishSettings.masterRange, format: "%.0f LUFS")
            .help("The finished mix's loudness: −14 is what YouTube and most platforms play at; louder is pushed into the −1 dBTP peak guard")
        LabeledSlider("Music fade in", value: bind(\.music.fadeIn), range: 0...5, format: "%.1f s")
        LabeledSlider("Music fade out", value: bind(\.music.fadeOut), range: 0...8, format: "%.1f s")
        if s.music.generated == nil && s.music.youtube == nil {
            LabeledSlider("Start into the track", value: bind(\.music.startOffset), range: 0...300, format: "%.0f s")
            Toggle("Loop to length", isOn: bind(\.music.loop))
            if s.music.loop {
                Toggle("Loop just a section", isOn: Binding(get: { state.finish.music.loopLength != nil },
                                                           set: { on in state.updateFinish { $0.music.loopLength = on ? 30 : nil } }))
                if s.music.loopLength != nil {
                    LabeledSlider("Section length", value: Binding(get: { state.finish.music.loopLength ?? 30 }, set: { v in state.updateFinish { $0.music.loopLength = v } }),
                                  range: 4...240, format: "%.0f s")
                }
            }
        }
        if s.music.loop {
            LabeledSlider("Crossfade at the loop", value: bind(\.music.loopCrossfade), range: 0.01...3, format: "%.2f s")
                .help("Longer hides the seam when a section of a song repeats")
        }
        let len = max(1, state.project?.videoDuration ?? 60)
        LabeledSlider("Music comes in at", value: bind(\.music.startAt), range: 0...len, format: "%.1f s")
        LabeledSlider("Music stops at", value: Binding(get: { state.finish.music.endAt ?? len }, set: { v in state.updateFinish { $0.music.endAt = v >= len - 0.05 ? nil : v } }),
                      range: 0...len, format: "%.1f s")
        LabeledSlider("Tone", value: bind(\.music.toneDb), range: -9...4, format: "%+.1f dB")
            .help("Darker (−) or brighter (+) above about 5 kHz")
        LabeledSlider("Stereo width", value: bind(\.music.width), range: 0...1.5, format: "%.2f")
            .help("0 mono, 1 as recorded, up to 1.5 wider")
        HStack {
            Button(model.checking ? "Checking…" : "Check the Mix") { model.check(state) }.disabled(model.checking)
            Button(model.playing == "mix" ? "Stop" : "Listen (15 s)") { model.listen(state) }.disabled(model.checking && model.playing != "mix")
                .help("The finished mix from just before the playhead")
        }
        if let r = model.report {
            Text(r.brief).font(.caption.monospacedDigit()).foregroundStyle(r.masking ? Color.orange : Color.secondary)
                .textSelection(.enabled)
        }
        Divider()
    }

    @ViewBuilder private func generate(_ s: FinishSettings) -> some View {
        Picker("Mood", selection: specBind(\.mood)) {
            ForEach(MusicMood.allCases) { Text($0.title).tag($0) }
        }
        LabeledSlider("Tempo", value: Binding(get: { model.spec.tempo ?? model.spec.resolved.tempo }, set: { model.spec.tempo = $0 }),
                      range: 60...140, format: "%.0f bpm")
        LabeledSlider("Energy", value: specBind(\.intensity), range: 0.2...1, format: "%.2f")
        Toggle("Light percussion", isOn: Binding(get: { model.spec.resolved.drums }, set: { model.spec.drums = $0 }))
        HStack {
            Text("Variation \(model.spec.seed)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            Button("Another") { model.spec.seed = model.spec.seed &+ 1; model.kept = nil }
            Button(s.music.generated == nil ? "Make Music" : "Remake") { state.generateMusic(model.spec) }
                .disabled(state.project == nil || state.busy != nil)
        }
        if s.music.generated != nil {
            HStack {
                Button(model.kept ?? "Keep in Library") { model.keep(state) }
                    .disabled(model.kept != nil)
                    .help("Save this music to the library, so any project can use it (tagged as yours, no credit needed)")
                Spacer()
            }
        }
        HStack {
            Text("Copyright of").font(.caption).foregroundStyle(.secondary)
            TextField("Owner", text: $model.owner).textFieldStyle(.roundedBorder)
                .onSubmit { MusicKeep.owner = model.owner }
                .onChange(of: model.owner) { _, v in MusicKeep.owner = v }
        }
        .help("Music made here belongs to this name; kept tracks carry it in their tags")
        Text("Made here, so it's yours to use anywhere. It follows the project's length and swells into each new section of the script.")
            .font(.caption).foregroundStyle(.secondary)
            .onAppear { if let g = s.music.generated { model.spec = g } }
    }

    @ViewBuilder private var library: some View {
        HStack {
            Text(model.loadingLibrary ? "Reading the library…" : "\(model.tracks.count) tracks").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Add Folder…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true; panel.canChooseFiles = false
                if panel.runModal() == .OK, let u = panel.url { MusicLibrary.addFolder(u); model.loadLibrary() }
            }
            Button("Choose File…") { state.chooseMusic() }
        }
        .onAppear { if model.tracks.isEmpty { model.loadLibrary() } }
        ForEach(model.tracks.prefix(40)) { t in
            HStack {
                Button { model.toggle(t.id, url: URL(fileURLWithPath: t.path)) } label: {
                    Image(systemName: model.playing == t.id ? "stop.fill" : "play.fill")
                }.buttonStyle(.borderless)
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.name).lineLimit(1)
                    Text([ScriptParser.format(t.duration), t.bpm.map { "\(Int($0)) bpm" }, t.license.map { $0.uppercased() }]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Use") { model.stop(); state.useMusicFile(URL(fileURLWithPath: t.path), bpm: t.bpm) }
            }
        }
    }

    @ViewBuilder private var search: some View {
        HStack {
            TextField("mood, instrument, style", text: $model.query).onSubmit { model.search() }
            Button(model.searching ? "…" : "Search") { model.search() }.disabled(model.searching)
        }
        Picker("From", selection: $model.provider) {
            ForEach(MusicProvider.allCases) { Text($0.title).tag(Optional($0)) }
            Text("Everywhere").tag(MusicProvider?.none)
        }
        Toggle("Include CC BY (credited)", isOn: $model.allowAttribution)
            .help("Off: only CC0 and public-domain tracks. On: CC BY too, with the credit kept and written beside every export")
        ForEach(model.hits) { h in
            HStack {
                Button { if let u = URL(string: h.url) { model.toggle(h.id, url: u) } } label: {
                    Image(systemName: model.playing == h.id ? "stop.fill" : "play.fill")
                }.buttonStyle(.borderless)
                VStack(alignment: .leading, spacing: 1) {
                    Text(h.title).lineLimit(1)
                    Text([h.creator, h.duration.map { ScriptParser.format($0) }, h.license == "pdm" ? "public domain" : "CC \(h.license.uppercased())", h.source]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Use") { model.stop(); state.downloadAndUseMusic(h, allowAttribution: model.allowAttribution) }
            }
        }
        Text("Free music from Openverse, ccMixter, the Internet Archive's netlabels and Jamendo (with its free client id). CC0 and public domain need no credit; CC BY is credited beside every export.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var youtube: some View {
        TextField("YouTube link", text: $model.ytURL)
            .onAppear { if let d = state.project?.videoDuration, d > 0, model.ytLength == 45 { model.ytLength = min(600, d.rounded(.up)) } }
        HStack {
            TextField("Start (m:ss)", text: $model.ytStart).frame(width: 90)
            LabeledSlider("Length", value: $model.ytLength, range: 4...600, format: "%.0f s")
        }
        HStack {
            Spacer()
            Button("Use This Section") {
                let parts = model.ytStart.split(separator: ":").compactMap { Double($0) }
                let start = parts.reduce(0) { $0 * 60 + $1 }
                state.useYouTube(model.ytURL.trimmingCharacters(in: .whitespaces), start: start, length: model.ytLength)
            }
            .disabled(model.ytURL.isEmpty || state.project == nil || state.busy != nil || YouTubeMusic.tool == nil)
        }
        Text(YouTubeMusic.tool == nil ? "Needs yt-dlp (brew install yt-dlp)." :
             "That section of the video's sound plays under the film; if the film is longer, it loops with a crossfade at each repeat. Length starts at the film's length. Use only music you have the rights to; the source is kept as a credit.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
