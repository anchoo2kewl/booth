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
        .navigationTitle(state.project?.title ?? "Booth")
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
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}

// MARK: - Lines

struct LinesView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let p = state.project {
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
