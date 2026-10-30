import Foundation

// Editing by transcript. Every operation is a pure function from words (with times on some source's clock) to cut
// ranges on that same clock; applying cuts to a timeline is a separate step (`Timeline.rippleDelete`), so Cutting
// Room, Stage and anything else can share the rules and decide for themselves how to show and apply them.

/// A stretch of source time to remove.
struct CutRange: Codable, Hashable {
    var start: Double
    var end: Double
    /// "words", "filler", "pause".
    var reason: String
    var length: Double { end - start }
}

/// Which words count as fillers.
struct FillerRules: Codable, Hashable {
    /// Always fillers.
    var always = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "hmm", "mm", "mhm"]
    /// Fillers only when set off by a pause or a comma ("it was, like, broken"), or when whisper was unsure of
    /// them (confidence under `lowConfidence`); otherwise they're real words ("I like it").
    var contextual = ["like", "so", "basically", "actually", "literally", "right", "okay", "well"]
    /// Multi-word fillers, with the same condition.
    var phrases = [["you", "know"], ["i", "mean"], ["sort", "of"], ["kind", "of"]]
    /// A pause at least this long on either side sets a word off.
    var pause = 0.15
    var lowConfidence = 0.45
}

enum TranscriptEdit {
    /// Each cut keeps this much of the silence next to a kept word, so the edit doesn't clip a consonant.
    static let handle = 0.04

    static func norm(_ w: String) -> String {
        w.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }

    // MARK: Words → cuts

    /// Cuts that remove the words at `indices`. A run of removed words goes as one cut, from just before its first
    /// word to just before the next kept word, so the pause before the run is kept and the one after it goes
    /// (otherwise every removal would leave a double pause).
    static func remove(_ indices: Set<Int>, from words: [TimedWord], reason: String = "words") -> [CutRange] {
        let idx = indices.filter { words.indices.contains($0) }.sorted()
        var runs: [(Int, Int)] = []
        for i in idx {
            if let last = runs.last, last.1 == i - 1 { runs[runs.count - 1].1 = i } else { runs.append((i, i)) }
        }
        return runs.compactMap { i, j in
            let gapBefore = i > 0 ? max(0, words[i].s - words[i - 1].e) : words[i].s
            let start = words[i].s - min(handle, gapBefore / 2)
            let end: Double
            if j + 1 < words.count {
                let gapAfter = max(0, words[j + 1].s - words[j].e)
                end = words[j + 1].s - min(handle, gapAfter / 2)
            } else {
                end = words[j].e + handle
            }
            return end - start > 0.01 ? CutRange(start: max(0, start), end: end, reason: reason) : nil
        }
    }

    /// Indices of filler words under `rules`.
    static func fillers(_ words: [TimedWord], rules r: FillerRules = FillerRules()) -> Set<Int> {
        var out = Set<Int>()
        func setOff(_ i: Int, _ j: Int) -> Bool {
            let before = i == 0 || words[i].s - words[i - 1].e >= r.pause || (words[i - 1].w.last.map { ",;:.!?".contains($0) } ?? false)
            let after = j == words.count - 1 || words[j + 1].s - words[j].e >= r.pause || (words[j].w.last.map { ",;:".contains($0) } ?? false)
            return before && after
        }
        func unsure(_ i: Int) -> Bool { (words[i].p ?? 1) < r.lowConfidence }
        let always = Set(r.always), contextual = Set(r.contextual)
        var i = 0
        while i < words.count {
            let w = norm(words[i].w)
            if always.contains(w) { out.insert(i); i += 1; continue }
            if let ph = r.phrases.first(where: { ph in
                i + ph.count <= words.count && zip(ph, words[i..<(i + ph.count)]).allSatisfy { $0 == norm($1.w) }
            }), setOff(i, i + ph.count - 1) {
                for k in i..<(i + ph.count) { out.insert(k) }
                i += ph.count
                continue
            }
            if contextual.contains(w), setOff(i, i) || unsure(i) { out.insert(i) }
            i += 1
        }
        return out
    }

    static func removeFillers(_ words: [TimedWord], rules: FillerRules = FillerRules()) -> [CutRange] {
        remove(fillers(words, rules: rules), from: words, reason: "filler")
    }

    /// Shorten every pause between words longer than `longerThan` to `to` seconds, cutting from its middle.
    /// With `ends`, silence before the first word and after the last (within `duration`) is trimmed too.
    static func tightenPauses(_ words: [TimedWord], longerThan: Double, to keep: Double,
                              ends: Bool = false, duration: Double? = nil) -> [CutRange] {
        var out: [CutRange] = []
        let keep = max(0, min(keep, longerThan))
        if ends, let first = words.first, first.s > longerThan {
            out.append(CutRange(start: 0, end: first.s - keep / 2, reason: "pause"))
        }
        for k in words.indices.dropFirst() {
            let a = words[k - 1].e, b = words[k].s
            if b - a > longerThan { out.append(CutRange(start: a + keep / 2, end: b - keep / 2, reason: "pause")) }
        }
        if ends, let last = words.last, let d = duration, d - last.e > longerThan {
            out.append(CutRange(start: last.e + keep / 2, end: d, reason: "pause"))
        }
        return out
    }

    /// Sorted, overlapping or touching cuts merged, slivers dropped.
    static func merge(_ cuts: [CutRange], minLength: Double = 0.02) -> [CutRange] {
        var out: [CutRange] = []
        for c in cuts.sorted(by: { $0.start < $1.start }) where c.end > c.start {
            if let last = out.last, c.start <= last.end + 0.001 {
                out[out.count - 1].end = max(last.end, c.end)
                if out[out.count - 1].reason != c.reason { out[out.count - 1].reason = "mixed" }
            } else {
                out.append(c)
            }
        }
        return out.filter { $0.length >= minLength }
    }

    /// Where time `t` lands after `cuts` (sorted, merged) are removed, or nil if it's inside one.
    static func map(_ t: Double, through cuts: [CutRange]) -> Double? {
        var shift = 0.0
        for c in cuts {
            if t < c.start { break }
            if t < c.end { return nil }
            shift += c.length
        }
        return t - shift
    }

    /// Words after `cuts`: removed ones dropped, the rest moved to their new times.
    static func apply(_ cuts: [CutRange], to words: [TimedWord]) -> [TimedWord] {
        let m = merge(cuts, minLength: 0)
        // A word with either end inside a cut is dropped rather than kept half-heard.
        return words.compactMap { w in
            guard let s = map(w.s, through: m), let e = map(w.e, through: m) else { return nil }
            var x = w
            x.s = s; x.e = max(s, e)
            return x
        }
    }
}

// MARK: - Applying cuts to a timeline

extension Timeline {
    /// Timeline ranges that play `sourceCuts` (times on the source clock of the clips on the track with `role`),
    /// merged and sorted.
    func timelineRanges(for sourceCuts: [CutRange], through role: String) -> [ClosedRange<Double>] {
        let map = TimeMap(track: track(role: role))
        let all = sourceCuts.flatMap { map.ranges(source: $0.start, $0.end) }
        var merged: [ClosedRange<Double>] = []
        for r in all.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, r.lowerBound <= last.upperBound + 0.0005 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    /// Remove timeline ranges and close the gaps through the shared edit model (`TimelineEdit.removeRange`): media
    /// splits keeping its source positions and links, callouts shorten, captions keep their words (they're stored
    /// on their clips' own clock), markers move. Source-clock tracks (Stage's zooms and layouts) follow the media
    /// through `TimeMap`, so they're never shifted; locked tracks and roles in `except` are left alone.
    mutating func rippleDelete(_ ranges: [ClosedRange<Double>], except: Set<String> = []) {
        let cuts = TranscriptEdit.merge(ranges.filter { $0.upperBound > $0.lowerBound }
            .map { CutRange(start: $0.lowerBound, end: $0.upperBound, reason: "cut") }, minLength: 0)
        guard !cuts.isEmpty else { return }
        let targets = TimelineEdit.rippleTracks(self, Set(tracks.indices))
            .filter { !(tracks[$0].role.map(except.contains) ?? false) }
        // Later cuts first, so earlier positions are still valid when they're processed.
        for c in cuts.reversed() {
            TimelineEdit.removeRange(&self, c.start, c.end, tracks: targets, ripple: true)
        }
    }
}
