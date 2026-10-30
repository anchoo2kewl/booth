import AppKit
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
                let sel = state.recording?.words ?? (state.recording == nil ? state.wordSel : nil)
                PrompterCard(
                    line: line,
                    count: state.project?.lines.count ?? 0,
                    next: state.recording?.kind == .words ? nil : state.nextLine(after: line),
                    selection: sel,
                    fontSize: state.fontSize * (large ? 1.35 : 1),
                    live: state.playing || state.recording != nil,
                    t: t,
                    badge: state.recording.map { $0.kind == .full ? "REC" : "PUNCH" },
                    cueStart: state.recording.flatMap { $0.kind == .full ? nil : max($0.range.lowerBound, line.start) } ?? line.start)
                    .padding(.horizontal, large ? 48 : 28)
                    .padding(.vertical, large ? 32 : 18)
                    .scaleEffect(x: state.mirror ? -1 : 1, y: 1)
            } else {
                Text(state.project == nil ? "Pick a project" : "No lines yet: add one, or import or draft them").foregroundStyle(.gray)
            }
        }
        .foregroundStyle(.white)
        .clipped()
    }
}

/// The prompter's layout, free of app state so it can be rendered headlessly (`Booth render-prompter`).
/// Every part has a fixed slot: header, line, window bar, next line. The line's type shrinks until it fits its slot,
/// so a long line never pushes the bar or anything else out of view.
struct PrompterCard: View {
    let line: ScriptLine
    let count: Int
    let next: ScriptLine?
    let selection: ClosedRange<Int>?
    let fontSize: Double
    let live: Bool
    let t: Double
    var badge: String?
    var cueStart: Double

    static let headerHeight = 20.0
    static let barHeight = 6.0

    var body: some View {
        GeometryReader { g in
            let gap = max(6, min(fontSize * 0.3, g.size.height * 0.04))
            let nextSize = max(11, min(fontSize * 0.5, 22))
            let nextHeight = next == nil ? 0 : min(PrompterFit.height(next!.text, size: nextSize, width: g.size.width, maxLines: 2),
                                                   g.size.height * 0.22)
            let textHeight = max(0, g.size.height - Self.headerHeight - Self.barHeight - nextHeight - gap * (next == nil ? 2 : 3))
            let size = PrompterFit.size(line.text, maxSize: fontSize, width: g.size.width, height: textHeight)
            VStack(alignment: .leading, spacing: gap) {
                header.frame(height: Self.headerHeight)
                words
                    .font(.system(size: size, weight: .semibold))
                    .lineSpacing(size * PrompterFit.lineSpacing)
                    .frame(width: g.size.width, height: textHeight, alignment: .topLeading)
                WindowBar(line: line, t: t)
                    .frame(height: Self.barHeight)
                    .opacity(live ? 1 : 0)
                if let next {
                    Text(next.text)
                        .font(.system(size: nextSize, weight: .medium))
                        .foregroundStyle(.white.opacity(0.32))
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .frame(width: g.size.width, height: nextHeight, alignment: .topLeading)
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("\(line.n)/\(count)")
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .foregroundStyle(.gray)
            if live { cue }
            Spacer()
            if let badge {
                Label(badge, systemImage: "record.circle.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.red)
            }
        }
    }

    /// The line as one Text, dimming everything outside a word redub's selection.
    private var words: Text {
        let ws = line.words
        var out = Text("")
        for (i, w) in ws.enumerated() {
            let lit = selection.map { $0.contains(i) } ?? true
            var piece = Text(w + (i < ws.count - 1 ? " " : ""))
            if !lit { piece = piece.foregroundColor(.white.opacity(0.25)) }
            else if selection != nil { piece = piece.foregroundColor(.yellow) }
            out = out + piece
        }
        return out
    }

    @ViewBuilder
    private var cue: some View {
        if t < cueStart {
            let left = cueStart - t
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

/// Measures wrapped text with AppKit to pick the largest size that fits a box.
enum PrompterFit {
    static let lineSpacing = 0.12
    /// SwiftUI and AppKit wrap almost identically; the margin covers the difference.
    static let safety = 0.94

    static func size(_ text: String, maxSize: Double, width: Double, height box: Double) -> Double {
        guard width > 0, box > 0 else { return 8 }
        if height(text, size: maxSize, width: width) <= box * safety { return maxSize }
        var lo = 8.0, hi = maxSize
        for _ in 0..<14 {
            let mid = (lo + hi) / 2
            if height(text, size: mid, width: width) <= box * safety { lo = mid } else { hi = mid }
        }
        return lo.rounded(.down)
    }

    static func height(_ text: String, size: Double, width: Double, maxLines: Int? = nil) -> Double {
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = size * lineSpacing
        para.lineBreakMode = .byWordWrapping
        let s = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: para])
        let r = s.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                               options: [.usesLineFragmentOrigin, .usesFontLeading])
        let h = ceil(r.height)
        guard let maxLines else { return h }
        let line = ceil(font.ascender - font.descender + font.leading + para.lineSpacing)
        return min(h, line * Double(maxLines))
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
