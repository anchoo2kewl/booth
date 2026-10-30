import AVFoundation
import CryptoKit
import Foundation

/// One recording laid onto the video timeline. A full pass covers the whole video; a punch covers a line or a few words.
/// Passes are applied in order, so a later punch replaces that stretch of whatever came before.
struct Pass: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case full, line, words }
    var id: String
    var kind: Kind
    var file: String          // relative to the project's passes/ folder
    var start: Double         // video time of the file's first sample
    var from: Double          // video-time range this pass replaces
    var to: Double
    var label: String
    var created: Date
    var enabled = true
}

/// A script being voiced: the edited lines, the video, every pass, and the transcription of the composite.
struct Project: Codable, Identifiable {
    var id: String                       // folder name under ProjectStore.root (the script's stem for imported scripts)
    var title: String
    /// The .md script this project is synced with, if any. Projects made from a video alone have none.
    var scriptPath: String?
    var videoPath: String
    var referencePath: String?
    var videoDuration: Double
    var lines: [ScriptLine]
    var passes: [Pass] = []
    /// Words of the current composite, on the video timeline. Cleared when the composite changes.
    var words: [TimedWord]?
    /// Words of the reference read (the synthetic voice), for "how long does this line actually take".
    var referenceWords: [TimedWord]?
    /// Reader pace in syllables/second, measured from the latest transcription.
    var measuredPace: Double?
    var preset = "SM57"
    /// Output loudness (LUFS) the user chose; overrides the preset's target. nil = the preset's own.
    var outputLUFS: Double?
    var updated = Date()
    /// SHA-256 of the .md as last read, so a change on disk (or in the script editor) triggers a full re-sync.
    var scriptHash: String?
    /// Lines whose times the .md leaves blank (filled in evenly until they're mapped).
    var unmapped: [Int]?
    /// Lines were added, removed, split or merged since the .md was last written.
    var structureEdited: Bool?

    var dir: URL { ProjectStore.root.appendingPathComponent(id, isDirectory: true) }
    var passesDir: URL { dir.appendingPathComponent("passes", isDirectory: true) }
    var compositeURL: URL { dir.appendingPathComponent("composite.wav") }
    var processedURL: URL { dir.appendingPathComponent("processed.wav") }
    var videoURL: URL { URL(fileURLWithPath: videoPath) }
    /// The reader's measured pace, else the reference voice's (it was timed to these windows), else a default.
    var pace: Double { measuredPace ?? referencePace ?? Fit.defaultPace }
    var referencePace: Double? { referenceWords.flatMap { ProjectStore.measurePace($0, lines: lines) } }
    var paceSource: String {
        measuredPace != nil ? "measured from the recording" : referencePace != nil ? "measured from the reference read" : "default"
    }

    var hasComposite: Bool { FileManager.default.fileExists(atPath: compositeURL.path) }
    /// The processed render is stale once the composite is newer.
    var processedIsCurrent: Bool {
        let fm = FileManager.default
        guard let p = (try? fm.attributesOfItem(atPath: processedURL.path))?[.modificationDate] as? Date,
              let c = (try? fm.attributesOfItem(atPath: compositeURL.path))?[.modificationDate] as? Date else { return false }
        return p >= c
    }

    func line(_ n: Int) -> ScriptLine? { lines.first { $0.n == n } }
}

enum ProjectError: LocalizedError {
    case notFound(String), noLine(Int), noComposite, noWords, noVideo(String), noScript(String)
    var errorDescription: String? {
        switch self {
        case let .notFound(r): return "No project '\(r)'. Open the script first (open_script)."
        case let .noLine(n): return "No line \(n)"
        case .noComposite: return "Nothing recorded yet"
        case .noWords: return "Those words have no timing yet: transcribe the take first"
        case let .noVideo(s): return "\(s) isn't tagged to a video yet. Tag one first (attach_video, or Tag Video in the app)."
        case let .noScript(id): return "\(id) has no .md script linked. Export the lines instead (export_script), which can also link one."
        }
    }
}

enum ProjectStore {
    static var root: URL {
        let dir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Booth/Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Where `list_scripts` and the Open panel look first.
    static var scriptsDir: URL {
        if let env = ProcessInfo.processInfo.environment["BOOTH_SCRIPTS_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        if let saved = UserDefaults(suiteName: "com.anshumanbiswas.booth")?.string(forKey: "scriptsDir") {
            return URL(fileURLWithPath: saved)
        }
        let artifacts = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("exp/video-artifacts/scripts")
        if FileManager.default.fileExists(atPath: artifacts.path) { return artifacts }
        let mine = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("Booth/Scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        return mine
    }

    static func setScriptsDir(_ url: URL) {
        UserDefaults(suiteName: "com.anshumanbiswas.booth")?.set(url.path, forKey: "scriptsDir")
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func fileURL(_ id: String) -> URL { root.appendingPathComponent(id).appendingPathComponent("project.json") }

    static func list() -> [Project] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { load($0.lastPathComponent) }.sorted { $0.updated > $1.updated }
    }

    static func load(_ id: String) -> Project? {
        guard let data = try? Data(contentsOf: fileURL(id)) else { return nil }
        return try? decoder.decode(Project.self, from: data)
    }

    static func modified(_ id: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: fileURL(id).path))?[.modificationDate] as? Date
    }

    /// Accepts a project id, a title, a script path, or "latest".
    static func find(_ ref: String) throws -> Project {
        let all = list()
        if ref == "latest", let p = all.first { return p }
        let stem = URL(fileURLWithPath: ref).deletingPathExtension().lastPathComponent
        if var p = all.first(where: { $0.id == ref || $0.id == stem || $0.title == ref || ($0.scriptPath != nil && $0.scriptPath == ref) }) {
            if (try? refresh(&p)) == true { try? save(p) }
            return p
        }
        throw ProjectError.notFound(ref)
    }

    static func save(_ p: Project) throws {
        var p = p
        p.updated = Date()
        try FileManager.default.createDirectory(at: p.passesDir, withIntermediateDirectories: true)
        try encoder.encode(p).write(to: fileURL(p.id), options: .atomic)
    }

    /// Open a script: reuse its project if one exists (keeping recordings, re-synced to the .md), else create it.
    static func open(script url: URL) async throws -> Project {
        let id = url.deletingPathExtension().lastPathComponent
        if var existing = load(id) {
            existing.scriptPath = url.path
            _ = try refresh(&existing)
            try save(existing)
            return existing
        }
        let parsed = try ScriptParser.parse(url)
        guard let video = parsed.videoURL else { throw ProjectError.noVideo(url.lastPathComponent) }
        let dur = try await AVURLAsset(url: video).load(.duration).seconds
        var p = Project(id: id, title: parsed.title, scriptPath: url.path, videoPath: video.path,
                        referencePath: parsed.referenceURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0.path : nil },
                        videoDuration: dur, lines: parsed.lines)
        p.scriptHash = hash(url)
        p.unmapped = parsed.unmapped.isEmpty ? nil : parsed.unmapped.sorted()
        try save(p)
        return p
    }

    static func hash(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// Full recompute from the .md when it changed since the project last read it: lines, times, video and reference.
    /// Recordings are kept (they live on the video timeline). A line edited here but not yet written back survives
    /// if the .md still has that line's old text. Returns whether anything changed.
    @discardableResult
    static func refresh(_ p: inout Project) throws -> Bool {
        guard let path = p.scriptPath else { return false }
        let url = URL(fileURLWithPath: path)
        guard let h = hash(url), h != p.scriptHash else { return false }
        let parsed = try ScriptParser.parse(url, duration: nil)
        let old = Dictionary(uniqueKeysWithValues: p.lines.map { ($0.n, $0) })
        p.lines = parsed.lines.map { l in
            var l = l
            if let o = old[l.n], o.text != o.original, o.original == l.text { l.text = o.text }
            return l
        }
        p.title = parsed.title
        p.unmapped = parsed.unmapped.isEmpty ? nil : parsed.unmapped.sorted()
        if let v = parsed.videoURL, v.path != p.videoPath {
            p.videoPath = v.path
            p.videoDuration = VideoInfo.duration(v) ?? p.videoDuration
            p.words = nil
            p.measuredPace = nil
        }
        let ref = parsed.referenceURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0.path : nil }
        if ref != p.referencePath { p.referencePath = ref; p.referenceWords = nil }
        p.scriptHash = h
        return true
    }

    /// Write the project's lines (text and times) into the .md, so the .md stays the source of truth.
    static func commit(_ p: inout Project) throws {
        guard let path = p.scriptPath else { throw ProjectError.noScript(p.id) }
        let url = URL(fileURLWithPath: path)
        try ScriptParser.writeBack(p.lines, to: url)
        for i in p.lines.indices { p.lines[i].original = p.lines[i].text }
        p.scriptHash = hash(url)
        p.structureEdited = nil
        try save(p)
    }

    /// Link a project to an .md (writing its lines there): from then on the .md and the project stay in sync.
    static func link(_ p: inout Project, script url: URL) throws {
        try LineImport.export(p, as: .md, scriptDir: url.deletingLastPathComponent()).write(to: url, atomically: true, encoding: .utf8)
        p.scriptPath = url.path
        for i in p.lines.indices { p.lines[i].original = p.lines[i].text }
        p.scriptHash = hash(url)
        p.structureEdited = nil
        try save(p)
    }

    // MARK: - New projects

    /// A project for any video. Lines can be empty: they're added in the app or over MCP.
    static func create(video: URL, title: String? = nil, lines: [ScriptLine] = []) async throws -> Project {
        guard FileManager.default.fileExists(atPath: video.path) else { throw ProjectError.notFound(video.path) }
        let dur = try await AVURLAsset(url: video).load(.duration).seconds
        guard dur.isFinite, dur > 0 else { throw VideoError.noVideoTrack }
        let stem = cleanStem(video)
        let id = uniqueID(slug(title ?? stem))
        var p = Project(id: id, title: title ?? stem.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " "),
                        scriptPath: nil, videoPath: video.path, referencePath: nil, videoDuration: dur, lines: [])
        p.lines = lines
        LineEdit.renumber(&p)
        for i in p.lines.indices {
            p.lines[i].finish = min(p.lines[i].finish, dur)
            p.lines[i].start = min(p.lines[i].start, max(0, p.lines[i].finish - LineEdit.minWindow))
        }
        try save(p)
        return p
    }

    /// The video's own speech, grouped into lines at pauses: a starting point for re-voicing a narrated video.
    static func draftLines(fromAudioOf video: URL, duration: Double) async throws -> [ScriptLine] {
        let audio = try await VideoAudio.decode(video, rate: 16000)
        let words = try Transcriber.words(audio)
        guard !words.isEmpty else { throw LineImport.ImportError.noSpeech }
        return LineImport.fromWords(words, duration: duration)
    }

    static func cleanStem(_ video: URL) -> String {
        var stem = video.deletingPathExtension().lastPathComponent
        for suffix in ["-1080p60", "-1080p30", "-1080p", "-720p", "-4k"] where stem.hasSuffix(suffix) { stem = String(stem.dropLast(suffix.count)) }
        return stem
    }

    static func slug(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let lowered = s.lowercased().replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "_", with: "-")
        let out = String(lowered.filter { allowed.contains($0) })
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return out.isEmpty ? "project" : out
    }

    static func uniqueID(_ base: String) -> String {
        var id = base, k = 2
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(id).path) { id = "\(base)-\(k)"; k += 1 }
        return id
    }

    /// Move a project folder (recordings included) to the Trash.
    static func trash(_ id: String) throws {
        try FileManager.default.trashItem(at: root.appendingPathComponent(id, isDirectory: true), resultingItemURL: nil)
    }

    /// Tag a script to a video: rewrite its "Record over" link and re-sync.
    static func attach(video: URL, toScript url: URL) throws {
        guard let md = try? String(contentsOf: url, encoding: .utf8) else { throw ScriptError.unreadable(url.path) }
        try ScriptParser.setVideo(video, in: md, scriptDir: url.deletingLastPathComponent()).write(to: url, atomically: true, encoding: .utf8)
    }

    /// A new script for a video, in the scripts folder, named after the video.
    static func newScript(for video: URL, in dir: URL = scriptsDir) async throws -> URL {
        var stem = video.deletingPathExtension().lastPathComponent
        for suffix in ["-1080p60", "-1080p", "-720p"] where stem.hasSuffix(suffix) { stem = String(stem.dropLast(suffix.count)) }
        var url = dir.appendingPathComponent(stem + ".md")
        var k = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(stem)-\(k).md"); k += 1
        }
        let dur = try await AVURLAsset(url: video).load(.duration).seconds
        let title = stem.replacingOccurrences(of: "-", with: " ").capitalized
        try ScriptParser.template(title: title, video: video, scriptDir: dir, duration: dur)
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static func availableScripts(in dir: URL = scriptsDir) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "md" && $0.lastPathComponent.lowercased() != "readme.md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - Composite

    static let rate = 48000.0
    static let crossfade = 0.015

    /// Lay every enabled pass onto silence, in order, with short crossfades at each punch edge.
    static func renderComposite(_ p: Project) throws -> AudioBuffer {
        let fs = rate
        var out = [Float](repeating: 0, count: Int(p.videoDuration * fs))
        let xf = max(1, Int(crossfade * fs))
        for pass in p.passes where pass.enabled {
            let src = AudioIO.resample(try AudioIO.load(p.passesDir.appendingPathComponent(pass.file)), to: fs).samples
            let a = Int((pass.from * fs).rounded()), b = Int((pass.to * fs).rounded())
            let shift = Int((pass.start * fs).rounded())
            let lo = max(0, a - xf), hi = min(out.count, b + xf)
            guard hi > lo else { continue }
            for i in lo..<hi {
                let rise = Float(i - (a - xf)) / Float(2 * xf)
                let fall = Float((b + xf) - i) / Float(2 * xf)
                let w = max(0, min(1, min(rise, fall)))
                let j = i - shift
                let s: Float = j >= 0 && j < src.count ? src[j] : 0
                out[i] = out[i] * (1 - w) + s * w
            }
        }
        return AudioBuffer(samples: out, sampleRate: fs)
    }

    /// Re-render composite.wav and drop the now-stale transcription.
    @discardableResult
    static func rebuild(_ p: inout Project) throws -> AudioBuffer {
        let buf = try renderComposite(p)
        if p.passes.contains(where: \.enabled) {
            try AudioIO.save(buf, to: p.compositeURL, format: .float32)
        } else {
            try? FileManager.default.removeItem(at: p.compositeURL)
        }
        p.words = nil
        try save(p)
        return buf
    }

    // MARK: - Transcription

    static func transcribe(_ p: inout Project) throws {
        guard p.hasComposite else { throw ProjectError.noComposite }
        let buf = try AudioIO.load(p.compositeURL)
        p.words = try Transcriber.words(buf)
        p.measuredPace = p.words.flatMap { measurePace($0, lines: p.lines) }
        try save(p)
    }

    static func referenceWords(_ p: Project) async throws -> [TimedWord]? {
        guard let ref = p.referencePath else { return nil }
        return try Transcriber.words(try await VideoAudio.decode(URL(fileURLWithPath: ref), rate: 16000))
    }

    // MARK: - Timing per line

    struct LineTiming {
        var words: [TimedWord]
        /// For each script word, its spoken time if it could be matched (or interpolated).
        var scriptTimes: [(s: Double, e: Double)?]
        var spokenStart: Double? { words.first?.s }
        var spokenEnd: Double? { words.last?.e }
    }

    /// Give each spoken word to the line whose cue it falls after.
    static func assign(_ words: [TimedWord], to lines: [ScriptLine]) -> [Int: [TimedWord]] {
        var out: [Int: [TimedWord]] = [:]
        let sorted = lines.sorted { $0.start < $1.start }
        for w in words {
            let mid = (w.s + w.e) / 2
            guard let line = sorted.last(where: { $0.start - 0.6 <= mid }) else { continue }
            out[line.n, default: []].append(w)
        }
        return out
    }

    static func timing(_ p: Project, line: ScriptLine, words source: [TimedWord]? = nil) -> LineTiming? {
        guard let all = source ?? p.words else { return nil }
        let spoken = assign(all, to: p.lines)[line.n] ?? []
        return LineTiming(words: spoken, scriptTimes: align(script: line.words, spoken: spoken))
    }

    static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Same word, allowing for whisper's spelling of longer words ("permission" / "permissions").
    static func same(_ x: String, _ y: String) -> Bool {
        !x.isEmpty && (x == y || (x.count >= 4 && y.count >= 4 && (x.hasPrefix(y) || y.hasPrefix(x))))
    }

    /// How many script words an LCS alignment matches to spoken words.
    static func matchCount(script: [String], spoken: [TimedWord]) -> Int {
        let a = script.map(norm), b = spoken.map { norm($0.w) }
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            var cur = [Int](repeating: 0, count: b.count + 1)
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                cur[j] = same(a[i], b[j]) ? prev[j + 1] + 1 : max(prev[j], cur[j + 1])
            }
            prev = cur
        }
        return prev[0]
    }

    /// LCS match of script words to spoken words; unmatched script words are interpolated between their neighbours.
    static func align(script: [String], spoken: [TimedWord]) -> [(s: Double, e: Double)?] {
        let a = script.map(norm), b = spoken.map { norm($0.w) }
        let n = a.count, m = b.count
        guard n > 0 else { return [] }
        guard m > 0 else { return Array(repeating: nil, count: n) }
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = same(a[i], b[j]) ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var match = [Int?](repeating: nil, count: n)
        var i = 0, j = 0
        while i < n && j < m {
            if same(a[i], b[j]) { match[i] = j; i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { i += 1 }
            else { j += 1 }
        }
        var out: [(s: Double, e: Double)?] = match.map { $0.map { (spoken[$0].s, spoken[$0].e) } }
        // Fill gaps: spread unmatched words evenly across the time between matched neighbours.
        var k = 0
        while k < n {
            if out[k] != nil { k += 1; continue }
            var end = k
            while end < n && out[end] == nil { end += 1 }
            let left = k > 0 ? out[k - 1]!.e : spoken.first!.s
            let right = end < n ? out[end]!.s : spoken.last!.e
            if right > left {
                let step = (right - left) / Double(end - k)
                for q in k..<end { out[q] = (left + step * Double(q - k), left + step * Double(q - k + 1)) }
            }
            k = end
        }
        return out
    }

    /// Syllables per second over each line's spoken span (pauses inside a line count; gaps between lines don't).
    static func measurePace(_ words: [TimedWord], lines: [ScriptLine]) -> Double? {
        let byLine = assign(words, to: lines)
        var syl = 0, secs = 0.0
        for line in lines {
            guard let w = byLine[line.n], let s = w.first?.s, let e = w.last?.e, e - s > 0.5 else { continue }
            syl += Fit.syllables(w.map(\.w).joined(separator: " "))
            secs += e - s
        }
        return secs > 3 ? Double(syl) / secs : nil
    }

    // MARK: - Punch ranges

    /// Video-time range to re-record for a whole line: from just before its cue to past its deadline
    /// (or past where the last take actually ended), never into the neighbouring lines' speech.
    static func range(_ p: Project, line: ScriptLine) -> ClosedRange<Double> {
        let sorted = p.lines.sorted { $0.start < $1.start }
        let idx = sorted.firstIndex { $0.n == line.n } ?? 0
        let prev = idx > 0 ? sorted[idx - 1] : nil
        let next = idx + 1 < sorted.count ? sorted[idx + 1] : nil
        let t = timing(p, line: line)
        var lo = line.start - 0.3, hi = line.finish + 0.2
        if let s = t?.spokenStart { lo = min(lo, s - 0.1) }
        if let e = t?.spokenEnd { hi = max(hi, e + 0.15) }
        if let prev {
            let prevEnd = timing(p, line: prev)?.spokenEnd ?? prev.finish
            lo = max(lo, prevEnd + 0.05)
        }
        if let next {
            let nextStart = timing(p, line: next)?.spokenStart ?? next.start
            hi = min(hi, nextStart - 0.05)
        }
        lo = max(0, lo); hi = min(p.videoDuration, max(hi, lo + 0.2))
        return lo...hi
    }

    /// Range for script words `first...last` of a line, cut in the silences either side when there are any.
    static func range(_ p: Project, line: ScriptLine, words: ClosedRange<Int>) throws -> ClosedRange<Double> {
        guard let t = timing(p, line: line), !t.words.isEmpty else { throw ProjectError.noWords }
        guard let a = t.scriptTimes[safe: words.lowerBound] ?? nil,
              let b = t.scriptTimes[safe: words.upperBound] ?? nil else { throw ProjectError.noWords }
        let before = words.lowerBound > 0 ? t.scriptTimes[words.lowerBound - 1]?.e : nil
        let after = words.upperBound + 1 < t.scriptTimes.count ? t.scriptTimes[words.upperBound + 1]?.s : nil
        // Cut halfway into the gap to the neighbouring word, at most 120 ms away from the word itself.
        let lo: Double, hi: Double
        if let before { lo = max(before, a.s - 0.12, (before + a.s) / 2) } else { lo = max(a.s - 0.25, line.start - 0.3) }
        if let after { hi = min(after, b.e + 0.12, (after + b.e) / 2) } else { hi = b.e + 0.25 }
        return max(0, lo)...min(p.videoDuration, max(hi, lo + 0.1))
    }

    // MARK: - Fit report

    struct LineFit: Codable, Equatable {
        var n: Int
        var start: Double
        var finish: Double
        var window: Double
        var text: String
        var edited: Bool
        var words: Int
        var syllables: Int
        var estimated: Double
        var reference: Double?
        var spokenStart: Double?
        var spokenEnd: Double?
        var measured: Double?
        var status: String       // fits | tight | over | early | missing | unmapped
        var note: String
    }

    /// How far a read may start before its cue, and run past its finish, and still count as fitting.
    static let lead = 0.15, overrun = 0.05

    static func fit(_ p: Project) -> [LineFit] {
        let mine = p.words.map { assign($0, to: p.lines) }
        let ref = p.referenceWords.map { assign($0, to: p.lines) }
        let pace = p.pace, refPace = p.referencePace
        return p.lines.map { l in
            let syl = Fit.syllables(l.text)
            // What the reference voice said in this window is the best clock for it (the syllable count's bias cancels
            // out): its pace there, scaled by how much faster or slower the reader is than the reference voice.
            var linePace = pace
            if let r = ref?[l.n], let s = r.first?.s, let e = r.last?.e, e - s > 0.5, let refPace {
                let said = Fit.syllables(r.map(\.w).joined(separator: " "))
                if said > 0 { linePace = Double(said) / (e - s) * pace / refPace }
            }
            let est = Double(syl) / linePace
            var f = LineFit(n: l.n, start: l.start, finish: l.finish, window: r2(l.window), text: l.text,
                            edited: l.text != l.original, words: l.words.count, syllables: syl,
                            estimated: r2(est), status: "fits", note: "")
            if let r = ref?[l.n], let s = r.first?.s, let e = r.last?.e { f.reference = r2(e - s) }
            if p.unmapped?.contains(l.n) == true {
                f.status = "unmapped"
                f.note = "No times yet: map this line before recording"
                return f
            }

            let slack = l.window + lead + overrun - est
            if slack < 0 {
                f.status = "over"
                f.note = String(format: "About %.1f s too long at %.1f syllables/s; cut ~%d syllables", -slack, linePace,
                                Int((-slack * linePace).rounded(.up)))
            } else if slack < 0.08 * l.window {
                f.status = "tight"
                f.note = String(format: "Fits with %.1f s to spare; no room for a pause", slack)
            } else {
                f.note = String(format: "%.1f s to spare", slack)
            }
            if let w = mine?[l.n], let s = w.first?.s, let e = w.last?.e {
                f.spokenStart = r2(s); f.spokenEnd = r2(e); f.measured = r2(e - s)
                if e > l.finish + overrun {
                    f.status = "over"
                    f.note = String(format: "Recorded read ran %.2f s past the deadline (%@)", e - l.finish, ScriptParser.format(l.finish))
                } else if s < l.start - lead {
                    f.status = "early"
                    f.note = String(format: "Recorded read started %.2f s before the cue", l.start - s)
                } else {
                    f.note = String(format: "Recorded read fits with %.2f s to spare", l.finish - e)
                }
            } else if mine != nil {
                f.status = "missing"
                f.note = "No speech found in this line's window"
            }
            return f
        }
    }

    static func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
}

/// What the project list shows, without holding every project's words and passes in memory.
struct ProjectSummary: Identifiable, Equatable {
    var id: String
    var title: String
    var duration: Double
    var lineCount: Int
    var recorded: Bool
    var script: String?
    var updated: Date

    init(_ p: Project) {
        id = p.id
        title = p.title
        duration = p.videoDuration
        lineCount = p.lines.count
        recorded = !p.passes.isEmpty
        script = p.scriptPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        updated = p.updated
    }
}
