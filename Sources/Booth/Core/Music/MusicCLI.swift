import Foundation

/// `Booth music …` and `Booth music-test`: background music headlessly (and the API the MCP calls into).
enum MusicCLI {
    static let usage = """
    usage:
      Booth music generate <out.wav> [mood=calm tempo=76 key=2 minor=false seed=1 length=60 intensity=0.6 drums=true sections=4,20]
      Booth music analyze <file>
      Booth music search <query…> [--by] [--n 8]
      Booth music get <openverse-id> [--by]
      Booth music library [folder…]
      Booth music add <project> (gen [spec key=value…] | <file>)
      Booth music mix <project> [key=value…]   (auto=true bed=-12 (LU under the voice while it speaks) band=6 pause=6 (dB louder when nobody speaks) master=-14 duck=8 attack=0.15 release=0.8 fadein=1 fadeout=2.5 dip=-3 offset=0 loop=true gain=-20)
      Booth music report <project>
      Booth music preview <project> <from> <to>
      Booth music remove <project>
      Booth music credits <project>
      Booth music keep <project> [name=…] [owner=…]   (keep its generated music in the library, owned by you)
      Booth music owner [name]                      (who music made in Booth is copyright of)
    """

    /// Handles `music …` and `music-test`; false for any other command.
    static func run(_ cmd: String, _ a: [String]) -> Bool {
        switch cmd {
        case "music":
            do { try music(a) } catch { print("error: \(error.localizedDescription)"); exit(1) }
            return true
        case "music-test":
            MusicTests.run(a)
            return true
        default:
            return false
        }
    }

    static func kv(_ a: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for s in a { if let i = s.firstIndex(of: "=") { out[String(s[..<i])] = String(s[s.index(after: i)...]) } }
        return out
    }

    static func spec(_ o: [String: String], base: MusicSpec = MusicSpec()) -> MusicSpec {
        var s = base
        if let m = o["mood"].flatMap(MusicMood.init(rawValue:)) { s.mood = m }
        if let v = o["tempo"].flatMap(Double.init) { s.tempo = v }
        if let v = o["key"] {
            if let k = Int(v) { s.key = k } else if let k = MusicSpec.keyNames.firstIndex(where: { $0.lowercased() == v.lowercased() }) { s.key = k }
        }
        if let v = o["minor"] { s.minor = v == "true" || v == "1" }
        if let v = o["seed"].flatMap(UInt64.init) { s.seed = v }
        if let v = o["length"].flatMap(Double.init) { s.length = v }
        if let v = o["intensity"].flatMap(Double.init) { s.intensity = v }
        if let v = o["drums"] { s.drums = v == "true" || v == "1" || v == "on" }
        if let v = o["sections"] { s.sections = v.split(separator: ",").compactMap { Double($0) } }
        if let v = o["lufs"].flatMap(Double.init) { s.targetLUFS = v }
        return s
    }

    static func music(_ a: [String]) throws {
        guard let sub = a.first else { print(usage); exit(2) }
        let rest = Array(a.dropFirst())
        switch sub {
        case "generate":
            guard let out = rest.first else { print(usage); exit(2) }
            let s = spec(kv(Array(rest.dropFirst())))
            let t0 = Date()
            let buf = MusicGenerator.render(s)
            let dt = Date().timeIntervalSince(t0)
            let w = try WavWriter(url: URL(fileURLWithPath: out), sampleRate: Int(buf.sampleRate), channels: 2, format: .pcm24)
            try w.write(buf.interleaved)
            try w.close()
            let an = MusicAnalysis.of(buf)
            print("\(out): \(s.summary), rendered in \(String(format: "%.1f", dt)) s")
            print(an.summary)
            if !an.problems.isEmpty { print("problems: " + an.problems.joined(separator: "; ")) }
        case "analyze":
            guard let f = rest.first else { print(usage); exit(2) }
            let buf = try MusicIO.loadStereo(URL(fileURLWithPath: f), rate: 48000)
            let an = MusicAnalysis.of(buf)
            print(an.summary)
            if !an.problems.isEmpty { print("problems: " + an.problems.joined(separator: "; ")) }
        default:
            try MusicCommands.run(sub, rest)
        }
    }
}
