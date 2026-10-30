import AVFoundation
import Foundation

/// One timed line of a voice-over script: read `text` between `start` and `finish` (seconds into the video).
struct ScriptLine: Codable, Identifiable, Hashable {
    var n: Int
    var start: Double
    var finish: Double
    var onScreen: String
    var text: String
    /// The line as the .md last had it. `text` differs only while an edit (e.g. over MCP) hasn't been written back yet.
    var original: String

    var id: Int { n }
    var window: Double { finish - start }
    var words: [String] { Self.split(text) }

    static func split(_ s: String) -> [String] { s.split(whereSeparator: \.isWhitespace).map(String.init) }
}

enum ScriptError: LocalizedError {
    case unreadable(String), noLines(String), noVideo(String), duplicate(Int)
    var errorDescription: String? {
        switch self {
        case let .unreadable(p): return "Couldn't read \(p)"
        case let .noLines(p): return "\(p) has no lines to read (expected a | # | Start | Finish by | On screen | Read | table, or a numbered list)"
        case let .noVideo(p): return "\(p) isn't tagged to a video yet"
        case let .duplicate(n): return "Line number \(n) appears twice"
        }
    }
}

/// Parses the voice-over script format: a title, "Record over" / "Reference read" links, and a timing table.
/// Rows with blank times are unmapped: they get spread across the gap around them until they're mapped.
/// A script with no table but a numbered list is read as unmapped lines, so a plain list of lines is a valid start.
enum ScriptParser {
    struct Parsed {
        var title: String
        var videoURL: URL?
        var referenceURL: URL?
        var lines: [ScriptLine]
        /// Line numbers whose times were filled in because the .md left them blank.
        var unmapped: Set<Int>
    }

    struct Issue: Hashable {
        var line: Int?
        var message: String
    }

    static func parse(_ url: URL, duration: Double? = nil) throws -> Parsed {
        guard let md = try? String(contentsOf: url, encoding: .utf8) else { throw ScriptError.unreadable(url.path) }
        return try parse(md, name: url.lastPathComponent, dir: url.deletingLastPathComponent(), duration: duration)
    }

    static func parse(_ md: String, name: String, dir: URL, duration: Double?) throws -> Parsed {
        var title = (name as NSString).deletingPathExtension
        if let h = md.split(separator: "\n").first(where: { $0.hasPrefix("# ") }) {
            title = String(h.dropFirst(2))
            for suffix in [": voice-over script", " voice-over script"] where title.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count))
            }
        }
        var rows = table(md)
        if rows.isEmpty { rows = numbered(md).map { Row(n: $0.n, start: nil, finish: nil, onScreen: "", text: $0.text) } }
        guard !rows.isEmpty else { throw ScriptError.noLines(name) }
        var seen = Set<Int>()
        for r in rows where !seen.insert(r.n).inserted { throw ScriptError.duplicate(r.n) }
        let video = link("Record over", in: md, dir: dir)
        var dur = duration
        if dur == nil, let video, FileManager.default.fileExists(atPath: video.path) { dur = VideoInfo.duration(video) }
        let (lines, unmapped) = fill(rows, duration: dur ?? max(10, rows.compactMap(\.finish).max() ?? 0))
        return Parsed(title: title, videoURL: video.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil },
                      referenceURL: link("Reference read", in: md, dir: dir), lines: lines, unmapped: unmapped)
    }

    /// Problems worth fixing before recording. None of them stop the script from loading.
    static func issues(_ p: Parsed, duration: Double?) -> [Issue] {
        var out: [Issue] = []
        if p.videoURL == nil { out.append(Issue(line: nil, message: "Not tagged to a video yet: add a **Record over:** link, or use Tag Video.")) }
        if !p.unmapped.isEmpty {
            out.append(Issue(line: p.unmapped.min(), message: "\(p.unmapped.count) line\(p.unmapped.count == 1 ? " has" : "s have") no times yet: use Map Lines to tap them in."))
        }
        let sorted = p.lines.sorted { $0.start < $1.start }
        for (i, l) in sorted.enumerated() {
            if l.finish <= l.start { out.append(Issue(line: l.n, message: "Line \(l.n) finishes before it starts")) }
            if i + 1 < sorted.count, sorted[i + 1].start < l.finish - 0.01 {
                out.append(Issue(line: l.n, message: "Lines \(l.n) and \(sorted[i + 1].n) overlap"))
            }
            if let d = duration, l.finish > d + 0.05 { out.append(Issue(line: l.n, message: "Line \(l.n) runs past the end of the video (\(format(d)))")) }
        }
        if p.lines.map(\.n) != sorted.map(\.n) { out.append(Issue(line: nil, message: "Line numbers aren't in time order")) }
        return out
    }

    private struct Row { var n: Int; var start: Double?; var finish: Double?; var onScreen: String; var text: String }

    /// Gives unmapped rows times: evenly across the gap between their mapped neighbours (or the video's ends).
    private static func fill(_ rows: [Row], duration: Double) -> ([ScriptLine], Set<Int>) {
        var starts = rows.map(\.start), finishes = rows.map(\.finish)
        var unmapped = Set<Int>()
        var i = 0
        while i < rows.count {
            guard starts[i] == nil || finishes[i] == nil else { i += 1; continue }
            var j = i
            while j < rows.count && (starts[j] == nil || finishes[j] == nil) { j += 1 }
            let lo = (i > 0 ? finishes[i - 1]! + 0.3 : 0.5)
            let hi = (j < rows.count ? starts[j]! - 0.3 : duration - 0.3)
            let step = max(0.5, (hi - lo) / Double(j - i))
            for k in i..<j {
                if starts[k] == nil { starts[k] = lo + step * Double(k - i) }
                if finishes[k] == nil { finishes[k] = max(starts[k]! + 0.3, lo + step * Double(k - i + 1) - (k + 1 < j ? 0.3 : 0)) }
                unmapped.insert(rows[k].n)
            }
            i = j
        }
        let lines = rows.indices.map { k in
            ScriptLine(n: rows[k].n, start: starts[k]!, finish: finishes[k]!, onScreen: rows[k].onScreen,
                       text: rows[k].text, original: rows[k].text)
        }
        return (lines, unmapped)
    }

    static func link(_ label: String, in md: String, dir: URL) -> URL? {
        guard let r = md.range(of: "\\*\\*\(label):\\*\\* \\[[^\\]]*\\]\\(([^)]+)\\)", options: .regularExpression) else { return nil }
        let m = md[r]
        guard let open = m.lastIndex(of: "(") else { return nil }
        let rel = String(m[m.index(after: open)..<m.index(before: m.endIndex)]).removingPercentEncoding ?? ""
        return URL(fileURLWithPath: (rel as NSString).expandingTildeInPath, relativeTo: dir).standardizedFileURL
    }

    /// Column indexes come from the header row, so reordered or extra columns still parse.
    private static func table(_ md: String) -> [Row] {
        var cols: [String: Int] = [:]
        var out: [Row] = []
        for raw in md.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("|") else { continue }
            let cells = Self.cells(line)
            if cols.isEmpty {
                let names = cells.map { $0.lowercased() }
                if names.contains("#"), names.contains("read") {
                    for (i, n) in names.enumerated() { cols[n] = i }
                }
                continue
            }
            guard let ni = cols["#"], let n = Int(cells[safe: ni] ?? ""),
                  let text = cols["read"].flatMap({ cells[safe: $0] }) else { continue }
            let s = cols["start"].flatMap { cells[safe: $0] }.flatMap(time)
            let f = (cols["finish by"] ?? cols["finish"]).flatMap { cells[safe: $0] }.flatMap(time)
            let screen = cols["on screen"].flatMap { cells[safe: $0] } ?? ""
            out.append(Row(n: n, start: s, finish: f, onScreen: screen, text: text))
        }
        return out
    }

    /// "1. Read this." lines, for a script that's just a list.
    private static func numbered(_ md: String) -> [(n: Int, text: String)] {
        md.split(separator: "\n").compactMap { raw in
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard let dot = t.firstIndex(of: "."), let n = Int(t[..<dot]) else { return nil }
            let text = t[t.index(after: dot)...].trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : (n, text)
        }
    }

    static func cells(_ line: String) -> [String] {
        var parts = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    /// "0:04.4" or "1:04" or "12.5" → seconds.
    static func time(_ s: String) -> Double? {
        let t = s.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: ":")
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var total = 0.0
        for p in parts {
            guard let v = Double(p) else { return nil }
            total = total * 60 + v
        }
        return total
    }

    /// "0:04.4", with a second decimal only when the time needs one (lines Booth places sit 50 ms apart).
    static func format(_ t: Double) -> String {
        let cs = Int((max(0, t) * 100).rounded())
        let m = cs / 6000, rest = Double(cs - m * 6000) / 100
        return cs % 10 == 0 ? String(format: "%d:%04.1f", m, rest) : String(format: "%d:%05.2f", m, rest)
    }

    // MARK: - Writing

    /// Write lines back into the .md: each table row's Read, Start and Finish cells, and the "Lines only" list.
    /// A script that was only a list gets a table.
    static func writeBack(_ lines: [ScriptLine], to url: URL) throws {
        guard let md = try? String(contentsOf: url, encoding: .utf8) else { throw ScriptError.unreadable(url.path) }
        try write(lines, into: md).write(to: url, atomically: true, encoding: .utf8)
    }

    static func write(_ lines: [ScriptLine], into md: String) -> String {
        // Lines added, removed, split or merged: the .md's rows no longer match one to one, so rebuild them.
        let existing = Set(table(md).map(\.n)).union(table(md).isEmpty ? Set(numbered(md).map(\.n)) : [])
        if existing != Set(lines.map(\.n)) { return rebuild(lines, in: md) }
        let byN = Dictionary(uniqueKeysWithValues: lines.map { ($0.n, $0) })
        var cols: [String: Int]?
        var out: [String] = []
        var hasTable = false
        for raw in md.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("|") {
                let cells = Self.cells(trimmed)
                if cols == nil {
                    let names = cells.map { $0.lowercased() }
                    if names.contains("read"), names.contains("#") {
                        cols = Dictionary(names.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                        hasTable = true
                    }
                } else if let c = cols, let h = c["#"], let n = Int(cells[safe: h] ?? ""), let l = byN[n] {
                    var row = cells
                    func put(_ key: String, _ v: String) { if let i = c[key], i < row.count { row[i] = v } }
                    put("read", l.text.replacingOccurrences(of: "|", with: "/"))
                    put("start", format(l.start))
                    put(c["finish by"] != nil ? "finish by" : "finish", format(l.finish))
                    out.append("| " + row.joined(separator: " | ") + " |")
                    continue
                }
            } else if let dot = trimmed.firstIndex(of: "."), let n = Int(trimmed[..<dot]), let l = byN[n],
                      trimmed[trimmed.index(after: dot)...].hasPrefix(" ") {
                out.append("\(n). \(l.text)")
                continue
            }
            out.append(raw)
        }
        guard !hasTable else { return out.joined(separator: "\n") }
        // A list-only script: put a table before the list (or at the end).
        let table = renderTable(lines)
        let at = out.firstIndex { $0.trimmingCharacters(in: .whitespaces).first.map { $0.isNumber } ?? false } ?? out.count
        out.insert(contentsOf: table + [""], at: at)
        return out.joined(separator: "\n")
    }

    /// Replace the timing table's rows and the numbered "lines only" list with the current lines, in place,
    /// keeping everything else in the .md (title, links, notes) as it was.
    static func rebuild(_ lines: [ScriptLine], in md: String) -> String {
        var out: [String] = []
        var inTable = false, tableDone = false, listDone = false, sawHeader = false
        for raw in md.components(separatedBy: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") {
                let names = cells(t).map { $0.lowercased() }
                if !sawHeader && names.contains("#") && names.contains("read") { sawHeader = true; inTable = true; continue }
                if inTable { continue }   // separator and data rows
            } else if inTable {
                inTable = false
                if !tableDone { out.append(contentsOf: renderTable(lines)); tableDone = true }
            }
            if let dot = t.firstIndex(of: "."), Int(t[..<dot]) != nil, t[t.index(after: dot)...].hasPrefix(" ") {
                if !listDone { out.append(contentsOf: lines.map { "\($0.n). \($0.text)" }); listDone = true }
                continue
            }
            out.append(raw)
        }
        if inTable && !tableDone { out.append(contentsOf: renderTable(lines)); tableDone = true }
        if !tableDone { out.append(""); out.append(contentsOf: renderTable(lines)) }
        return out.joined(separator: "\n")
    }

    static func renderTable(_ lines: [ScriptLine]) -> [String] {
        ["| # | Start | Finish by | On screen | Read |", "|---|---|---|---|---|"] + lines.map {
            "| \($0.n) | \(format($0.start)) | \(format($0.finish)) | \($0.onScreen) | \($0.text.replacingOccurrences(of: "|", with: "/")) |"
        }
    }

    /// Point the script's "Record over" link at a video, adding the line if it isn't there.
    static func setVideo(_ video: URL, in md: String, scriptDir: URL) -> String {
        let rel = relativePath(from: scriptDir, to: video)
        let bullet = "- **Record over:** [`\(video.lastPathComponent)`](\(rel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rel))"
        var lines = md.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.contains("**Record over:**") }) {
            lines[i] = bullet
        } else {
            let at = (lines.firstIndex { $0.hasPrefix("# ") }).map { $0 + 1 } ?? 0
            lines.insert(contentsOf: ["", bullet], at: at)
        }
        return lines.joined(separator: "\n")
    }

    static func template(title: String, video: URL, scriptDir: URL, duration: Double) -> String {
        let md = """
        # \(title): voice-over script

        - **Timing:** start each line at **Start**. Finish by **Finish by**. Blank times are unmapped: use Map Lines in Booth to tap them in.

        \(renderTable([ScriptLine(n: 1, start: 0.5, finish: max(1, min(duration - 0.3, 6)), onScreen: "", text: "Write the first line here.", original: "")]).joined(separator: "\n"))

        ## Lines only (for a teleprompter)

        1. Write the first line here.
        """
        return setVideo(video, in: md, scriptDir: scriptDir)
    }

    static func relativePath(from dir: URL, to file: URL) -> String {
        let a = dir.standardizedFileURL.pathComponents, b = file.standardizedFileURL.pathComponents
        var i = 0
        while i < min(a.count, b.count) && a[i] == b[i] { i += 1 }
        // Nothing in common but "/": an absolute path reads better than a long ../ chain.
        if i <= 1 { return file.path }
        return (Array(repeating: "..", count: a.count - i) + b[i...]).joined(separator: "/")
    }
}

enum VideoInfo {
    /// Duration without async: AVAsset's sync accessors are deprecated, so ask AVFoundation on a helper task.
    static func duration(_ url: URL) -> Double? {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: Double?
        Task.detached {
            out = try? await AVURLAsset(url: url).load(.duration).seconds
            sem.signal()
        }
        sem.wait()
        return out
    }
}

/// Will a line fit its window? Estimates from syllables at the reader's pace.
enum Fit {
    /// Typical unhurried narration, used only when there's neither a take nor a reference read to measure.
    static let defaultPace = 4.0   // syllables per second

    static func syllables(_ text: String) -> Int {
        ScriptLine.split(text).reduce(0) { $0 + wordSyllables($1) }
    }

    static func wordSyllables(_ raw: String) -> Int {
        let w = raw.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
        if w.isEmpty { return 0 }
        // Numbers: "8" → 1, "27001" → ~6 ("twenty-seven thousand one"), "2026" → 4.
        let digits = w.filter(\.isNumber)
        if !digits.isEmpty && digits.count * 2 >= w.count {
            if digits.count == 1 { return digits == "7" || digits == "0" ? 2 : 1 }
            return Int((Double(digits.count) * 1.5).rounded(.up))
        }
        // Short all-caps acronyms are spelled out: "SOC" → 3, "EU" → 2, "W" → 3.
        let letters = w.filter(\.isLetter)
        if letters.count >= 2, letters.count <= 4, letters.allSatisfy(\.isUppercase) {
            return letters.reduce(0) { $0 + ($1 == "W" ? 3 : 1) }
        }
        // Hyphenated / slashed compounds count per part.
        let parts = w.split(whereSeparator: { $0 == "-" || $0 == "/" })
        if parts.count > 1 { return parts.reduce(0) { $0 + wordSyllables(String($1)) } }
        return vowelGroups(w.lowercased())
    }

    private static func vowelGroups(_ w: String) -> Int {
        let vowels = Set("aeiouy")
        var count = 0, prevVowel = false
        for c in w {
            let v = vowels.contains(c)
            if v && !prevVowel { count += 1 }
            prevVowel = v
        }
        if w.hasSuffix("e") && !w.hasSuffix("le") && !w.hasSuffix("ee") && count > 1 { count -= 1 }
        if w.hasSuffix("ed") && count > 1, let c = w.dropLast(2).last, !"td".contains(c) { count -= 1 }
        return max(1, count)
    }

    static func estimate(_ text: String, pace: Double) -> Double {
        Double(syllables(text)) / max(pace, 0.5)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
