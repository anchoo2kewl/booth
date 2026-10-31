import AVFoundation
import CoreGraphics
import Foundation
import Vision

// What happens in a project's picture, worked out once and cached so an agent can understand a long session without
// watching it: segments (split where the frontmost window changes or the picture cuts to something else), what the
// user did in each (clicks, typing, shortcuts, scrolling, idle), the text on screen (OCR of one frame per segment),
// and where someone is speaking. Everything is on the picture's source clock (a Stage recording's clock, or the
// video's own) and mapped to the timeline when reported, so it stays right after cuts.

struct SessionAnalysis: Codable {
    static let version = 3

    struct Segment: Codable {
        var s: Double
        var e: Double
        var app: String?
        var title: String?
        var clicks = 0
        var keys = 0
        var typed: String?
        var shortcuts: [String] = []
        var scrolls = 0
        var idle = false
        var ocr: [String]?
    }

    struct Span: Codable, Hashable {
        var s: Double
        var e: Double
    }

    /// Source files and their modification times; a change invalidates the cache.
    var key: String
    var duration: Double
    var width: Int?
    var height: Int?
    var fps: Double?
    var stage: Bool
    var segments: [Segment]
    var speech: [Span]
    /// Stretches of 3 s or more with no input at all (Stage recordings).
    var idle: [Span]
    var scenes: [Double]

    // MARK: Cache

    static func cacheURL(_ p: Project) -> URL { MCPCache.dir(p).appendingPathComponent("analysis.json") }

    /// The cached analysis, or a fresh one (saved for next time).
    static func of(_ p: Project) throws -> SessionAnalysis {
        let inputs = try Inputs(p)
        let key = inputs.key
        if let d = try? Data(contentsOf: cacheURL(p)), let a = try? JSONDecoder().decode(SessionAnalysis.self, from: d), a.key == key {
            return a
        }
        let a = try make(inputs)
        if let d = try? JSONEncoder().encode(a) { try? d.write(to: cacheURL(p), options: .atomic) }
        return a
    }

    /// What the analysis reads.
    struct Inputs {
        var picture: URL
        var recording: RecordingDocument?
        /// Speech source and where its first sample sits on the picture's source clock.
        var audio: URL?
        var audioStart: Double
        var key: String

        init(_ p: Project) throws {
            if let rec = StageProject.recordingURL(p), let doc = try? RecordingDocument.load(rec), let screen = doc.screenURL {
                picture = screen
                recording = doc
                if let mic = doc.micURL {
                    audio = mic; audioStart = doc.manifest.streams["mic"]?.start ?? 0
                } else if let sys = doc.systemURL {
                    audio = sys; audioStart = doc.manifest.streams["system"]?.start ?? 0
                } else {
                    audio = nil; audioStart = 0
                }
            } else {
                guard let pic = Transcript.pictureSourceURL(p) ?? (p.videoPath.isEmpty ? nil : URL(fileURLWithPath: p.videoPath)) else {
                    throw MCPError("This project has no picture")
                }
                picture = pic
                recording = nil
                // A voiced Booth project: the takes are what's said. Otherwise the picture's own sound.
                audio = p.hasComposite ? p.compositeURL : pic
                audioStart = 0
            }
            let files = [picture, audio, recording.map { $0.url.appendingPathComponent(RecordingFormat.eventsFile) }].compactMap { $0 }
            key = "v\(SessionAnalysis.version)|" + files.map { u -> String in
                let m = (try? FileManager.default.attributesOfItem(atPath: u.path))
                let t = (m?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                return "\(u.path)@\(Int(t))#\(m?[.size] as? Int ?? 0)"
            }.joined(separator: "|")
        }
    }

    // MARK: Making it

    static func make(_ inp: Inputs) throws -> SessionAnalysis {
        let clock = Date()
        func lap(_ what: String) {
            if ProcessInfo.processInfo.environment["BOOTH_MCP_TIMING"] != nil {
                FileHandle.standardError.write(Data(String(format: "%@ %.2f s\n", what, Date().timeIntervalSince(clock)).utf8))
            }
        }
        let asset = AVURLAsset(url: inp.picture)
        let (duration, size, fps) = try Blocking.run { () -> (Double, CGSize?, Double?) in
            let d = try await asset.load(.duration).seconds
            let v = try await asset.loadTracks(withMediaType: .video).first
            let sz = try await v?.load(.naturalSize)
            let r = try await v?.load(.nominalFrameRate)
            return (d, sz, r.map(Double.init))
        }
        lap("probe")
        let scenes = sceneCuts(asset, duration: duration)
        lap("scenes")
        let ev = inp.recording?.events

        // Boundaries: window changes and picture cuts, at least `minLen` apart.
        var cuts: [Double] = scenes
        if let ev { cuts += ev.windows.map(\.t).filter { $0 > 0.5 } }
        cuts.sort()
        var minLen = 2.0
        var bounds = merge(cuts, duration: duration, minLen: minLen)
        while bounds.count > 61 { minLen *= 1.5; bounds = merge(cuts, duration: duration, minLen: minLen) }

        // Long stretches are split evenly, so each part gets its own on-screen text (and a script beat its own window).
        var fine: [Double] = [bounds[0]]
        for b in bounds.dropFirst() {
            let a = fine.last!, n = Int(((b - a) / 12).rounded(.up))
            if n > 1 { for k in 1..<n { fine.append(r2(a + (b - a) * Double(k) / Double(n))) } }
            fine.append(b)
        }
        bounds = fine

        var segs: [Segment] = []
        for i in 0..<(bounds.count - 1) {
            var g = Segment(s: bounds[i], e: bounds[i + 1])
            if let ev {
                if let w = ev.windows.last(where: { $0.t <= g.s + 0.5 }) ?? ev.windows.first {
                    g.app = w.app.isEmpty ? nil : w.app
                    g.title = w.title.isEmpty ? nil : String(w.title.prefix(60))
                }
                let inSeg = { (t: Double) in t >= g.s && t < g.e }
                g.clicks = ev.clicks.filter { $0.isDown && inSeg($0.t) }.count
                let downs = ev.keys.filter { $0.isDown && inSeg($0.t) }
                g.keys = downs.count
                var typed = ""
                var shortcuts: [String] = []
                for k in downs {
                    let mods = Set(k.modifiers)
                    if mods.contains("cmd") || mods.contains("ctrl") {
                        let s = (mods.contains("ctrl") ? "⌃" : "") + (mods.contains("alt") ? "⌥" : "") + (mods.contains("shift") ? "⇧" : "")
                            + (mods.contains("cmd") ? "⌘" : "") + k.chars.uppercased()
                        if !shortcuts.contains(s) { shortcuts.append(s) }
                    } else if k.keyCode == 51 {
                        if !typed.isEmpty { typed.removeLast() }
                    } else if k.keyCode == 36 {
                        typed += " ⏎ "
                    } else {
                        typed += k.chars
                    }
                }
                let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { g.typed = t.count > 40 ? String(t.prefix(40)) + "…" : t }
                g.shortcuts = Array(shortcuts.prefix(6))
                g.scrolls = ev.scrolls.filter { inSeg($0.t) }.count
                g.idle = g.clicks == 0 && g.keys == 0 && g.scrolls == 0 && !ev.moves.contains { inSeg($0.t) }
            }
            segs.append(g)
        }

        // Text on screen: one frame in the middle of each segment.
        for i in segs.indices {
            segs[i].ocr = ocr(asset, at: (segs[i].s + segs[i].e) / 2)
        }

        lap("ocr")
        var speech: [Span] = []
        if let a = inp.audio, let buf = try? loadAudio(a) {
            speech = vad(buf).map { Span(s: $0.s + inp.audioStart, e: $0.e + inp.audioStart) }
        }

        lap("speech")
        var idle: [Span] = []
        if let ev {
            var ts = ev.clicks.map(\.t) + ev.keys.map(\.t) + ev.scrolls.map(\.t)
            // Movement counts too, but not the per-refresh samples of a still cursor.
            ts += ev.moves.map(\.t)
            ts.sort()
            var last = 0.0
            for t in ts + [duration] {
                if t - last >= 3 { idle.append(Span(s: r2(last), e: r2(t))) }
                last = max(last, t)
            }
        }

        return SessionAnalysis(key: inp.key, duration: duration, width: size.map { Int($0.width) }, height: size.map { Int($0.height) },
                               fps: fps, stage: inp.recording != nil, segments: segs, speech: speech, idle: idle, scenes: scenes)
    }

    static func merge(_ cuts: [Double], duration: Double, minLen: Double) -> [Double] {
        var b = [0.0]
        for c in cuts where c - b.last! >= minLen && duration - c >= minLen { b.append(c) }
        b.append(duration)
        return b.map(r2)
    }

    static func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    /// Times where the picture changes a lot from one sample to the next (a window switch, a new slide, a cut).
    static func sceneCuts(_ asset: AVURLAsset, duration: Double) -> [Double] {
        let step = duration > 600 ? 2.0 : duration > 120 ? 1.0 : 0.5
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 128, height: 128)
        g.requestedTimeToleranceBefore = CMTime(seconds: step / 2, preferredTimescale: 600)
        g.requestedTimeToleranceAfter = CMTime(seconds: step / 2, preferredTimescale: 600)
        // Difference between consecutive samples: the share of 64×36 cells that changed noticeably. A window switch
        // or a new slide changes many cells; typing, a cursor or a progress bar changes few.
        var prev: [UInt8]?
        var diffs: [(t: Double, d: Double)] = []
        var t = 0.0
        while t < duration {
            if let img = try? Blocking.run({ try await g.image(at: CMTime(seconds: t, preferredTimescale: 600)).image }) {
                let px = gray(img, w: 64, h: 36)
                if let prev {
                    var changed = 0
                    for i in px.indices where abs(Int(px[i]) - Int(prev[i])) > 12 { changed += 1 }
                    diffs.append((t, Double(changed) / Double(px.count)))
                }
                prev = px
            }
            t += step
        }
        if ProcessInfo.processInfo.environment["BOOTH_MCP_TIMING"] != nil {
            FileHandle.standardError.write(Data(diffs.map { String(format: "%.1f:%.3f", $0.t, $0.d) }.joined(separator: " ").utf8 + [10]))
        }
        // A cut: a clear change that's a local peak (a build that animates over several samples counts once).
        var out: [Double] = []
        for (i, x) in diffs.enumerated() where x.d >= 0.06 {
            let before = i > 0 ? diffs[i - 1].d : 0, after = i + 1 < diffs.count ? diffs[i + 1].d : 0
            if x.d >= before && x.d >= after { out.append(r2(x.t)) }
        }
        return out
    }

    static func gray(_ img: CGImage, w: Int, h: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return buf }
        ctx.interpolationQuality = .low
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return buf
    }

    /// The text on screen at `t`, top to bottom, trimmed to what's worth reading.
    static func ocr(_ asset: AVURLAsset, at t: Double) -> [String] {
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 1920, height: 1920)
        g.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        g.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let img = try? Blocking.run({ try await g.image(at: CMTime(seconds: t, preferredTimescale: 600)).image }) else { return [] }
        return recognize(img)
    }

    static func recognize(_ img: CGImage, maxLines: Int = 8) -> [String] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        try? VNImageRequestHandler(cgImage: img).perform([req])
        let obs = (req.results ?? []).compactMap { o -> (String, CGRect)? in
            guard let s = o.topCandidates(1).first, s.confidence > 0.4 else { return nil }
            let text = s.string.trimmingCharacters(in: .whitespaces)
            return text.count >= 3 ? (text, o.boundingBox) : nil
        }
        // Bigger text first (titles, headings), then reading order.
        let ranked = obs.sorted { a, b in
            abs(a.1.height - b.1.height) > 0.004 ? a.1.height > b.1.height : a.1.maxY > b.1.maxY
        }
        var seen = Set<String>()
        var out: [String] = []
        var total = 0
        for (s, _) in ranked where !seen.contains(s.lowercased()) {
            seen.insert(s.lowercased())
            let line = s.count > 60 ? String(s.prefix(60)) + "…" : s
            out.append(line)
            total += line.count
            if out.count >= maxLines || total > 220 { break }
        }
        return out
    }

    static func loadAudio(_ url: URL) throws -> AudioBuffer {
        if url.pathExtension.lowercased() == "wav" { return AudioIO.resample(try AudioIO.load(url), to: 16000) }
        return try Blocking.run { try await VideoAudio.decode(url, rate: 16000) }
    }

    /// Where someone is talking: 30 ms frames well above the noise floor, short gaps filled, blips dropped.
    static func vad(_ a: AudioBuffer) -> [Span] {
        let hop = max(1, Int(a.sampleRate * 0.03))
        let n = a.samples.count / hop
        guard n > 10 else { return [] }
        var db = [Double](repeating: -120, count: n)
        for i in 0..<n {
            var ms: Float = 0
            for j in 0..<hop { let v = a.samples[i * hop + j]; ms += v * v }
            db[i] = 10 * log10(max(Double(ms) / Double(hop), 1e-12))
        }
        let sorted = db.sorted()
        let floor = sorted[n / 10]
        let loud = sorted[min(n - 1, n * 95 / 100)]
        guard loud - floor > 12 else { return [] }   // nothing stands out: no speech
        let th = max(floor + 10, loud - 30)
        var spans: [Span] = []
        var start: Int?
        for i in 0...n {
            let on = i < n && db[i] > th
            if on, start == nil { start = i }
            if !on, let s = start {
                spans.append(Span(s: Double(s) * 0.03, e: Double(i) * 0.03))
                start = nil
            }
        }
        var merged: [Span] = []
        for s in spans {
            if let l = merged.last, s.s - l.e < 0.35 { merged[merged.count - 1].e = s.e } else { merged.append(s) }
        }
        return merged.filter { $0.e - $0.s >= 0.2 }.map { Span(s: r2($0.s), e: r2($0.e)) }
    }
}

/// Per-project scratch space for the MCP (analysis, thumbnails, previews, edit history), inside the project folder.
enum MCPCache {
    static func dir(_ p: Project) -> URL {
        let d = p.dir.appendingPathComponent(".mcp", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
}

struct MCPError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
