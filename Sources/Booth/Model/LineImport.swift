import Foundation

/// Where a project's lines come from, and how they're written back out.
/// Formats: Booth's .md script, SubRip (.srt), WebVTT (.vtt), plain text (.txt or pasted), and a draft made
/// from the video's own speech.
enum LineImport {
    enum Split: String, CaseIterable, Identifiable {
        case paragraphs, sentences
        var id: String { rawValue }
    }

    enum ImportError: LocalizedError {
        case unsupported(String), empty(String), noSpeech
        var errorDescription: String? {
            switch self {
            case let .unsupported(ext): return "Booth can't import .\(ext) files. Use .md, .srt, .vtt or .txt."
            case let .empty(name): return "\(name) has no lines in it"
            case .noSpeech: return "No speech found in the video's audio"
            }
        }
    }

    static let fileExtensions = ["md", "srt", "vtt", "txt"]

    /// Lines from a file. Timed formats keep their times; plain text is spread over the video.
    static func lines(from url: URL, duration: Double, split: Split = .paragraphs) throws -> [ScriptLine] {
        let ext = url.pathExtension.lowercased()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw ScriptError.unreadable(url.path) }
        let out: [ScriptLine]
        switch ext {
        case "md":
            out = try ScriptParser.parse(text, name: url.lastPathComponent, dir: url.deletingLastPathComponent(), duration: duration).lines
        case "srt", "vtt":
            out = subtitles(text, duration: duration)
        case "txt", "text", "":
            out = spread(pieces(text, split: split), duration: duration)
        default:
            throw ImportError.unsupported(ext)
        }
        guard !out.isEmpty else { throw ImportError.empty(url.lastPathComponent) }
        return out
    }

    // MARK: - Plain text

    /// Paragraphs (blank-line separated), or sentences within them. Line breaks inside a paragraph are spaces.
    static func pieces(_ text: String, split: Split) -> [String] {
        let paragraphs = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .map { $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ") }
            .map(strip)
            .filter { !$0.isEmpty }
        guard split == .sentences else { return paragraphs }
        return paragraphs.flatMap(sentences)
    }

    static func sentences(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        let words = s.split(separator: " ", omittingEmptySubsequences: true)
        for (i, w) in words.enumerated() {
            cur += (cur.isEmpty ? "" : " ") + w
            let end = w.last.map { ".!?".contains($0) } ?? false
            // "e.g." / "U.S." style abbreviations: a dot inside the word, or a single capital, isn't a sentence end.
            let abbrev = w.dropLast().contains(".") || (w.count == 2 && w.first!.isUppercase)
            if end && !abbrev && i + 1 < words.count { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Give untimed lines times across the video, each window proportional to its syllables.
    static func spread(_ texts: [String], duration: Double, from: Double = 0.5, gap: Double = 0.3) -> [ScriptLine] {
        guard !texts.isEmpty else { return [] }
        let end = max(from + Double(texts.count) * (LineEdit.minWindow + gap), duration - 0.3)
        let weights = texts.map { Double(max(1, Fit.syllables($0))) }
        let total = weights.reduce(0, +)
        let avail = max(Double(texts.count) * LineEdit.minWindow, end - from - gap * Double(texts.count - 1))
        var t = from
        return texts.enumerated().map { i, text in
            let w = max(LineEdit.minWindow, avail * weights[i] / total)
            let l = ScriptLine(n: i + 1, start: LineEdit.r3(t), finish: LineEdit.r3(min(t + w, duration)),
                               onScreen: "", text: text, original: text)
            t += w + gap
            return l
        }
    }

    // MARK: - Subtitles

    /// SubRip and WebVTT cues: an optional index line, `start --> end` (with optional cue settings), then text.
    static func subtitles(_ text: String, duration: Double) -> [ScriptLine] {
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        var out: [ScriptLine] = []
        for block in blocks {
            let rows = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let ti = rows.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = rows[ti].components(separatedBy: "-->")
            guard parts.count == 2, let s = cueTime(parts[0]),
                  let f = cueTime(parts[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? "")
            else { continue }
            let body = strip(rows[(ti + 1)...].joined(separator: " "))
            guard !body.isEmpty, f > s else { continue }
            out.append(ScriptLine(n: out.count + 1, start: s, finish: min(f, max(duration, f)), onScreen: "", text: body, original: body))
        }
        return out
    }

    /// `00:01:02,500`, `01:02.500`, `1:02.5`.
    static func cueTime(_ s: String) -> Double? {
        let parts = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        var t = 0.0
        for p in parts {
            guard let v = Double(p) else { return nil }
            t = t * 60 + v
        }
        return t
    }

    /// Drop markup a subtitle or text file may carry: <i>, {\an8}, and runs of spaces.
    static func strip(_ s: String) -> String {
        var s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - From speech

    /// Group transcribed words into lines: break at pauses, at sentence ends after a few words, and before a line
    /// gets too long to read in one breath.
    static func fromWords(_ words: [TimedWord], duration: Double, pause: Double = 0.6, maxWords: Int = 22) -> [ScriptLine] {
        var groups: [[TimedWord]] = []
        var cur: [TimedWord] = []
        for w in words {
            if let last = cur.last {
                let gap = w.s - last.e
                let sentenceEnd = last.w.last.map { ".!?".contains($0) } ?? false
                if gap > pause || (sentenceEnd && cur.count >= 6 && gap > 0.2) || cur.count >= maxWords {
                    groups.append(cur); cur = []
                }
            }
            cur.append(w)
        }
        if !cur.isEmpty { groups.append(cur) }
        var out: [ScriptLine] = []
        for (i, g) in groups.enumerated() {
            let text = g.map(\.w).joined(separator: " ")
            let prevEnd = out.last.map { $0.finish + LineEdit.gap } ?? 0
            let nextStart = i + 1 < groups.count ? groups[i + 1].first!.s - LineEdit.gap : duration
            let s = max(prevEnd, g.first!.s - 0.05)
            let f = min(nextStart, g.last!.e + 0.15)
            out.append(ScriptLine(n: i + 1, start: LineEdit.r3(s), finish: LineEdit.r3(max(f, s + LineEdit.minWindow)),
                                  onScreen: "", text: text, original: text))
        }
        return out
    }

    // MARK: - Export

    enum Format: String, CaseIterable, Identifiable {
        case md, srt, vtt, txt
        var id: String { rawValue }
    }

    static func export(_ p: Project, as format: Format, scriptDir: URL) -> String {
        switch format {
        case .md:
            var md = """
            # \(p.title): voice-over script

            - **Timing:** start each line at **Start**. Finish by **Finish by**.

            \(ScriptParser.renderTable(p.lines).joined(separator: "\n"))

            ## Lines only (for a teleprompter)

            \(p.lines.map { "\($0.n). \($0.text)" }.joined(separator: "\n"))

            """
            md = ScriptParser.setVideo(p.videoURL, in: md, scriptDir: scriptDir)
            return md
        case .srt:
            return p.lines.map { "\($0.n)\n\(srtTime($0.start, ",")) --> \(srtTime($0.finish, ","))\n\($0.text)\n" }
                .joined(separator: "\n")
        case .vtt:
            return "WEBVTT\n\n" + p.lines.map { "\(srtTime($0.start, ".")) --> \(srtTime($0.finish, "."))\n\($0.text)\n" }
                .joined(separator: "\n")
        case .txt:
            return p.lines.map(\.text).joined(separator: "\n\n") + "\n"
        }
    }

    static func srtTime(_ t: Double, _ sep: String) -> String {
        let ms = Int((max(0, t) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, sep, ms % 1000)
    }
}
