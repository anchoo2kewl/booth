import AVFoundation
import CoreGraphics
import Foundation

/// `Booth board-test <out-dir>`: a sample SaaS architecture written as a compact spec, saved to go-draw and read
/// back, auto-directed against six lines into a motion document, made into a Board project (picture rendered),
/// edited, and exported. Run with BOOTH_PROJECTS_DIR pointing at a scratch folder: it creates a project.
@MainActor
enum BoardTests {
    static let spec = """
    {"title": "booth-test: agent request path",
     "nodes": [
       {"id": "user", "label": "User", "kind": "user", "at": [0, 1]},
       {"id": "web", "label": "Web app", "kind": "client", "at": [1, 1]},
       {"id": "api", "label": "API gateway", "kind": "gateway", "at": [2, 1]},
       {"id": "auth", "label": "Auth service", "kind": "service", "at": [3, 0]},
       {"id": "agent", "label": "Agent service", "kind": "agent", "at": [3, 2]},
       {"id": "shield", "label": "Shield checkpoint", "kind": "check", "at": [4, 2]},
       {"id": "tools", "label": "Tools", "kind": "tool", "at": [5, 1.5]},
       {"id": "db", "label": "Database", "kind": "db", "at": [5, 2.5]},
       {"id": "audit", "label": "Audit log", "kind": "log", "at": [4, 3.4]}
     ],
     "links": [
       {"from": "user", "to": "web"}, {"from": "web", "to": "api", "label": "HTTPS"},
       {"from": "api", "to": "auth"}, {"from": "api", "to": "agent"},
       {"from": "agent", "to": "shield"}, {"from": "shield", "to": "tools"}, {"from": "shield", "to": "db"},
       {"from": "shield", "to": "audit", "dashed": true}
     ],
     "groups": [{"id": "cloud", "label": "Your cloud", "nodes": ["api", "auth", "agent", "shield", "tools", "db", "audit"]}],
     "frames": [{"name": "Front door", "nodes": ["user", "web", "api"]}]}
    """

    static let lines = [
        "A user opens the web app, and every request goes through the API gateway.",
        "The gateway checks who they are with the auth service first.",
        "Then the agent service picks up the task and decides what to do.",
        "Every action the agent wants to take goes through the Shield checkpoint.",
        "Allowed calls reach the tools and the database, and the risky ones are blocked.",
        "And each decision lands in the audit log, so you can prove what happened.",
    ]

    static func run(_ a: [String]) async throws {
        guard let outPath = a.first else { print("usage: Booth board-test <out-dir>"); exit(2) }
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        if ProcessInfo.processInfo.environment["BOOTH_PROJECTS_DIR"] == nil {
            print("note: BOOTH_PROJECTS_DIR isn't set; the test project goes into \(ProjectStore.root.path)")
        }
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }

        // 1. The diagram from the compact spec.
        let s = try DiagramSpec.decode(Data(spec.utf8))
        let local = try s.diagram()
        let order = local.flowOrder()
        check(order.first == "user" && (order.firstIndex(of: "shield") ?? 0) > (order.firstIndex(of: "agent") ?? 99) && !order.contains("cloud"),
              "flow order follows the arrows: \(order.joined(separator: " → "))")
        let links = local.links()
        let bad = links.filter { $0.from == nil || $0.to == nil || $0.from == "cloud" || $0.to == "cloud" }
        check(bad.isEmpty, "every arrow joins the two nodes it connects (not the group box)\(bad.isEmpty ? "" : ": \(bad.map { "\($0.id) \($0.from ?? "-")→\($0.to ?? "-")" })")")

        // 2. The same diagram on go-draw.
        let client = GoDrawClient.shared
        var remoteID: String?
        do {
            let id = try await client.create(title: "booth-test \(Int(Date().timeIntervalSince1970))")
            remoteID = id
            try await client.save(id, title: "booth-test: agent request path", elements: s.elements())
            let (remote, rev, _) = try await client.fetch(id)
            check(remote.elements.count == local.elements.count && remote.flowOrder() == order,
                  "go-draw round trip: \(remote.elements.count) elements, same flow order (revision \(rev ?? "?"))")
        } catch {
            check(false, "go-draw round trip: \(error.localizedDescription)")
        }

        // 3. Auto-direction: one shot per line, every target framed.
        let timed = BoardProject.timedLines(lines)
        var settings = BoardDocument(bundle: "")
        settings.tail = 1.5
        let (scene, shots, duration) = BoardProject.scene(diagram: local, lines: timed, document: settings)
        print(shots.enumerated().map { i, s in String(format: "  %d  %.1f–%.1f  %@  → %@", i + 1, s.start, s.end, s.move.rawValue,
                                                       s.target.all == true ? "all" : (s.target.ids ?? []).joined(separator: ",")) }.joined(separator: "\n"))
        check(shots.count == 6 && zip(shots, shots.dropFirst()).allSatisfy { abs($0.end - $1.start) < 1e-6 }, "one shot per line, back to back")
        let framing = CameraFraming(diagram: local, size: settings.outputSize, padding: settings.padding)
        check(shots.allSatisfy { framing.contains($0, at: framing.state(for: $0)) }, "every shot's target fits in frame")
        check(Set(shots.map(\.move)).count >= 3, "varied camera moves: \(shots.map(\.move.rawValue).joined(separator: ", "))")
        let named = Set(shots.flatMap { $0.actions.filter { $0.kind == .highlight }.flatMap(\.ids) })
        check(named.isSuperset(of: ["shield", "audit", "agent"]), "named elements are highlighted: \(named.sorted())")
        let anims = scene["animations"] as? [[String: Any]] ?? []
        let revealed = Set(anims.filter { ["pop-in", "draw-on"].contains($0["preset"] as? String ?? "") }.compactMap { $0["target"] as? String })
        let drawable = Set(local.drawable.map(\.id))
        check(drawable.subtracting(revealed).isEmpty, "every element is revealed during the video (\(revealed.count)/\(drawable.count))")
        let camShots = ((scene["camera"] as? [String: Any])?["shots"] as? [[String: Any]]) ?? []
        check(camShots.count >= shots.count, "camera: \(camShots.count) shots (moves plus creeps)")
        let fixture = out.appendingPathComponent("fixture.boothmotion")
        try? FileManager.default.removeItem(at: fixture)
        _ = try MotionDocument.create(at: fixture, scene: scene)

        // 4. A Board project: the bundle in the project, the picture rendered.
        let t0 = Date()
        let p = try await BoardProject.create(diagram: local, ref: remoteID.map { DiagramRef(kind: "godraw", id: $0, base: client.base.absoluteString) },
                                              lines: timed, title: "board-test", settings: settings)
        let tRender = Date().timeIntervalSince(t0)
        let picture = AVURLAsset(url: BoardProject.renderURL(p))
        let pd = try await picture.load(.duration).seconds
        let fps = Double(try await picture.loadTracks(withMediaType: .video).first?.load(.nominalFrameRate) ?? 0)
        check(abs(pd - duration) < 1.0 / 60 + 0.001 && abs(fps - 60) < 0.5 && !BoardProject.isStale(p),
              String(format: "project picture rendered: %.3f s at %.0f fps (scene %.3f s) in %.1f s (%.1f frames/s)", pd, fps, duration, tRender, pd * 60 / tRender))
        check(p.lines.count == 6 && abs(p.videoDuration - duration) < 0.01, "project has the six lines and the scene's length")

        // 5. The bundle passes the generic motion checks (determinism, live + saved edits, exact-length render).
        guard let bundle = BoardProject.bundleURL(p) else { throw VideoError.readFailed("no bundle") }
        let mt = try await MotionTests.check(bundle: try MotionDocument.copy(bundle, into: out.appendingPathComponent("work")), out: out, compare: nil, name: "board-test")
        check(mt, "motion document checks")

        // 6. Key frames, one per shot once it has settled.
        let (player, size) = try await MotionRender.player(bundle, size: CGSize(width: 1280, height: 720))
        for (i, sh) in shots.enumerated() {
            let tt = min(sh.end - 0.1, sh.start + max(1.8, (sh.end - sh.start) * 0.65))
            try MotionRender.writePNG(try await player.frame(at: tt, size: size), to: out.appendingPathComponent(String(format: "shot-%d.png", i + 1)))
        }
        if let i = shots.firstIndex(where: { $0.move == .whip || $0.move == .pull || $0.move == .orbit }) {
            try MotionRender.writePNG(try await player.frame(at: shots[i].start + 0.4, size: size), to: out.appendingPathComponent("moving-\(shots[i].move.rawValue).png"))
        }
        player.close()

        // 7. An edit through the document → stale → re-render → export at 1080p60 with exact length.
        var doc = try MotionDocument.load(bundle)
        _ = try doc.apply([["op": "set", "id": "shield-label", "props": ["text": "Shield"]]])
        try doc.save()
        var q = p
        check(BoardProject.isStale(q), "editing the scene marks the picture stale")
        try await BoardProject.renderIfNeeded(&q)
        try ProjectStore.save(q)
        check(!BoardProject.isStale(q), "re-rendered after the edit")
        let t1 = Date()
        let master = out.appendingPathComponent("board-1080p60.mp4")
        try await BoardCLI.export(q, to: master, height: 1080, fps: 60)
        let m = AVURLAsset(url: master)
        let md = try await m.load(.duration).seconds
        let v = try await m.loadTracks(withMediaType: .video).first
        let mf = Double(try await v?.load(.nominalFrameRate) ?? 0), ms = try await v?.load(.naturalSize) ?? .zero
        check(abs(md - duration) < 1.0 / 60 + 0.01 && abs(mf - 60) < 0.5 && ms == CGSize(width: 1920, height: 1080),
              String(format: "1080p60 export: %.3f s, %.0f fps, %.0f×%.0f in %.1f s", md, mf, ms.width, ms.height, Date().timeIntervalSince(t1)))

        // 8. Booth voices it: the project's picture is the rendered movie.
        let vo = try VoiceOverCompositor.forProject(q)
        check(vo.passthroughVideo && q.videoPath == BoardProject.renderURL(q).path, "Booth plays the rendered picture under the teleprompter")

        if let id = remoteID { try? await client.delete(id); print("deleted go-draw drawing \(id)") }
        print(failed ? "SOME FAILED" : "ALL PASS")
        print("out: \(out.path)  project: \(q.id)")
        if failed { exit(1) }
    }
}
