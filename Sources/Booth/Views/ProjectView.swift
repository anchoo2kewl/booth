import SwiftUI

struct ProjectView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VSplitView {
            HStack(spacing: 0) {
                VideoView(player: state.player)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(Color.black)
                PrompterView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minHeight: 260, idealHeight: 340)
            .background(Color.black)

            VStack(spacing: 0) {
                TransportBar()
                Divider()
                HStack(spacing: 0) {
                    LinesView()
                    Divider()
                    Inspector().frame(width: 340)
                }
            }
            .frame(minHeight: 320)
        }
        .navigationTitle(state.project?.id ?? "Booth")
    }
}

// MARK: - Transport

struct TransportBar: View {
    @EnvironmentObject var state: AppState
    @StateObject private var scrubbing = LocalState(false)
    @StateObject private var scrub = LocalState(0.0)

    var body: some View {
        let dur = state.project?.videoDuration ?? 1
        HStack(spacing: 12) {
            Button { state.togglePlay() } label: {
                Image(systemName: state.playing && state.recording == nil ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .help("Play / pause (⌘↩)")
            .disabled(state.recording != nil)

            if let r = state.recording {
                Button { state.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .tint(.red).buttonStyle(.borderedProminent)
                Circle().fill(.red).frame(width: 10, height: 10)
                Text(state.time < r.range.lowerBound
                     ? String(format: "Punch in %.1f s · %@", r.range.lowerBound - state.time, r.label)
                     : "Recording · \(r.label)")
                    .font(.callout.weight(.medium))
            } else {
                Button { state.recordFull() } label: { Label("Record full pass", systemImage: "record.circle") }
                    .help("Plays the silent video from the start and records you over all of it (⇧⌘R)")
            }

            Slider(value: Binding(get: { scrubbing.value ? scrub.value : state.time }, set: { scrub.value = $0 }), in: 0...max(dur, 0.1)) { editing in
                scrubbing.value = editing
                if !editing { state.seek(scrub.value) }
            }
            .disabled(state.recording != nil)

            Text("\(ScriptParser.format(state.time)) / \(ScriptParser.format(dur))")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)

            Picker("", selection: $state.listen) {
                ForEach(AppState.Listen.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 330)
            .disabled(state.recording != nil)

            if state.finish.music.sourceID != nil {
                Toggle(isOn: $state.withMusic) { Label("Music", systemImage: state.withMusic ? "music.note" : "speaker.slash") }
                    .toggleStyle(.button)
                    .disabled(state.recording != nil)
                    .help(state.recording != nil ? "Recording is always without music" : "Play back with the music under your take, as it'll be mixed (recording never plays it)")
                MusicLevelSlider()
                    .disabled(state.recording != nil)
                MasterLevelSlider()
                    .disabled(state.recording != nil)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}

// MARK: - Lines

struct LinesView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let p = state.project {
            VStack(spacing: 0) {
                if p.lines.isEmpty {
                    NoLinesView()
                } else {
                    ScrollViewReader { proxy in
                        List(selection: $state.selectedLine) {
                            ForEach(p.lines) { l in
                                LineRow(line: l, fit: state.fits[l.n], live: state.currentLine(at: state.time)?.n == l.n && (state.playing || state.recording != nil))
                                    .tag(l.n)
                                    .id(l.n)
                            }
                        }
                        .onChange(of: state.selectedLine) { _, _ in state.wordSel = nil }
                        .onChange(of: state.currentLine(at: state.time)?.n) { _, n in
                            if let n, state.playing || state.recording != nil { withAnimation { proxy.scrollTo(n, anchor: .center) } }
                        }
                    }
                }
                Divider()
                LineToolbar()
            }
        }
    }
}

/// Add, split, merge, delete and time lines. Times come from the playhead, like marking in and out.
struct LineToolbar: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        let sel = state.selectedLine.flatMap { state.project?.line($0) }
        let isLast = sel != nil && sel?.n == state.project?.lines.last?.n
        HStack(spacing: 6) {
            Button { state.addLine() } label: { Label("Add", systemImage: "plus") }
                .help("Add a line at the playhead (⇧⌘N)")
            Button { state.splitLine() } label: { Label("Split", systemImage: "scissors") }
                .disabled((sel?.words.count ?? 0) < 2)
                .help("Split the selected line in two: before the picked word, else at the sentence break nearest the middle (⇧⌘K)")
            Button { state.mergeLine() } label: { Label("Merge", systemImage: "arrow.triangle.merge") }
                .disabled(sel == nil || isLast)
                .help("Merge the selected line with the next one (⇧⌘J)")
            Button { state.deleteLine() } label: { Label("Delete", systemImage: "trash") }
                .disabled(sel == nil)
                .help("Delete the selected line")
            Divider().frame(height: 16)
            Button { state.markLine(start: true) } label: { Label("Start", systemImage: "arrow.right.to.line") }
                .disabled(sel == nil)
                .help("Set the selected line's start to the playhead (⌘[)")
            Button { state.markLine(start: false) } label: { Label("Finish", systemImage: "arrow.left.to.line") }
                .disabled(sel == nil)
                .help("Set the selected line's finish to the playhead (⌘])")
            Spacer()
            Menu {
                Button("Import Lines…") { state.importLinesPanel() }
                Button("Paste Lines…") { state.showPasteLines = true }
                Button("Draft From the Video's Speech") { state.draftLinesFromSpeech() }
                Divider()
                Button("Export Lines…") { state.exportLinesPanel() }
            } label: {
                Label("Lines", systemImage: "text.badge.plus")
            }
            .fixedSize()
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.small)
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .disabled(state.recording != nil || state.busy != nil)
    }
}

/// A project with no lines yet: ways to get some.
struct NoLinesView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ContentUnavailableView {
            Label("No lines yet", systemImage: "text.alignleft")
        } description: {
            Text("Add lines as you watch, paste a script, import .md/.srt/.vtt/.txt, or draft them from the video's own speech.")
        } actions: {
            HStack {
                Button("Add Line") { state.addLine() }
                Button("Paste…") { state.showPasteLines = true }
                Button("Import…") { state.importLinesPanel() }
                Button("Draft From Speech") { state.draftLinesFromSpeech() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LineRow: View {
    @EnvironmentObject var state: AppState
    let line: ScriptLine
    let fit: ProjectStore.LineFit?
    let live: Bool
    @StateObject private var text = LocalState("")

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(line.n)")
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(live ? Color.accentColor : .secondary)
                .frame(width: 26, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("\(ScriptParser.format(line.start))–\(ScriptParser.format(line.finish))")
                    Text(String(format: "%.1f s", line.window)).foregroundStyle(.tertiary)
                    if !line.onScreen.isEmpty {
                        Text(line.onScreen.replacingOccurrences(of: "**", with: "")).lineLimit(1).foregroundStyle(.tertiary)
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                TextField("Line text", text: $text.value, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(1...6)
                    .onAppear { text.value = line.text }
                    .onChange(of: line.text) { _, new in if new != text.value { text.value = new } }
                    .onChange(of: text.value) { _, new in state.setText(new, line: line.n) }
                if line.text != line.original {
                    Text(line.original)
                        .font(.caption).strikethrough().foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                if let fit { FitBadge(fit: fit) }
                HStack(spacing: 4) {
                    Button { state.play(line: line.n) } label: { Image(systemName: "play.circle") }
                        .help("Play this line in context")
                    Button { state.selectedLine = line.n; state.redub(line: line.n) } label: { Image(systemName: "mic.circle") }
                        .help("Redub this line (⇧⌘L)")
                }
                .buttonStyle(.borderless)
                .disabled(state.recording != nil)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { state.selectedLine = line.n })
    }
}

struct FitBadge: View {
    let fit: ProjectStore.LineFit
    var color: Color {
        switch fit.status {
        case "over": .red
        case "tight", "early": .orange
        case "missing": .gray
        default: .green
        }
    }
    var body: some View {
        let measured = fit.measured.map { String(format: "%.1f s", $0) }
        Text(measured.map { "\(fit.status) · \($0)" } ?? String(format: "%@ · ~%.1f s", fit.status, fit.estimated))
            .font(.caption.weight(.medium).monospacedDigit())
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
            .help(fit.note)
    }
}

/// Voice ⟷ music balance: how far under the voice the music sits (auto-balance against the voice), as one slider.
struct MusicLevelSlider: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "person.wave.2").foregroundStyle(.secondary).help("Voice")
            Slider(value: Binding(get: { state.finish.music.autoBalance ? state.finish.music.bedDb : -12 },
                                  set: { v in state.updateFinish { $0.music.autoBalance = true; $0.music.bedDb = (v * 2).rounded() / 2 } }),
                   in: -26 ... -2)
                .frame(width: 120)
            Image(systemName: "music.note").foregroundStyle(.secondary).help("Music")
            Text(String(format: "%.0f", state.finish.music.bedDb)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 24)
        }
        .help("Music level: right for louder music. The number is how far under your voice the music sits while you speak, as you hear it; it's set against whichever take plays, so it holds across takes and processing. Playback updates when you let go")
    }
}

/// The finished mix's loudness (LUFS), beside the balance.
struct MasterLevelSlider: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "speaker.wave.2").foregroundStyle(.secondary).help("Master")
            Slider(value: Binding(get: { state.finish.masterLUFS },
                                  set: { v in state.updateFinish { $0.masterLUFS = v.rounded() } }),
                   in: FinishSettings.masterRange)
                .frame(width: 90)
            Text(String(format: "%.0f", state.finish.masterLUFS)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 24)
        }
        .help("Master: how loud the finished mix is, in LUFS (−14 is what YouTube and most platforms play at). Playback and export both use it")
    }
}
