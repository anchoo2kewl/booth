import Foundation

/// `Booth studio-test [take.wav…]`: the octave measurement reads pink noise flat, and the tone match moves a dark
/// or a bright voice to the broadcast balance; for each take given, its balance against the target (dB per octave,
/// relative to the mids).
enum StudioTests {
    static func run(_ a: [String]) {
        var failed = false
        func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { failed = true } }
        func row(_ v: [Double]) -> String { v.map { String(format: "%6.1f", $0) }.joined() }
        let fs = 48000.0
        // pink noise (Voss–McCartney): equal energy per octave
        var rows = [Float](repeating: 0, count: 16), sum: Float = 0
        let pink: [Float] = (0..<Int(fs * 20)).map { i in
            let k = (i == 0 ? 0 : (i & -i).trailingZeroBitCount) % 16
            sum -= rows[k]; rows[k] = Float.random(in: -1...1); sum += rows[k]
            return (sum + Float.random(in: -1...1)) * 0.03
        }
        let flat = Studio.shape(Studio.spectrum(pink, fs: fs))
        check(flat[1...7].allSatisfy { abs($0) < 1.5 }, "pink noise reads flat 125 Hz–8 kHz: " + row(flat))
        // a voice-like signal (harmonics of 120 Hz), tilted dark and tilted bright, matched at full amount
        for (name, tilt) in [("dark", -3.0), ("bright", 0.0)] {
            var v: [Float] = (0..<Int(fs * 8)).map { i in
                let t = Double(i) / fs
                var s = 0.0
                for h in 1...80 { let f = 120.0 * Double(h); s += sin(2 * .pi * f * t + Double(h)) * pow(10, tilt * log2(f / 1000) / 20) / Double(h).squareRoot() }
                return Float(s * 0.02 * (0.6 + 0.4 * sin(2 * .pi * 3 * t)))
            }
            Studio.matchTone(&v, fs: fs, amount: 1)
            let got = Studio.shape(Studio.spectrum(Studio.speech(v, fs: fs), fs: fs)), want = Studio.shape(Studio.target)
            let err = zip(got, want).dropFirst().dropLast().map { abs($0 - $1) }.max() ?? 99
            check(err < 2.5, String(format: "a \(name) voice lands on the broadcast balance (worst octave off by %.1f dB)", err))
        }
        print("octaves    " + Studio.centres.map { String(format: "%6.0f", $0) }.joined())
        print("target     " + row(Studio.shape(Studio.target)))
        for path in a {
            guard let b = try? AudioIO.load(URL(fileURLWithPath: path)) else { print("can't read \(path)"); continue }
            let s = Studio.shape(Studio.spectrum(Studio.speech(b.samples, fs: b.sampleRate), fs: b.sampleRate))
            print(String((URL(fileURLWithPath: path).lastPathComponent + "           ").prefix(11)) + row(s))
        }
        print(failed ? "SOME FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }
}
