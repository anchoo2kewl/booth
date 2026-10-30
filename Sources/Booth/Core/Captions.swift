import Foundation

// Captions shared by every mode: made from a transcript (words with times) or from Booth's timed lines, kept on the
// timeline's captions track, edited without losing their timing, exported as SRT/VTT and burned in by
// CaptionRenderer. Times are timeline seconds.

struct CaptionWord: Codable, Hashable {
    var text: String
    var start: Double
    var end: Double
}

struct Caption: Codable, Hashable, Identifiable {
    var id: String
    var start: Double
    var end: Double
    var words: [CaptionWord]

    var text: String { words.map(\.text).joined(separator: " ") }

    /// Replace the text, keeping the caption's start and end. When the word count is unchanged each word keeps its
    /// own timing (a typo fix); otherwise the new words share the caption's span in proportion to their length.
    mutating func setText(_ s: String) {
        let tokens = s.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { words = []; return }
        if tokens.count == words.count {
            for i in tokens.indices { words[i].text = tokens[i] }
            return
        }
        words = Captions.spread(tokens, from: start, to: end)
    }

    /// The word to highlight at `t`: the last one that has started (it stays lit through the pause after it), or
    /// nil before the first.
    func wordIndex(at t: Double) -> Int? { words.lastIndex { $0.start <= t } }
}

/// How captions are cut from speech.
struct CaptionRules: Codable, Hashable {
    var maxCharsPerLine = 42
    var maxLines = 2
    /// A pause this long starts a new caption.
    var pauseBreak = 0.6
    var minDuration = 1.0
    var maxDuration = 6.0
    /// Each caption stays up this long after its last word (if the next one isn't due yet).
    var linger = 0.3
    /// Minimum gap between consecutive captions.
    var gap = 0.04

    var capacity: Int { maxCharsPerLine * maxLines }
}

enum Captions {
    // MARK: Making captions

    /// Cut words into captions: break at pauses, at sentence ends, at a comma once a caption is mostly full, and
    /// before it would need more than `maxLines` lines or run longer than `maxDuration`.
    static func segment(_ words: [TimedWord], rules r: CaptionRules = CaptionRules()) -> [Caption] {
        var groups: [[TimedWord]] = []
        var cur: [TimedWord] = []
        func chars(_ g: [TimedWord]) -> Int { g.map(\.w.count).reduce(0, +) + max(0, g.count - 1) }
        for w in words where !w.w.trimmingCharacters(in: .whitespaces).isEmpty {
            if let last = cur.last, let first = cur.first {
                let gap = w.s - last.e
                let end = last.w.last.map { ".!?".contains($0) } ?? false
                let comma = last.w.last.map { ",;:".contains($0) } ?? false
                let n = chars(cur)
                let wouldWrap = wrap((cur + [w]).map(\.w).joined(separator: " "), maxChars: r.maxCharsPerLine).count > r.maxLines
                if gap > r.pauseBreak || wouldWrap || w.e - first.s > r.maxDuration
                    || (end && last.e - first.s >= r.minDuration * 0.8)
                    || (comma && n >= r.capacity * 6 / 10) {
                    groups.append(cur); cur = []
                }
            }
            cur.append(w)
        }
        if !cur.isEmpty { groups.append(cur) }
        let caps = groups.enumerated().map { i, g in
            Caption(id: "c\(i + 1)", start: g.first!.s, end: g.last!.e,
                    words: g.map { CaptionWord(text: $0.w, start: $0.s, end: $0.e) })
        }
        return retime(caps, rules: r)
    }

    /// Booth's timed lines as captions. A line too long for one caption is split at word boundaries, with time
    /// shared in proportion to length; word times are estimated the same way.
    static func fromLines(_ lines: [ScriptLine], rules r: CaptionRules = CaptionRules()) -> [Caption] {
        var out: [Caption] = []
        for l in lines.sorted(by: { $0.start < $1.start }) {
            let tokens = l.text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !tokens.isEmpty, l.finish > l.start else { continue }
            let all = spread(tokens, from: l.start, to: l.finish)
            var chunk: [CaptionWord] = []
            for w in all {
                let next = (chunk + [w]).map(\.text).joined(separator: " ")
                if !chunk.isEmpty && wrap(next, maxChars: r.maxCharsPerLine).count > r.maxLines {
                    out.append(Caption(id: "c\(out.count + 1)", start: chunk.first!.start, end: chunk.last!.end, words: chunk))
                    chunk = []
                }
                chunk.append(w)
            }
            if !chunk.isEmpty {
                out.append(Caption(id: "c\(out.count + 1)", start: chunk.first!.start, end: l.finish, words: chunk))
            }
        }
        return out
    }

    /// Each caption up for at least `minDuration` (and at most `maxDuration`), lingering after its last word, never
    /// overlapping the next.
    static func retime(_ caps: [Caption], rules r: CaptionRules) -> [Caption] {
        var out = caps
        for i in out.indices {
            let nextStart = i + 1 < out.count ? out[i + 1].start - r.gap : Double.infinity
            var end = max(out[i].end + r.linger, out[i].start + r.minDuration)
            end = min(end, out[i].start + max(r.maxDuration, out[i].end - out[i].start), nextStart)
            out[i].end = max(end, out[i].words.last?.end ?? out[i].start, out[i].start + 0.1)
            if i + 1 < out.count { out[i].end = min(out[i].end, max(out[i + 1].start - r.gap, out[i].start + 0.1)) }
        }
        return out
    }

    /// Words spread across a span, each taking time in proportion to its length (plus one for the space).
    static func spread(_ tokens: [String], from: Double, to: Double) -> [CaptionWord] {
        let weights = tokens.map { Double($0.count + 1) }
        let total = weights.reduce(0, +)
        var t = from
        return tokens.indices.map { i in
            let d = (to - from) * weights[i] / max(total, 1)
            defer { t += d }
            return CaptionWord(text: tokens[i], start: t, end: t + d)
        }
    }

    /// Split text into at most a few lines of `maxChars`, as balanced as possible (two lines of similar length
    /// read better than a full line and a stub).
    static func wrap(_ text: String, maxChars: Int) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let joined = words.joined(separator: " ")
        if joined.count <= maxChars { return [joined] }
        // Best two-line split: both lines fit, the longer one is as short as possible, a break after punctuation
        // is preferred and one after a small word ("the", "a", "to") is avoided.
        let weak: Set<String> = ["a", "an", "the", "to", "of", "and", "or", "but", "in", "on", "at", "for", "with", "your", "our", "my", "is", "it's"]
        var best: (Int, [String])?
        for k in 1..<words.count {
            let a = words[..<k].joined(separator: " "), b = words[k...].joined(separator: " ")
            guard a.count <= maxChars, b.count <= maxChars else { continue }
            let last = words[k - 1]
            var score = max(a.count, b.count)
            if let ch = last.last, ",.;:!?".contains(ch) { score -= 8 }
            if weak.contains(last.lowercased()) { score += 8 }
            if best == nil || score < best!.0 { best = (score, [a, b]) }
        }
        if let best { return best.1 }
        // Greedy for anything longer (it'll be more than two lines; segmenting avoids that).
        var lines: [String] = [], cur = ""
        for w in words {
            if cur.isEmpty { cur = w } else if cur.count + 1 + w.count <= maxChars { cur += " " + w } else { lines.append(cur); cur = w }
        }
        if !cur.isEmpty { lines.append(cur) }
        return lines
    }

    // MARK: Files

    static func srt(_ caps: [Caption], maxChars: Int = 42) -> String {
        caps.enumerated().map { i, c in
            "\(i + 1)\n\(LineImport.srtTime(c.start, ",")) --> \(LineImport.srtTime(c.end, ","))\n"
                + wrap(c.text, maxChars: maxChars).joined(separator: "\n") + "\n"
        }.joined(separator: "\n")
    }

    static func vtt(_ caps: [Caption], maxChars: Int = 42) -> String {
        "WEBVTT\n\n" + caps.map { c in
            "\(LineImport.srtTime(c.start, ".")) --> \(LineImport.srtTime(c.end, "."))\n"
                + wrap(c.text, maxChars: maxChars).joined(separator: "\n") + "\n"
        }.joined(separator: "\n")
    }

    // MARK: On the timeline

    /// The captions track's clips as captions (words kept in each clip's params).
    static func read(_ timeline: Timeline) -> [Caption] {
        (timeline.track(role: TrackRole.captions)?.clips ?? []).filter(\.enabled).compactMap { c in
            var words: [CaptionWord]
            if let stored = (c.params?["words"]).flatMap({ try? $0.decode([CaptionWord].self) }) {
                if c.params?["wordClock"]?.string == "clip" {
                    // Stored on the clip's own clock (like a media clip's source time), so moves, trims, splits and
                    // ripples made by any timeline edit carry the words with them.
                    words = stored.compactMap { w in
                        guard w.start >= c.sourceIn - 1e-6, w.start < c.sourceOut - 1e-6 else { return nil }
                        let s = c.start + (w.start - c.sourceIn) / c.speed
                        let e = min(c.end, c.start + (w.end - c.sourceIn) / c.speed)
                        return CaptionWord(text: w.text, start: s, end: max(s, e))
                    }
                } else {
                    // Older projects: words on the timeline clock.
                    words = stored.filter { $0.start >= c.start - 1e-6 && $0.start < c.end }
                }
            } else {
                words = spread((c.text?.text ?? "").split(whereSeparator: \.isWhitespace).map(String.init), from: c.start, to: c.end)
            }
            guard !words.isEmpty else { return nil }
            return Caption(id: c.id, start: c.start, end: c.end, words: words)
        }
        .sorted { $0.start < $1.start }
    }

    /// Replace the captions track's clips. Word times are stored relative to their clip (see `read`).
    static func write(_ caps: [Caption], to timeline: inout Timeline) {
        timeline.withTrack(role: TrackRole.captions, kind: .text, name: "Captions") { t in
            t.clips = caps.map { c in
                let rel = c.words.map { CaptionWord(text: $0.text, start: $0.start - c.start, end: $0.end - c.start) }
                return Clip(id: c.id, start: c.start, end: c.end, text: TextBody(text: c.text),
                            params: ["words": (try? JSONValue(encoding: rel)) ?? .null, "wordClock": .string("clip")])
            }
        }
    }
}
