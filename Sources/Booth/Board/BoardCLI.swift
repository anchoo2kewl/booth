import AppKit
import AVFoundation
import Foundation
import SwiftUI

// Board from the command line (the same calls the MCP server makes). Outputs are compact on purpose.
//   Booth board list                                   drawings on go-draw
//   Booth board outline <id|url|file>                  a diagram's nodes, links, frames
//   Booth board create <spec.json> [title]             a go-draw drawing from a compact spec; prints its id
//   Booth board new <id|url|file> [lines.txt] [title]  a Board project from a diagram (auto-directed, rendered)
//   Booth board open <bundle.boothmotion> [title]      a Board project around an existing motion document
//   Booth board redirect <project>                     re-direct a diagram-made scene for the current lines
//   Booth board attach <project> <bundle> [--picture] [--lines]  attach a motion document (rendered by the app; --inline here)
//   Booth board adopt <project> [--picture] [--lines]  the render becomes the picture; the beats become the lines
//   Booth board render <project> [--inline]            re-render the picture if the scene changed (in the app's queue)
//   Booth board export <project> <out.mp4> [height] [fps] [h264|hevc|prores]
//   Booth board view-test <bundle> <out-dir> [t] [pre]  the editor's on-screen player in a window (window.png, snapshot.png)
//   Booth board-test <out-dir>                         end-to-end check (set BOOTH_PROJECTS_DIR to a scratch folder)

enum BoardCLI {
    static func run(_ cmd: String, _ a: [String]) -> Bool {
        guard cmd == "board" || cmd == "board-test" else { return false }
        // Renders run in the app (its render queue shows them, with progress). This process never becomes an app
        // itself, so Booth still opens normally while a render it asked for is going.
        if cmd == "board", let sub = a.first, ["attach", "adopt", "render"].contains(sub), !a.contains("--inline") {
            do { try delegated(sub, Array(a.dropFirst())) } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                if cmd == "board" { try await board(a) } else { try await BoardTests.run(a) }
                exit(0)
            } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
        }
        app.run()
        return true
    }

    /// attach / adopt / render with the picture rendered by the app (started in the background if it isn't running).
    static func delegated(_ sub: String, _ r: [String]) throws {
        guard let id = r.first else { usage() }
        var p = try ProjectStore.find(id)
        switch sub {
        case "attach":
            guard r.count >= 2 else { usage() }
            try BoardProject.attach(URL(fileURLWithPath: (r[1] as NSString).expandingTildeInPath), to: &p)
            if r.contains("--picture") || r.contains("--lines") { try BoardProject.adopt(&p, picture: r.contains("--picture"), lines: r.contains("--lines")) }
            p = try ProjectStore.save(p)
        case "adopt":
            try BoardProject.adopt(&p, picture: r.contains("--picture"), lines: r.contains("--lines"))
            p = try ProjectStore.save(p)
        default: break
        }
        let stale = BoardProject.isStale(p)
        if stale { try renderInApp(p.id) }
        p = try ProjectStore.find(p.id)
        switch sub {
        case "attach": print("attached \(BoardProject.document(p)?.bundle ?? "") to \(p.id)\(BoardProject.document(p)?.keepVideo == true ? " (keeps its video)" : "")")
        case "adopt": print("\(p.id): picture \(p.videoURL.lastPathComponent) (\(String(format: "%.1f", p.videoDuration)) s), \(p.lines.count) lines")
        default: print(stale ? "rendered" : "up to date")
        }
    }

    /// Queue the render in the app and follow it until it ends.
    static func renderInApp(_ id: String) throws {
        try ControlClient.ensureRunning(wait: 30)
        let r = try ControlClient.send(["action": "render", "project": id])
        if let e = r["error"] as? String { throw Control.ControlError(message: e) }
        guard let job = r["id"] as? String else { throw Control.ControlError(message: "the app didn't take the render") }
        print("rendering \(id) in Booth (job \(job); progress in Booth's toolbar)")
        var last = -1
        while true {
            Thread.sleep(forTimeInterval: 1)
            guard let s = try? ControlClient.send(["action": "jobs", "id": job]) else { continue }
            let status = s["status"] as? String ?? ""
            let pct = Int(((s["progress"] as? Double) ?? 0) * 100)
            if pct / 10 != last / 10, status == "running" {
                last = pct
                let left = (s["remaining"] as? Int).map { " (about \($0 / 60) min \($0 % 60) s left)" } ?? ""
                print("  \(pct)%\(left)")
            }
            switch status {
            case "done": return
            case "failed": throw Control.ControlError(message: s["error"] as? String ?? "render failed")
            case "cancelled": throw Control.ControlError(message: "render cancelled")
            default: continue
            }
        }
    }

    private static func usage() -> Never {
        print("usage: Booth board list | outline <ref> | create <spec.json> [title] | new <ref> [lines.txt] [title] | open <bundle> [title] | attach <project> <bundle> | redirect <project> | resolution <project> 1080|1440|4k | render <project> | export <project> <out.mp4> [height] [fps] [codec]")
        exit(2)
    }

    @MainActor
    static func board(_ a: [String]) async throws {
        guard let sub = a.first else { usage() }
        let r = Array(a.dropFirst())
        switch sub {
        case "list":
            for d in try await GoDrawClient.shared.list() { print("\(d.id)  \(d.title)  \(d.updated_at ?? "")") }
        case "outline":
            guard let ref = r.first else { usage() }
            let (d, _) = try await BoardProject.loadDiagram(ref)
            print(try json(d.outline()))
        case "create":
            guard let path = r.first else { usage() }
            let spec = try DiagramSpec.decode(try Data(contentsOf: URL(fileURLWithPath: path)))
            let title = r.count > 1 ? r[1] : spec.title ?? "Board diagram"
            let c = GoDrawClient.shared
            let id = try await c.create(title: title)
            try await c.save(id, title: title, elements: spec.elements())
            print("\(id)  \(c.editURL(id).absoluteString)")
        case "new":
            guard let ref = r.first else { usage() }
            let (d, src) = try await BoardProject.loadDiagram(ref)
            let lines = r.count > 1 ? try readLines(URL(fileURLWithPath: r[1])) : []
            let p = try await BoardProject.create(diagram: d, ref: src, lines: lines, title: r.count > 2 ? r[2] : nil)
            print("\(p.id)  \(String(format: "%.1f", p.videoDuration)) s  \(p.lines.count) lines")
        case "open":
            guard let path = r.first else { usage() }
            let p = try await BoardProject.create(bundle: URL(fileURLWithPath: path), title: r.count > 1 ? r[1] : nil)
            print("\(p.id)  \(String(format: "%.1f", p.videoDuration)) s  \(p.lines.count) lines")
        case "redirect":
            guard let id = r.first else { usage() }
            var p = try ProjectStore.find(id)
            try BoardProject.redirect(p)
            try await BoardProject.renderIfNeeded(&p)
            try ProjectStore.save(p)
            print("re-directed \(p.id)")
        case "attach":
            guard r.count >= 2 else { usage() }
            var p = try ProjectStore.find(r[0])
            try BoardProject.attach(URL(fileURLWithPath: (r[1] as NSString).expandingTildeInPath), to: &p)
            if r.contains("--picture") || r.contains("--lines") { try BoardProject.adopt(&p, picture: r.contains("--picture"), lines: r.contains("--lines")) }
            try await BoardProject.renderIfNeeded(&p)
            try ProjectStore.save(p)
            print("attached \(BoardProject.document(p)?.bundle ?? "") to \(p.id)\(BoardProject.document(p)?.keepVideo == true ? " (keeps its video)" : "")")
        case "adopt":
            // board adopt <project> [--picture] [--lines]: the render becomes the picture; the beats become the lines
            guard let id = r.first else { usage() }
            var p = try ProjectStore.find(id)
            try BoardProject.adopt(&p, picture: r.contains("--picture"), lines: r.contains("--lines"))
            try await BoardProject.renderIfNeeded(&p)
            p = try ProjectStore.save(p)
            print("\(p.id): picture \(p.videoURL.lastPathComponent) (\(String(format: "%.1f", p.videoDuration)) s), \(p.lines.count) lines")
        case "resolution":
            // board resolution <project> 1080|1440|2160 (or 4k): the picture renders at that height next time
            guard r.count >= 2, let h = r[1].lowercased() == "4k" ? 2160 : Double(r[1].lowercased().replacingOccurrences(of: "p", with: "")) else { usage() }
            var p = try ProjectStore.find(r[0])
            try BoardProject.setOutputHeight(&p, h)
            try ProjectStore.save(p)
            print("\(p.id): picture \(Int(BoardProject.document(p)?.outputHeight ?? h))p\(BoardProject.isStale(p) ? " (renders again)" : "")")
        case "render":
            guard let id = r.first else { usage() }
            var p = try ProjectStore.find(id)
            let stale = BoardProject.isStale(p)
            try await BoardProject.renderIfNeeded(&p)
            try ProjectStore.save(p)
            print(stale ? "rendered" : "up to date")
        case "view-test":
            // The editor's on-screen player in a real window: does it draw? (writes window.png and snapshot.png)
            guard r.count >= 2 else { usage() }
            let b = URL(fileURLWithPath: r[0]), out = URL(fileURLWithPath: r[1], isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            NSApplication.shared.setActivationPolicy(.regular)
            let p = MotionPlayer(bundle: b, offscreen: false)
            let w = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 450), styleMask: [.titled], backing: .buffered, defer: false)
            if r.count > 3 { try await p.load() }   // load before it's in a window, as the editor does
            w.contentView = NSHostingView(rootView: GeometryReader { _ in ZStack(alignment: .topLeading) { Color.black; PlayerView(webView: p.webView) } }.frame(width: 800, height: 450))
            w.makeKeyAndOrderFront(nil)
            if r.count <= 3 { try await p.load() }
            try await p.seek(Double(r.count > 2 ? r[2] : "30") ?? 30)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let info = try await p.eval("JSON.stringify({iw: innerWidth, ih: innerHeight, t: boothMotion.time, st: document.querySelector('.bm-stage') && document.querySelector('.bm-stage').style.transform})")
            print(info ?? "")
            print("window \(w.windowNumber)"); fflush(stdout)
            let shot = Process(); shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", out.appendingPathComponent("window.png").path]
            try shot.run(); shot.waitUntilExit()
            try MotionRender.writePNG(try await p.frame(at: Double(r.count > 2 ? r[2] : "30") ?? 30, size: CGSize(width: 800, height: 450)), to: out.appendingPathComponent("snapshot.png"))
        case "export":
            guard r.count >= 2 else { usage() }
            var p = try ProjectStore.find(r[0])
            try await BoardProject.renderIfNeeded(&p)
            try ProjectStore.save(p)
            let format: ExportSettings.Format = r.count > 4 ? (r[4] == "hevc" ? .hevc : r[4] == "prores" ? .prores422 : .h264) : .h264
            let t0 = Date()
            try await export(p, to: URL(fileURLWithPath: r[1]), height: r.count > 2 ? Int(r[2]) : nil, fps: r.count > 3 ? Double(r[3]) : nil, format: format)
            print(String(format: "%@ (%.1f s)", r[1], Date().timeIntervalSince(t0)))
        default:
            usage()
        }
    }

    // MARK: Helpers (tests and the MCP server use these too)

    static func readLines(_ url: URL) throws -> [ScriptLine] {
        if ["srt", "vtt", "md"].contains(url.pathExtension.lowercased()) { return try LineImport.lines(from: url, duration: 3600) }
        return BoardProject.timedLines(BoardProject.split(text: try String(contentsOf: url, encoding: .utf8)))
    }

    /// Export through the shared pipeline: the rendered picture with the project's voice track and finishing.
    @discardableResult
    static func export(_ p: Project, to url: URL, height: Int? = nil, fps: Double? = nil, format: ExportSettings.Format = .h264) async throws -> URL {
        var s = ExportSettings()
        s.format = format
        s.height = height
        s.fps = fps
        s.quality = .high
        let p = BoardProject.pictureProject(p)
        let comp = try VoiceOverCompositor.forProject(p)
        let f = FinishSettings.of(p)
        let job = ExportJob(project: p, compositor: comp, naturalSize: nil, naturalFPS: BoardProject.document(p)?.fps,
                            captions: Captions.read(p.timeline), captionStyle: f.captionStyle)
        try await ExportService.export(job, settings: s, to: url)
        return url
    }

    static func json(_ o: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self)
    }
}
