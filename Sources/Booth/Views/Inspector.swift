import SwiftUI

struct Inspector: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let p = state.project, let n = state.selectedLine, let l = p.line(n) {
                    lineSection(p, l)
                    Divider()
                }
                if let p = state.project {
                    passesSection(p)
                    Divider()
                    finishSection(p)
                    Divider()
                    captionsAndMusic(p)
                    Divider()
                    prompterSection
                }
            }
            .padding(14)
        }
    }

    // MARK: Selected line

    @ViewBuilder
    private func lineSection(_ p: Project, _ l: ScriptLine) -> some View {
        let fit = state.fits[l.n]
        let timing = ProjectStore.timing(p, line: l)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Line \(l.n)").font(.headline)
                Spacer()
                Text("\(ScriptParser.format(l.start))–\(ScriptParser.format(l.finish))  ·  \(String(format: "%.1f s", l.window))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            TimeRow(label: "Start", value: l.start,
                    set: { state.setLineTimes(l.n, start: $0) },
                    nudge: { state.nudgeLine(l.n, start: $0) },
                    mark: { state.markLine(start: true) })
            TimeRow(label: "Finish", value: l.finish,
                    set: { state.setLineTimes(l.n, finish: $0) },
                    nudge: { state.nudgeLine(l.n, finish: $0) },
                    mark: { state.markLine(start: false) })
            if let fit {
                VStack(alignment: .leading, spacing: 3) {
                    FitBadge(fit: fit)
                    Text(fit.note).font(.caption).foregroundStyle(.secondary)
                    if let r = fit.reference {
                        Text(String(format: "Reference voice takes %.1f s", r)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Text("Click a word, then another, to pick the words to redub.")
                .font(.caption).foregroundStyle(.secondary)
            FlowLayout(spacing: 4) {
                ForEach(Array(l.words.enumerated()), id: \.offset) { i, w in
                    let on = state.wordSel?.contains(i) ?? false
                    Button { pick(i) } label: {
                        Text(w)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(on ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(on ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .help(timing?.scriptTimes[safe: i].flatMap { $0 }.map { String(format: "%.2f–%.2f s", $0.s, $0.e) } ?? "Not timed yet")
                }
            }

            HStack {
                Button {
                    state.redubWords()
                } label: {
                    Label(state.wordSel.map { "Redub \($0.count) word\($0.count == 1 ? "" : "s")" } ?? "Redub words", systemImage: "text.word.spacing")
                }
                .disabled(state.wordSel == nil || !p.hasComposite || state.recording != nil)
                .help("Plays the run-up, mutes your old read under the selected words, and records just them (⇧⌘W)")
                Button { state.redub(line: l.n) } label: { Label("Redub line", systemImage: "mic") }
                    .disabled(state.recording != nil)
            }
            HStack {
                Button { state.play(line: l.n) } label: { Label("Play line", systemImage: "play") }
                if l.text != l.original {
                    Button("Revert text") { state.revert(line: l.n) }
                }
            }
            .disabled(state.recording != nil)
        }
    }

    private func pick(_ i: Int) {
        guard let sel = state.wordSel else { state.wordSel = i...i; return }
        if sel == i...i { state.wordSel = nil }
        // Clicking inside an existing range starts a new one there; outside, it extends the range.
        else if sel.contains(i) { state.wordSel = i...i }
        else { state.wordSel = min(sel.lowerBound, i)...max(sel.upperBound, i) }
    }

    // MARK: Passes

    @ViewBuilder
    private func passesSection(_ p: Project) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Takes").font(.headline)
                Spacer()
                if p.hasComposite {
                    Button("Transcribe") { Task { try? await state.transcribe() } }
                        .controlSize(.small)
                        .help("Re-measure every line from the recording (runs automatically after each take)")
                }
            }
            if p.passes.isEmpty {
                Text("Nothing recorded yet. Record a full pass, then redub lines or words. Later takes cover earlier ones.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(p.passes.reversed()) { pass in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { pass.enabled }, set: { state.setPass(pass.id, enabled: $0) }))
                        .toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pass.label).lineLimit(1)
                        Text("\(ScriptParser.format(pass.from))–\(ScriptParser.format(pass.to))")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { state.deletePass(pass.id) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                }
                .disabled(state.recording != nil)
            }
        }
    }

    // MARK: Polish / export

    @ViewBuilder
    private func finishSection(_ p: Project) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Finish").font(.headline)
            HStack {
                Picker("Preset", selection: $state.presetName) {
                    ForEach(Preset.all) { Text($0.name).tag($0.name) }
                }
                let done = state.alreadyProcessed(state.presetName)
                Button(done ? "Processed ✓" : "Process") { state.process(presetName: state.presetName) }
                    .disabled(done)
                    .help(done ? "Already processed from your raw takes with these settings; change a setting or a take to process again"
                               : "Cleans up your raw takes (always from the raw takes, so nothing is processed twice)")
            }
            .disabled(!p.hasComposite || state.busy != nil)
            Text(Preset.all.first { $0.name == state.presetName }?.summary ?? "").font(.caption).foregroundStyle(.secondary)
            Toggle("Reduce plosives (p and b pops)", isOn: $state.plosives)
            if state.plosives {
                LabeledSlider("Pop reduction", value: $state.plosiveAmount, range: 4...24, format: "%.0f dB")
                LabeledSlider("Catch milder pops", value: $state.plosiveSensitivity, range: 0...1, format: "%.2f")
            }
            LabeledSlider("Silence between words", value: $state.gapSilence, range: 0...1, format: "%.0f%%", scale: 100)
                .help("Breaths, gulps and noise between words: 100% makes the pauses silent, 0% leaves them as recorded")
            Toggle("Studio sound", isOn: $state.studio)
                .help("Tone matched to a finished broadcast voice-over (any mic and room lands in the same place), a little warmth, and an optional small room")
            if state.studio {
                LabeledSlider("Studio tone", value: $state.studioTone, range: 0...1, format: "%.0f%%", scale: 100)
                    .help("How far your voice's tone moves toward a broadcast voice-over: fuller low mids, clearer 1–2 kHz, a smoother top")
                LabeledSlider("Warmth", value: $state.warmth, range: 0...1, format: "%.0f%%", scale: 100)
                    .help("Gentle saturation: denser and warmer, like an analogue chain")
                LabeledSlider("Room", value: $state.room, range: 0...1, format: "%.0f%%", scale: 100)
                    .help("A small, short room under the voice (0 = dry; around 20–30% is felt more than heard)")
            }
            OutputLoudness()
            if p.processedIsCurrent, let l = state.processedLevel {
                Text(String(format: "Processed: %.1f LUFS · peak %.1f dBFS", l.lufs, l.peakDb))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if p.hasComposite && !p.processedIsCurrent {
                Text("Processed audio is missing or older than the latest take.").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                QuickExportButton()
                    .disabled(!p.hasComposite || state.busy != nil)
                ExportButton(make: { state.boothExportModel() })
                    .disabled(!p.hasComposite || state.busy != nil)
                    .help("MP4, ProRes, GIF or audio; captions burned in or saved beside it")
                if let path = p.scriptPath {
                    Button("Save to .md") { state.saveScript() }
                        .disabled(!p.lines.contains { $0.text != $0.original } && p.structureEdited != true)
                        .help("Write your lines back into \(URL(fileURLWithPath: path).lastPathComponent)")
                } else {
                    Button("Export lines…") { state.exportLinesPanel() }
                        .help("Save the lines as .md (Booth script, linked from then on), .srt, .vtt or .txt")
                }
            }
        }
    }

    /// Captions (from the script or from what was said) and the soundtrack's finishing: leveler, fades, music.
    @ViewBuilder
    private func captionsAndMusic(_ p: Project) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Captions").font(.headline)
            CaptionsSection(transcriptWords: { state.project?.words }, hasScript: !p.lines.isEmpty)
            Text("Music & levels").font(.headline).padding(.top, 6)
            FinishAudioSection()
        }
    }

    private var prompterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Prompter").font(.headline)
                Spacer()
                OpenPrompterButton().controlSize(.small)
            }
            HStack {
                Text("Size").frame(width: 60, alignment: .leading)
                Slider(value: $state.fontSize, in: 20...110)
            }
            HStack {
                Text("Run-up").frame(width: 60, alignment: .leading)
                Stepper(String(format: "%.1f s before a redub", state.preroll), value: $state.preroll, in: 0.5...6, step: 0.5)
            }
            Toggle("Mirror (for beam-splitter glass)", isOn: $state.mirror)
        }
    }
}

/// Wrapping row layout for the word chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0,
                      height: rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews) {
            var x = bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].items.isEmpty && rows[rows.count - 1].width + spacing + s.width > width {
                rows.append(Row())
            }
            var r = rows[rows.count - 1]
            r.width += (r.items.isEmpty ? 0 : spacing) + s.width
            r.height = max(r.height, s.height)
            r.items.append(i)
            rows[rows.count - 1] = r
        }
        return rows
    }
}

/// Output loudness for processing. Releasing the slider re-renders the processed audio and the mic test clip.
struct OutputLoudness: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Output loudness")
                Spacer()
                Text(String(format: "%.0f LUFS", state.outputLUFS)).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.caption)
            Slider(value: $state.outputLUFS, in: ChainSettings.outputLUFSRange, step: 1) { editing in
                if !editing { state.outputLoudnessChanged() }
            }
            .controlSize(.small)
            .help("Louder to the right. −14 LUFS suits video platforms; −16 is podcast level. The limiter keeps peaks under −1.5 dBFS.")
        }
        .disabled(state.busy != nil || state.presetName == "Raw")
    }
}

/// One editable time: a field (m:ss.s), nudges of a tenth of a second, and "set to playhead".
struct TimeRow: View {
    let label: String
    let value: Double
    let set: (Double) -> Void
    let nudge: (Double) -> Void
    let mark: () -> Void
    @StateObject private var text = LocalState("")

    var body: some View {
        HStack(spacing: 6) {
            Text(label).frame(width: 44, alignment: .leading).foregroundStyle(.secondary)
            TextField("0:00.0", text: $text.value)
                .font(.body.monospacedDigit())
                .frame(width: 72)
                .onAppear { text.value = ScriptParser.format(value) }
                .onChange(of: value) { _, v in text.value = ScriptParser.format(v) }
                .onSubmit {
                    if let t = ScriptParser.time(text.value) { set(t) } else { text.value = ScriptParser.format(value) }
                }
            Button { nudge(-0.1) } label: { Image(systemName: "minus") }.help("0.1 s earlier")
            Button { nudge(0.1) } label: { Image(systemName: "plus") }.help("0.1 s later")
            Button { mark() } label: { Image(systemName: "scope") }.help("Set to the playhead")
        }
        .controlSize(.small)
        .buttonStyle(.borderless)
    }
}
