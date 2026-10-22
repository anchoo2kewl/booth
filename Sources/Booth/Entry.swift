import Foundation

@main
enum Entry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "mcp" {
            MCPServer.run()
        } else if args.first == "process" {
            process(Array(args.dropFirst()))
        } else {
            BoothApp.main()
        }
    }

    /// `Booth process <in> <out> [preset] [settings-json]`: run the cleanup chain headlessly.
    static func process(_ a: [String]) {
        guard a.count >= 2 else { print("usage: Booth process <in.wav> <out.wav> [preset] [settings-json]"); exit(2) }
        do {
            var s = Preset.all.first { $0.name == (a.count > 2 ? a[2] : "SM57") }?.settings ?? ChainSettings()
            if a.count > 3, let o = try JSONSerialization.jsonObject(with: Data(a[3].utf8)) as? [String: Any] {
                s = try ChainSettings.merged(o, over: s)
            }
            let input = try AudioIO.load(URL(fileURLWithPath: a[0]))
            for t in DSP.findTones(input.samples, fs: input.sampleRate, minExcessDb: s.toneMinExcessDb) {
                print(String(format: "tone %.0f Hz, +%.1f dB", t.freq, t.excessDb))
            }
            let out = try Processor.run(input, settings: s)
            try AudioIO.save(out, to: URL(fileURLWithPath: a[1]), format: .pcm24)
            print(a[1])
        } catch {
            print("error: \(error.localizedDescription)"); exit(1)
        }
    }
}
