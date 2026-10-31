import CoreGraphics
import Foundation

/// `Booth board-edit-test <out-dir>`: the editing ops the Board editor and the MCP `motion` tool share (move, resize,
/// auto-key, key and preset retiming, easing, z order, lock, hide, duplicate, group, shot framing, beats), each
/// applied to a small scene and checked, all-or-nothing batches, the editor's live-edit test, its player helpers
/// (hit lists, the free camera view), and the same ops through `Booth mcp` with `outline`, `detail` and `undo`/redo
/// restoring scene.json byte for byte. Works in `<out-dir>` (its own projects folder).
@MainActor
enum BoardEditTests {
    static let scene: [String: Any] = [
        "format": "boothmotion", "version": 1,
        "canvas": ["width": 1280, "height": 720, "fps": 30, "duration": 4],
        "theme": ["colors": ["ink": "#1d2a24", "accent": "#2E7D5B"], "background": ["color": "#f4f1ea"]],
        "assets": [String: Any](),
        "elements": [
            ["id": "title", "type": "text", "props": ["x": 100, "y": 80, "w": 600, "text": "Hello", "size": 60, "color": "ink", "z": 5]],
            ["id": "box", "type": "shape", "props": ["x": 200, "y": 300, "w": 200, "h": 100, "shape": "rect", "fill": "#2E7D5B", "z": 10]],
            ["id": "under", "type": "shape", "props": ["x": 220, "y": 320, "w": 80, "h": 40, "shape": "rect", "fill": "#c98a64", "z": 2]],
            ["id": "card", "type": "group", "props": ["x": 700, "y": 300, "z": 8]],
            ["id": "card-bg", "type": "shape", "parent": "card", "props": ["x": 0, "y": 0, "w": 300, "h": 160, "shape": "rect", "fill": "#ffffff", "stroke": "ink"]],
            ["id": "card-text", "type": "text", "parent": "card", "props": ["x": 20, "y": 20, "text": "Card", "size": 40, "color": "ink"]],
            ["id": "far", "type": "shape", "props": ["x": 3000, "y": 300, "w": 200, "h": 200, "shape": "ellipse", "fill": "#2E7D5B", "z": 1]],
            ["id": "badge", "type": "shape", "layer": "screen", "props": ["x": 20, "y": 20, "w": 60, "h": 60, "shape": "ellipse", "fill": "#c98a64", "z": 50]],
        ],
        "animations": [
            ["id": "a-title-in", "target": "title", "preset": "fade-in", "start": 0.2, "duration": 0.6],
            ["id": "k-box", "target": "box", "tracks": ["x": [[1, 200], [2, 400, "none"]]]],
            ["id": "a-card-pop", "target": "card", "preset": "pop-in", "start": 0.5, "duration": 0.6],
        ],
        "camera": ["initial": ["cx": 640, "cy": 360, "zoom": 1],
                   "shots": [["id": "s1", "start": 0, "duration": 1, "move": "ease", "to": ["cx": 640, "cy": 360, "zoom": 1.1]],
                             ["id": "s2", "start": 2, "duration": 1, "move": "track", "frame": ["ids": ["card"], "padding": 40], "to": ["roll": 2]]]],
        "beats": [["id": "b1", "start": 0, "finish": 2, "vo": "One"], ["id": "b2", "start": 2, "finish": 4, "vo": "Two"]],
    ]

    static func run(_ a: [String]) async throws {
        guard let outPath = a.first else { print("usage: Booth board-edit-test <out-dir>"); exit(2) }
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }

        let bundle = out.appendingPathComponent("edit-demo.boothmotion")
        let base = try MotionDocument.create(at: bundle, scene: scene)
        func doc() -> MotionDocument { MotionDocument(url: base.url, scene: base.scene) }
        func num(_ v: Any?) -> Double { MotionDocument.num(v) ?? .nan }
        func applied(_ ops: [[String: Any]]) -> MotionDocument? {
            var d = doc()
            do { _ = try d.apply(ops); return d } catch { print("  error: \(error.localizedDescription)"); return nil }
        }

        // 1. Moves and sizes.
        if let d = applied([["op": "move", "id": "title", "dx": 15, "dy": -5], ["op": "move", "ids": ["under", "far"], "x": 10]]) {
            check(num(d.props("title")["x"]) == 115 && num(d.props("title")["y"]) == 75 && num(d.props("under")["x"]) == 10 && num(d.props("far")["x"]) == 10,
                  "move: by dx/dy, and several to an x")
        }
        if let d = applied([["op": "resize", "id": "under", "w": 160, "keep_aspect": true], ["op": "resize", "id": "card-bg", "by": 0.5], ["op": "resize", "id": "card-text", "by": 1.5]]) {
            check(num(d.props("under")["h"]) == 80 && num(d.props("card-bg")["w"]) == 150 && num(d.props("card-bg")["h"]) == 80 && num(d.props("card-text")["size"]) == 60,
                  "resize: keep aspect, by a factor (a text without a width scales its size)")
        }

        // 2. Auto-key.
        let k0 = doc().keys("box", prop: "x").count
        if let d = applied([["op": "set", "id": "box", "props": ["x": 500, "fill": "#000000"], "at": 3]]) {
            let ks = d.keys("box", prop: "x")
            check(ks.count == k0 + 1 && ks.last?.t == 3 && ks.last?.value == 500 && num(d.props("box")["x"]) == 200 && d.props("box")["fill"] as? String == "#000000",
                  "auto-key: a keyed prop gets a key at the playhead, the base value stays; unkeyable props change the base")
        }
        if let d = applied([["op": "set", "id": "box", "props": ["opacity": 0.5], "at": 1.5]]) {
            let ks = d.keys("box", prop: "opacity")
            check(ks.count == 2 && ks[0].t == 1 && ks[0].value == 1 && ks[1].t == 1.5 && ks[1].value == 0.5,
                  "auto-key: a prop keyed for the first time holds its old value from the element's first key")
        }
        if let d = applied([["op": "set", "id": "title", "props": ["x": 300], "at": 2]]) {
            check(num(d.props("title")["x"]) == 300 && d.keys("title").isEmpty, "auto-key: an element without keys changes its base value")
        }
        check(abs(doc().valueAt("box", "x", 1.5) - 300) < 1e-9 && doc().valueAt("box", "x", 0) == 200 && doc().valueAt("box", "x", 9) == 400,
              "valueAt samples keys like the player (linear midpoint, held before and after)")
        check(abs(MotionDocument.ease("power2.inOut")(0.5) - 0.5) < 1e-9 && abs(MotionDocument.ease("power2.out")(0.5) - 0.875) < 1e-9
              && abs(MotionDocument.ease("sine.in")(1) - 1) < 1e-9 && abs(MotionDocument.ease("expo.out")(0) - 0) < 1e-3,
              "eases read back like GSAP's")
        if let d = applied([["op": "move", "id": "box", "dx": 50, "at": 1.5]]) {
            check(d.keys("box", prop: "x").contains { $0.t == 1.5 && $0.value == 350 }, "move at a time keys the value there plus the distance")
        }
        if let d = applied([["op": "resize", "id": "box", "by": 2, "at": 1.5]]) {
            check(d.keys("box", prop: "scale").contains { $0.t == 1.5 && $0.value == 2 } && num(d.props("box")["w"]) == 200,
                  "resize at a time on a keyed element keys its scale")
        }

        // 3. Keys and presets.
        if let d = applied([["op": "edit_key", "id": "box", "prop": "x", "t": 2, "to": 2.5, "ease": "sine.out", "value": 450]]) {
            let k = d.keys("box", prop: "x").last
            check(k?.t == 2.5 && k?.value == 450 && k?.ease == "sine.out" && d.keys("box", prop: "x").count == 2, "edit_key: retime, value and easing")
        }
        if let d = applied([["op": "key", "id": "box", "prop": "x", "t": 2, "value": 410]]) {
            check(d.keys("box", prop: "x").last?.ease == "none" && d.keys("box", prop: "x").last?.value == 410, "key: a new value keeps the key's easing")
        }
        if let d = applied([["op": "unkey", "id": "box", "prop": "x", "t": 1]]), let d2 = applied([["op": "unkey", "id": "box", "t": 1], ["op": "unkey", "id": "box", "t": 2]]) {
            check(d.keys("box", prop: "x").count == 1 && !d2.animations.contains { $0["id"] as? String == "k-box" }, "unkey: removes a key; the last one removes the track")
        }
        if let d = applied([["op": "edit_anim", "id": "a-title-in", "start": 1, "duration": 0.4, "ease": "expo.out"]]) {
            let a = d.animations.first { $0["id"] as? String == "a-title-in" } ?? [:]
            check(num(a["start"]) == 1 && num(a["duration"]) == 0.4 && a["ease"] as? String == "expo.out" && a["preset"] as? String == "fade-in", "edit_anim: retime and stretch a preset")
        }
        if let d = applied([["op": "ease", "ease": "back.out(1.7)", "anim": "a-card-pop"], ["op": "ease", "ease": "sine.inOut", "shot": "s1"],
                            ["op": "ease", "ease": "power3.out", "id": "box", "t": 1, "prop": "x"]]) {
            check((d.animations.first { $0["id"] as? String == "a-card-pop" }?["ease"] as? String) == "back.out(1.7)"
                  && d.shots.first?["ease"] as? String == "sine.inOut" && d.keys("box", prop: "x").first?.ease == "power3.out", "ease: on a preset, a shot and a key")
        }

        // 4. Stacking, lock, hide.
        if let d = applied([["op": "z", "id": "under", "to": "front"]]) {
            check(num(d.props("under")["z"]) == 10 && (d.index("under") ?? 0) > (d.index("box") ?? 0), "z front: above the frontmost sibling")
        }
        if let d = applied([["op": "z", "id": "box", "to": "backward"]]), let d2 = applied([["op": "z", "id": "box", "to": "back"]]) {
            check(num(d.props("box")["z"]) == 8 && num(d2.props("box")["z"]) == 1, "z backward and back")
        }
        if let d = applied([["op": "z", "id": "title", "to": "forward"]]), let d2 = applied([["op": "z", "id": "card-bg", "above": "card-text"]]) {
            check(num(d.props("title")["z"]) == 8 && (d2.index("card-bg") ?? 0) > (d2.index("card-text") ?? 0), "z forward, and above a sibling")
        }
        if let d = applied([["op": "lock", "ids": ["box", "card"]], ["op": "hide", "id": "title"]]) {
            let o = d.outline()["elements"] as? [[String: Any]] ?? []
            check(d.isLocked("box") && d.isLocked("card") && d.isHidden("title") && o.contains { $0["id"] as? String == "title" && $0["hidden"] as? Bool == true },
                  "lock and hide (and the outline shows them)")
            var d2 = d
            _ = try? d2.apply([["op": "lock", "id": "box", "on": false], ["op": "hide", "id": "title", "on": false]])
            check(!d2.isLocked("box") && !d2.isHidden("title") && d2.props("title")["visible"] == nil, "unlock and show")
        }

        // 5. Duplicate, group, ungroup.
        if let d = applied([["op": "duplicate", "id": "card", "new_id": "card2", "dx": 0, "dy": 200]]) {
            let kids = d.elements.filter { $0["parent"] as? String == "card2" }.count
            check(d.element("card2") != nil && kids == 2 && num(d.props("card2")["y"]) == 500 && d.animations.contains { $0["target"] as? String == "card2" }
                  && d.element("card")?["parent"] == nil, "duplicate: a group with its children and animations, offset")
        }
        if let d = applied([["op": "group", "ids": ["box", "under"], "id": "pair", "name": "Pair"]]) {
            let bx = num(d.props("pair")["x"]) + num(d.props("box")["x"])
            check(d.element("box")?["parent"] as? String == "pair" && bx == 200 && d.keys("box", prop: "x").first?.value == 0,
                  "group: children keep their place (keys shift with them)")
            var d2 = d
            _ = try? d2.apply([["op": "ungroup", "id": "pair"]])
            check(d2.element("pair") == nil && num(d2.props("box")["x"]) == 200 && d2.element("box")?["parent"] == nil && d2.keys("box", prop: "x").first?.value == 200,
                  "ungroup: back where they were")
        }

        // 6. Camera and beats.
        if let d = applied([["op": "shot", "shot": ["id": "s2", "to": ["cx": 900, "cy": 400, "zoom": 1.4]]]]) {
            let s = d.shots.first { $0["id"] as? String == "s2" } ?? [:]
            check(s["frame"] == nil && num((s["to"] as? [String: Any])?["zoom"]) == 1.4 && num((s["to"] as? [String: Any])?["roll"]) == 2,
                  "shot: a target replaces framing by elements (roll kept)")
        }
        if let d = applied([["op": "shot", "shot": ["id": "s1", "frame": ["ids": ["box"], "padding": 20]]]]) {
            let to = d.shots.first?["to"] as? [String: Any] ?? [:]
            check(d.shots.first?["frame"] != nil && to["cx"] == nil && to["zoom"] == nil, "shot: framing elements replaces a target's place")
        }
        if let d = applied([["op": "shot", "shot": ["id": "s1", "start": 0.5, "duration": 2]], ["op": "unbeat", "id": "b1"], ["op": "camera", "props": ["initial": ["zoom": 0.9]]]]) {
            check(num(d.shots.first?["start"]) == 0.5 && d.beats.count == 1 && num((d.camera["initial"] as? [String: Any])?["zoom"]) == 0.9, "shot timing, unbeat, camera start")
        }
        if let d = applied([["op": "add", "element": ["id": "new", "type": "shape", "props": ["x": 1, "y": 1, "w": 10, "h": 10]], "enter": "FadeIn", "at": 1.25]]) {
            check(d.animations.contains { $0["target"] as? String == "new" && $0["preset"] as? String == "FadeIn" && num($0["start"]) == 1.25 }, "add with an entrance at a time")
        }

        // 7. All or nothing.
        var d0 = doc()
        let before = d0.data
        let threw = (try? d0.apply([["op": "move", "id": "box", "dx": 10], ["op": "edit_key", "id": "box", "prop": "x", "t": 7, "to": 1]])) == nil
        check(threw && d0.data == before, "a batch with a failing op changes nothing")

        // 8. Live edits in the editor: prop changes are pushed with setProps, anything else reloads.
        let moved = applied([["op": "move", "id": "box", "dx": 5]])!, keyed = applied([["op": "key", "id": "title", "prop": "x", "t": 1, "value": 5]])!
        let shown = applied([["op": "hide", "id": "title"]])!
        var unhidden = shown
        _ = try? unhidden.apply([["op": "hide", "id": "title", "on": false]])
        check(BoardEditorModel.liveChanges(doc(), moved) == ["box"] && BoardEditorModel.liveChanges(doc(), keyed) == nil && BoardEditorModel.liveChanges(shown, unhidden) == nil,
              "live edits: props only go through setProps; key and removed-prop edits reload")

        // 9. The editor's player helpers.
        let (p, size) = try await MotionRender.player(bundle, size: CGSize(width: 1280, height: 720), editor: true)
        defer { p.close() }
        try await p.seek(0)
        let hits = await p.ids(at: CGPoint(x: 240, y: 330))
        check(hits.first == "box" && hits.contains("under"), "hit list at a point: topmost first, the one beneath too (\(hits.joined(separator: ",")))")
        let camFrame = try await p.frame(at: 0, size: size)
        let farCam = await p.rect("far")
        let fit = await p.fitView()
        await p.setView(fit)
        let st = await p.editorState()
        let farFree = await p.rect("far")
        let freeFrame = try await p.frame(at: 0, size: size)
        try MotionRender.writePNG(freeFrame, to: out.appendingPathComponent("free-view.png"))
        let screen = CGRect(origin: .zero, size: CGSize(width: 1280, height: 720))
        check(fit != nil && st.view != nil && st.real?["zoom"] != nil && !(farCam.map(screen.intersects) ?? false) && (farFree.map(screen.contains) ?? false),
              "free view frames the whole world (an element off camera comes into view); the scene's camera is still reported")
        let rw = await p.rect("far", world: true)
        check(rw.map { abs($0.minX - 3000) < 2 && abs($0.width - 200) < 2 } ?? false, "world rects stay right in the free view")
        await p.setView(nil)
        let back = try await p.frame(at: 0, size: size)
        check(MotionTests.meanDiff(back, camFrame) < 0.05 && MotionTests.meanDiff(freeFrame, camFrame) > 1, "back to the camera view renders as before")
        try await p.seek(1)
        let shownHits = await p.ids(at: CGPoint(x: 150, y: 110))
        try await p.setProps("title", ["visible": false])
        let hidden = await p.ids(at: CGPoint(x: 150, y: 110))
        check(shownHits.contains("title") && !hidden.contains("title"), "a hidden element isn't drawn or hit")

        // 10. Through `Booth mcp`: ops, outline, detail, undo and redo.
        let projects = out.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        setenv("BOOTH_PROJECTS_DIR", projects.path, 1)
        let proj = try await BoardProject.create(bundle: bundle, title: "board-edit-test")
        guard let b = BoardProject.bundleURL(proj) else { check(false, "project has a bundle"); exit(1) }
        let sceneURL = b.appendingPathComponent("scene.json")
        let original = try Data(contentsOf: sceneURL)
        let mcp = try MCPProcess(projects: projects)
        defer { mcp.stop() }
        let ops: [[String: Any]] = [["op": "move", "id": "box", "dx": 20, "at": 1.5], ["op": "resize", "id": "under", "by": 2], ["op": "z", "id": "under", "to": "front"],
                                    ["op": "lock", "id": "badge"], ["op": "hide", "id": "far"], ["op": "duplicate", "id": "card", "new_id": "card-b"],
                                    ["op": "group", "ids": ["box", "under"], "id": "pair"], ["op": "edit_anim", "id": "a-title-in", "start": 0.4, "ease": "expo.out"],
                                    ["op": "edit_key", "id": "box", "prop": "x", "t": 2, "to": 2.2], ["op": "ease", "shot": "s2", "ease": "sine.inOut"],
                                    ["op": "shot", "shot": ["id": "s2", "to": ["cx": 800, "cy": 380, "zoom": 1.3]]]]
        let r1 = try mcp.call("motion", ["action": "ops", "project": proj.id, "ops": ops])
        let edited = try Data(contentsOf: sceneURL)
        check(r1.contains("grouped 2 as pair") && r1.contains("duplicated card → card-b") && edited != original, "mcp ops: \(r1.prefix(160))…")
        let outline = try mcp.call("motion", ["action": "outline", "project": proj.id])
        check(outline.contains("badge shape") && outline.contains("locked") && outline.contains("hidden") && outline.contains("pair group") && outline.contains("card-b group"),
              "mcp outline shows the edits (\(outline.count) chars)")
        let detail = try mcp.call("motion", ["action": "detail", "project": proj.id, "id": "box"])
        check(detail.contains("k-box keys x:") && detail.contains("2.20="), "mcp detail shows keys: \(detail.split(separator: "\n").last ?? "")")
        let shotDetail = try mcp.call("motion", ["action": "detail", "project": proj.id, "id": "s2"])
        check(shotDetail.contains("\"zoom\":1.3") && !shotDetail.contains("frame"), "mcp detail on a shot: \(shotDetail)")
        let u = try mcp.call("undo", ["project": proj.id])
        check(try Data(contentsOf: sceneURL) == original, "mcp undo restores scene.json byte for byte (\(u))")
        _ = try mcp.call("undo", ["project": proj.id, "redo": true])
        check(try Data(contentsOf: sceneURL) == edited, "mcp redo brings the edit back")
        let bad = (try? mcp.call("motion", ["action": "ops", "project": proj.id, "ops": [["op": "unkey", "id": "box", "t": 9]]])) ?? "error"
        check(try Data(contentsOf: sceneURL) == edited && bad.lowercased().contains("no element or animation"), "mcp: a failing op is reported and changes nothing")

        print(failed ? "SOME FAILED" : "ALL PASS")
        if failed { exit(1) }
    }
}

/// `Booth mcp` as a child process, one JSON-RPC call at a time.
final class MCPProcess {
    private let p = Process()
    private let input = Pipe(), output = Pipe()
    private var buffer = Data()
    private var next = 1

    init(projects: URL) throws {
        p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        p.arguments = ["mcp"]
        var env = ProcessInfo.processInfo.environment
        env["BOOTH_PROJECTS_DIR"] = projects.path
        p.environment = env
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        try p.run()
        _ = try request("initialize", ["protocolVersion": "2024-11-05", "capabilities": [String: Any](), "clientInfo": ["name": "board-edit-test", "version": "1"]])
    }

    func stop() { if p.isRunning { p.terminate() } }

    private func request(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let id = next
        next += 1
        var d = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        d.append(10)
        input.fileHandleForWriting.write(d)
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            while let nl = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<nl]
                buffer = Data(buffer[(nl + 1)...])
                if let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any], (o["id"] as? Int) == id { return o }
            }
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
        }
        throw VideoError.readFailed("no reply from booth mcp to \(method)")
    }

    /// A tool's text reply (errors come back as their message).
    func call(_ tool: String, _ args: [String: Any]) throws -> String {
        let r = try request("tools/call", ["name": tool, "arguments": args])
        if let e = r["error"] as? [String: Any] { return "error: \(e["message"] ?? "")" }
        let content = ((r["result"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}
