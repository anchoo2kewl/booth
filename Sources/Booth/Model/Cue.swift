import Foundation

/// When each word of a line should be spoken: the clock behind the prompter's pace sweep.
enum Cue {
    struct Word: Hashable {
        var s: Double
        var e: Double
    }

    /// The reference voice's own timing when it read these same words (it was cut to the picture); otherwise the
    /// line's estimated read time spread over its syllables, with breaths at punctuation, starting on the cue.
    /// A line estimated to run long is squeezed into its window, so the sweep shows the speed it actually needs.
    static func schedule(_ p: Project, line: ScriptLine, fit: ProjectStore.LineFit?) -> [Word] {
        let words = line.words
        guard !words.isEmpty else { return [] }
        if let ref = p.referenceWords.map({ ProjectStore.assign($0, to: p.lines)[line.n] ?? [] }), !ref.isEmpty,
           Double(ProjectStore.matchCount(script: words, spoken: ref)) >= 0.85 * Double(words.count) {
            let times = ProjectStore.align(script: words, spoken: ref)
            if times.allSatisfy({ $0 != nil }) { return times.map { Word(s: $0!.s, e: $0!.e) } }
        }
        let est = fit?.estimated ?? Fit.estimate(line.text, pace: p.pace)
        let duration = max(0.3, min(est, line.window - 0.1))
        let syl = words.map { Double(max(1, Fit.wordSyllables($0))) }
        let pauses = words.enumerated().map { i, w in i == words.count - 1 ? 0 : pause(after: w) }
        let unit = duration / (syl.reduce(0, +) + pauses.reduce(0, +))
        var t = line.start
        return words.indices.map { i in
            let w = Word(s: t, e: t + syl[i] * unit)
            t = w.e + pauses[i] * unit
            return w
        }
    }

    /// A breath after punctuation, in syllables' worth of time.
    static func pause(after word: String) -> Double {
        guard let last = word.last else { return 0 }
        if ".?!".contains(last) { return 1.4 }
        if ",;:—–".contains(last) || word.hasSuffix("--") { return 0.7 }
        return 0
    }

    /// 0 before the word's slot, 1 after it, linear inside.
    static func progress(_ w: Word, at t: Double) -> Double {
        guard w.e > w.s else { return t >= w.e ? 1 : 0 }
        return max(0, min(1, (t - w.s) / (w.e - w.s)))
    }
}
