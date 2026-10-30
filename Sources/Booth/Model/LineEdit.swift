import Foundation

/// Structural edits to a project's lines: add, delete, split, merge, retime.
/// Lines always stay sorted by start, numbered 1…N in time order, at least `minWindow` long, inside the video,
/// and never overlapping. Every edit returns the (new) number of the line it touched, so the selection can follow it.
enum LineEdit {
    static let minWindow = 0.2
    /// Breathing room left between neighbouring lines when Booth places a line itself.
    static let gap = 0.05

    enum EditError: LocalizedError {
        case noLine(Int), noRoom, tooShort(Int), last(Int)
        var errorDescription: String? {
            switch self {
            case let .noLine(n): return "No line \(n)"
            case .noRoom: return "There's no room for a line there. Shorten or split a neighbouring line first."
            case let .tooShort(n): return "Line \(n) needs at least two words to split"
            case let .last(n): return "Line \(n) is the last line: there's nothing after it to merge with"
            }
        }
    }

    /// Sort by start and renumber 1…N. Returns old number → new number.
    @discardableResult
    static func renumber(_ p: inout Project) -> [Int: Int] {
        let sorted = p.lines.enumerated().sorted { a, b in
            a.element.start != b.element.start ? a.element.start < b.element.start : a.offset < b.offset
        }.map(\.element)
        var map: [Int: Int] = [:]
        var out: [ScriptLine] = []
        for (i, l) in sorted.enumerated() {
            map[l.n] = i + 1
            var l = l
            l.n = i + 1
            out.append(l)
        }
        if out.map(\.n) != p.lines.map(\.n) || out.map(\.start) != p.lines.map(\.start) {
            p.lines = out
            if let u = p.unmapped { p.unmapped = u.compactMap { map[$0] }.sorted().nilIfEmpty }
        }
        return map
    }

    /// Set a line's start and/or finish, clamped to its neighbours and the video. Moving the start past the
    /// finish carries the finish along (keeping the line's length), and vice versa.
    @discardableResult
    static func setTimes(_ p: inout Project, line n: Int, start: Double? = nil, finish: Double? = nil) throws -> Int {
        renumber(&p)
        guard let i = p.lines.firstIndex(where: { $0.n == n }) else { throw EditError.noLine(n) }
        let l = p.lines[i]
        let lo = i > 0 ? p.lines[i - 1].finish : 0
        let hi = i + 1 < p.lines.count ? p.lines[i + 1].start : p.videoDuration
        guard hi - lo >= minWindow else { throw EditError.noRoom }
        var s = start ?? l.start, f = finish ?? l.finish
        if start != nil, finish == nil, s > f - minWindow { f = s + max(minWindow, l.window) }
        if finish != nil, start == nil, f < s + minWindow { s = f - max(minWindow, l.window) }
        s = min(max(s, lo), hi - minWindow)
        f = min(max(f, s + minWindow), hi)
        p.lines[i].start = r3(s)
        p.lines[i].finish = r3(f)
        if var u = p.unmapped { u.removeAll { $0 == n }; p.unmapped = u.nilIfEmpty }
        return n
    }

    static func nudge(_ p: inout Project, line n: Int, start ds: Double = 0, finish df: Double = 0) throws -> Int {
        guard let l = p.line(n) else { throw EditError.noLine(n) }
        return try setTimes(&p, line: n, start: ds != 0 ? l.start + ds : nil, finish: df != 0 ? l.finish + df : nil)
    }

    /// Add a line. With explicit times it goes exactly there (clamped into the gap it lands in); otherwise it goes
    /// into the gap at `time` (or right after the line playing at `time`), sized for its text. When that gap is
    /// too small, the line playing at `time` gives up its second half.
    @discardableResult
    static func add(_ p: inout Project, text: String, at time: Double, start: Double? = nil, finish: Double? = nil,
                    onScreen: String = "", pace: Double? = nil) throws -> Int {
        renumber(&p)
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let want = max(1.5, Fit.estimate(text, pace: pace ?? p.pace) + 0.4)
        var s: Double, f: Double
        if let start {
            s = start
            f = finish ?? start + want
            // Clamp into the gap that contains the requested start.
            let (lo, hi) = gapAround(p, s)
            guard hi - lo >= minWindow else { throw EditError.noRoom }
            s = min(max(s, lo), hi - minWindow)
            f = min(max(f, s + minWindow), hi)
        } else {
            let t = min(max(0, time), p.videoDuration)
            let playing = p.lines.last { $0.start <= t && t < $0.finish }
            let anchor = playing.map { $0.finish } ?? t
            var (lo, hi) = gapAround(p, anchor)
            if playing == nil { lo = max(lo, t) }
            lo += lo > 0 ? gap : 0
            hi -= hi < p.videoDuration ? gap : 0
            if hi - lo >= max(minWindow, 0.4) {
                s = lo
                f = min(hi, lo + want)
            } else if let pl = playing, let i = p.lines.firstIndex(where: { $0.n == pl.n }), pl.window >= 2 * minWindow + gap {
                let mid = pl.start + pl.window / 2
                s = mid + gap / 2
                f = pl.finish
                p.lines[i].finish = r3(mid - gap / 2)
            } else {
                throw EditError.noRoom
            }
        }
        let n = (p.lines.map(\.n).max() ?? 0) + 1
        p.lines.append(ScriptLine(n: n, start: r3(s), finish: r3(f), onScreen: onScreen, text: text, original: text))
        p.structureEdited = true
        return renumber(&p)[n] ?? n
    }

    static func delete(_ p: inout Project, line n: Int) throws {
        guard let i = p.lines.firstIndex(where: { $0.n == n }) else { throw EditError.noLine(n) }
        p.lines.remove(at: i)
        if var u = p.unmapped { u.removeAll { $0 == n }; p.unmapped = u }
        p.structureEdited = true
        renumber(&p)
    }

    /// Split a line before word `k` (default: the sentence break nearest the middle, else the middle word).
    /// Time is shared by the recorded word timing when there is one, else by syllables.
    @discardableResult
    static func split(_ p: inout Project, line n: Int, beforeWord k: Int? = nil) throws -> Int {
        renumber(&p)
        guard let i = p.lines.firstIndex(where: { $0.n == n }) else { throw EditError.noLine(n) }
        let l = p.lines[i]
        let words = l.words
        guard words.count >= 2 else { throw EditError.tooShort(n) }
        let cut = min(max(1, k ?? defaultSplit(words)), words.count - 1)
        let a = words[..<cut].joined(separator: " "), b = words[cut...].joined(separator: " ")
        var t: Double
        if let timing = ProjectStore.timing(p, line: l), let w = timing.scriptTimes[safe: cut] ?? nil,
           w.s > l.start + minWindow, w.s < l.finish - minWindow {
            t = w.s
        } else {
            let sa = Double(max(1, Fit.syllables(a))), sb = Double(max(1, Fit.syllables(b)))
            t = l.start + l.window * sa / (sa + sb)
        }
        t = min(max(t, l.start + minWindow + gap / 2), l.finish - minWindow - gap / 2)
        if l.window < 2 * minWindow + gap { t = l.start + l.window / 2 }
        p.lines[i].text = a
        p.lines[i].original = a
        p.lines[i].finish = r3(t - gap / 2)
        let m = (p.lines.map(\.n).max() ?? 0) + 1
        p.lines.insert(ScriptLine(n: m, start: r3(t + gap / 2), finish: l.finish, onScreen: "", text: b, original: b), at: i + 1)
        p.structureEdited = true
        renumber(&p)
        return n
    }

    /// Merge a line with the one after it.
    @discardableResult
    static func merge(_ p: inout Project, line n: Int) throws -> Int {
        renumber(&p)
        guard let i = p.lines.firstIndex(where: { $0.n == n }) else { throw EditError.noLine(n) }
        guard i + 1 < p.lines.count else { throw EditError.last(n) }
        let a = p.lines[i], b = p.lines[i + 1]
        let text = [a.text, b.text].filter { !$0.isEmpty }.joined(separator: " ")
        p.lines[i].text = text
        p.lines[i].original = [a.original, b.original].filter { !$0.isEmpty }.joined(separator: " ")
        p.lines[i].finish = b.finish
        p.lines[i].onScreen = [a.onScreen, b.onScreen].filter { !$0.isEmpty }.joined(separator: " / ")
        p.lines.remove(at: i + 1)
        if var u = p.unmapped { u.removeAll { $0 == b.n }; p.unmapped = u }
        p.structureEdited = true
        renumber(&p)
        return n
    }

    /// The free stretch around `t`: from the end of the line before it to the start of the line after it.
    static func gapAround(_ p: Project, _ t: Double) -> (Double, Double) {
        let lo = p.lines.filter { $0.finish <= t + 1e-9 }.map(\.finish).max() ?? 0
        let hi = p.lines.filter { $0.start >= t - 1e-9 }.map(\.start).min() ?? p.videoDuration
        return (lo, max(lo, hi))
    }

    static func defaultSplit(_ words: [String]) -> Int {
        let mid = Double(words.count) / 2
        let breaks = words.indices.dropLast().filter { i in
            guard let c = words[i].last else { return false }
            return ".!?;:—".contains(c)
        }.map { $0 + 1 }
        if let best = breaks.min(by: { abs(Double($0) - mid) < abs(Double($1) - mid) }), abs(Double(best) - mid) <= mid * 0.6 {
            return best
        }
        return Int(mid.rounded())
    }

    static func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
}

extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
