import Accelerate
import Foundation

/// A spoken word with its time in seconds (on whatever timeline the audio was on).
struct TimedWord: Codable, Hashable {
    var w: String
    var s: Double
    var e: Double
    /// Whisper's confidence in the word (lowest token probability, 0…1), when known.
    var p: Double? = nil
}

enum TranscriberError: LocalizedError {
    case missing(String), failed(String)
    var errorDescription: String? {
        switch self {
        case let .missing(what): return "\(what) isn't installed. Run scripts/install-models.sh."
        case let .failed(msg): return "Transcription failed: \(msg)"
        }
    }
}

/// Word-level transcription through whisper.cpp's `whisper-cli`, then tightened against the audio envelope
/// (whisper stretches each word to the start of the next, which would hide gaps and overruns).
enum Transcriber {
    static var modelURL: URL? {
        let dir = Processor.supportDir.appendingPathComponent("models", isDirectory: true)
        for name in ["ggml-small.en.bin", "ggml-base.en.bin"] {
            let u = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    static var cliURL: URL? {
        ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func words(_ buf: AudioBuffer) throws -> [TimedWord] {
        guard let cli = cliURL else { throw TranscriberError.missing("whisper-cli (brew install whisper-cpp)") }
        guard let model = modelURL else { throw TranscriberError.missing("The whisper model") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("booth-stt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let audio = AudioIO.resample(buf, to: 16000)
        let wav = tmp.appendingPathComponent("in.wav")
        try AudioIO.save(audio, to: wav, format: .pcm24)
        let base = tmp.appendingPathComponent("out")

        let p = Process()
        p.executableURL = cli
        p.arguments = ["-m", model.path, "-f", wav.path, "-ml", "1", "-sow", "-oj", "-ojf", "-of", base.path,
                       "-np", "-l", "en", "-sns", "-t", String(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw TranscriberError.failed(String(data: errData, encoding: .utf8)?.split(separator: "\n").last.map(String.init) ?? "exit \(p.terminationStatus)")
        }
        let json = try Data(contentsOf: base.appendingPathExtension("json"))
        guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let segs = root["transcription"] as? [[String: Any]] else { throw TranscriberError.failed("unexpected JSON") }

        var out: [TimedWord] = []
        for seg in segs {
            guard let off = seg["offsets"] as? [String: Any], let from = off["from"] as? Double ?? (off["from"] as? Int).map(Double.init),
                  let to = off["to"] as? Double ?? (off["to"] as? Int).map(Double.init),
                  let text = (seg["text"] as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
                  !text.hasPrefix("["), !text.hasPrefix("(") else { continue }
            // -sow can still glue punctuation-only tokens on as their own segment; fold them into the previous word.
            if text.allSatisfy({ $0.isPunctuation }), !out.isEmpty {
                out[out.count - 1].w += text
                continue
            }
            // -ojf adds each token's probability; the word's confidence is its least certain token.
            let probs = (seg["tokens"] as? [[String: Any]] ?? []).compactMap { t -> Double? in
                // Special tokens and punctuation say nothing about whether the word itself was heard right.
                guard let tx = t["text"] as? String, !tx.hasPrefix("[_"),
                      !tx.trimmingCharacters(in: .whitespaces).allSatisfy({ $0.isPunctuation }) else { return nil }
                return t["p"] as? Double
            }
            out.append(TimedWord(w: text, s: from / 1000, e: to / 1000, p: probs.min()))
        }
        return tighten(out, audio: buf)
    }

    /// Pull each word's edges in to where the audio is actually above the speech threshold.
    static func tighten(_ words: [TimedWord], audio: AudioBuffer) -> [TimedWord] {
        let hop = max(1, Int(audio.sampleRate * 0.01))
        let env = envelope(audio.samples, hop: hop)
        guard !env.isEmpty else { return words }
        let sorted = env.sorted()
        // Clamp the floor: unrecorded stretches of a composite are digital silence.
        let floorDb = max(DSP.gainToDb(sorted[sorted.count / 10]), -80)
        let loudDb = DSP.gainToDb(sorted[sorted.count * 95 / 100])
        // 1/3 of the way from the floor to loud speech, in dB.
        let thr = Float(pow(10, (floorDb + (loudDb - floorDb) / 3) / 20))
        func idx(_ t: Double) -> Int { min(env.count - 1, max(0, Int(t * audio.sampleRate) / hop)) }
        func time(_ i: Int) -> Double { Double(i * hop) / audio.sampleRate }

        return words.map { w in
            var a = idx(w.s), b = idx(w.e)
            guard b > a else { return w }
            while a < b && env[a] < thr { a += 1 }
            while b > a && env[b] < thr { b -= 1 }
            if a >= b { return snap(w, env: env, thr: thr, idx: idx, time: time) }
            var t = w
            t.s = max(w.s, time(a) - 0.02)
            t.e = min(w.e, time(b + 1) + 0.03)
            return t
        }
    }

    /// Whisper sometimes places a word wholly inside a pause (typically at a sentence break). Move it onto the
    /// nearest speech within 0.6 s, keeping its length but never running into the following silence.
    private static func snap(_ w: TimedWord, env: [Float], thr: Float,
                             idx: (Double) -> Int, time: (Int) -> Double) -> TimedWord {
        let a = idx(w.s), b = idx(w.e), reach = idx(0.6) - idx(0), len = max(1, b - a)
        var fwd = b + 1
        while fwd < min(env.count, b + reach) && env[fwd] < thr { fwd += 1 }
        var back = a - 1
        while back > max(-1, a - reach) && env[back] < thr { back -= 1 }
        let hasFwd = fwd < min(env.count, b + reach), hasBack = back > max(-1, a - reach)
        guard hasFwd || hasBack else { return w }
        var t = w
        if hasFwd && (!hasBack || fwd - b <= a - back) {
            var end = fwd
            while end + 1 < min(env.count, fwd + len) && env[end + 1] >= thr { end += 1 }
            t.s = time(fwd) - 0.02
            t.e = time(end + 1) + 0.03
        } else {
            var start = back
            while start - 1 > max(-1, back - len) && env[start - 1] >= thr { start -= 1 }
            t.s = time(start) - 0.02
            t.e = time(back + 1) + 0.03
        }
        return t
    }

    static func envelope(_ x: [Float], hop: Int) -> [Float] {
        guard x.count >= hop else { return [] }
        var out = [Float](repeating: 0, count: x.count / hop)
        x.withUnsafeBufferPointer { p in
            for i in 0..<out.count {
                var r: Float = 0
                vDSP_rmsqv(p.baseAddress! + i * hop, 1, &r, vDSP_Length(hop))
                out[i] = r
            }
        }
        return out
    }
}
