import SwiftUI

/// Big-type prompter. While playing or recording it follows the video clock: each line comes up a second before
/// its cue, with a countdown, then a bar that runs out at its "finish by" time. During a word redub it shows the
/// line with only the words to read lit.
struct PrompterView: View {
    @EnvironmentObject var state: AppState
    var large = false

    var body: some View {
        let t = state.time
        ZStack {
            Color.black
            if let line = state.prompterLine {
                content(line, t: t)
                    .padding(.horizontal, large ? 48 : 28)
                    .padding(.vertical, large ? 32 : 18)
                    .scaleEffect(x: state.mirror ? -1 : 1, y: 1)
            } else {
                Text("Pick a script").foregroundStyle(.gray)
            }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private func content(_ line: ScriptLine, t: Double) -> some View {
        let live = state.playing || state.recording != nil
        let size = state.fontSize * (large ? 1.35 : 1)
        VStack(alignment: .leading, spacing: size * 0.35) {
            HStack(spacing: 10) {
                Text("\(line.n)/\(state.project?.lines.count ?? 0)")
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.gray)
                if live { cue(line, t: t) }
                Spacer()
                if let r = state.recording {
                    Label(r.kind == .full ? "REC" : "PUNCH", systemImage: "record.circle.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.red)
                }
            }
            words(line)
                .font(.system(size: size, weight: .semibold))
                .lineSpacing(size * 0.12)
                .minimumScaleFactor(0.4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if live { WindowBar(line: line, t: t).frame(height: 6) }
            if let next = state.nextLine(after: line), state.recording?.kind != .words {
                Text(next.text)
                    .font(.system(size: size * 0.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.32))
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The line as one Text, dimming everything outside a word redub's selection.
    private func words(_ line: ScriptLine) -> Text {
        let ws = line.words
        let sel = state.recording?.words ?? (state.recording == nil ? state.wordSel : nil)
        var out = Text("")
        for (i, w) in ws.enumerated() {
            let lit = sel.map { $0.contains(i) } ?? true
            var piece = Text(w + (i < ws.count - 1 ? " " : ""))
            if !lit { piece = piece.foregroundColor(.white.opacity(0.25)) }
            else if sel != nil { piece = piece.foregroundColor(.yellow) }
            out = out + piece
        }
        return out
    }

    @ViewBuilder
    private func cue(_ line: ScriptLine, t: Double) -> some View {
        let start: Double = {
            if let r = state.recording, r.kind != .full { return max(r.range.lowerBound, line.start) }
            return line.start
        }()
        if t < start {
            let left = start - t
            HStack(spacing: 4) {
                ForEach(0..<3) { i in
                    Circle().fill(left <= Double(3 - i) * 0.33 ? Color.orange : Color.gray.opacity(0.3)).frame(width: 9, height: 9)
                }
                Text(String(format: "%.1f", left)).font(.system(size: 14).monospacedDigit()).foregroundStyle(.orange)
            }
        } else if t <= line.finish {
            Text(String(format: "READ · %.1f s left", line.finish - t))
                .font(.system(size: 14, weight: .bold).monospacedDigit()).foregroundStyle(.green)
        } else {
            Text("PAST FINISH").font(.system(size: 14, weight: .bold)).foregroundStyle(.red)
        }
    }
}

/// Time left in the line's window: green while there's room, amber in the last 20%, red once past the deadline.
struct WindowBar: View {
    let line: ScriptLine
    let t: Double

    var body: some View {
        GeometryReader { g in
            let f = max(0, min(1, (t - line.start) / max(line.window, 0.1)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule()
                    .fill(t > line.finish ? Color.red : f > 0.8 ? Color.orange : Color.green)
                    .frame(width: g.size.width * (t > line.finish ? 1 : 1 - f))
            }
        }
    }
}
