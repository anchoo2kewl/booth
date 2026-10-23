import AppKit
import SwiftUI

@main
enum Entry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "mcp" {
            MCPServer.run()
        } else if args.first == "process" {
            process(Array(args.dropFirst()))
        } else if args.first == "render-prompter" {
            MainActor.assumeIsolated { renderPrompter(Array(args.dropFirst())) }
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

    /// `Booth render-prompter <out.png> <width> <height> <fontSize> <text> [next]`: render the prompter layout
    /// to a PNG, to check that long lines fit.
    @MainActor
    static func renderPrompter(_ a: [String]) {
        guard a.count >= 5, let w = Double(a[1]), let h = Double(a[2]), let size = Double(a[3]) else {
            print("usage: Booth render-prompter <out.png> <width> <height> <fontSize> <text> [next]"); exit(2)
        }
        let line = ScriptLine(n: 4, start: 20.2, finish: 27.8, onScreen: "", text: a[4], original: a[4])
        let next = a.count > 5 ? ScriptLine(n: 5, start: 28.4, finish: 33.6, onScreen: "", text: a[5], original: a[5]) : nil
        let card = PrompterCard(line: line, count: 10, next: next, selection: nil, fontSize: size, live: true, t: 23,
                                badge: "REC", cueStart: line.start)
            .padding(.horizontal, 28).padding(.vertical, 18)
            .frame(width: w, height: h)
            .background(Color.black)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
        let r = ImageRenderer(content: card)
        r.scale = 1
        guard let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { print("render failed"); exit(1) }
        try? png.write(to: URL(fileURLWithPath: a[0]))
        print(a[0])
    }
}
