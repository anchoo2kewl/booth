import Foundation

/// `Booth save-merge-test`: two writers on one project.json (the app and `Booth mcp`) must not lose each other's
/// edits. Run with BOOTH_PROJECTS_DIR pointing at a scratch folder.
enum SaveMergeTests {
    static func run() {
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
        let id = "save-merge-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(at: ProjectStore.root.appendingPathComponent(id)) }

        /// Another process writing the file: it doesn't share this process's baseline.
        func external(_ change: (inout Project) -> Void) throws {
            var q = ProjectStore.peek(id)!
            change(&q)
            try ProjectStore.encoder.encode(q).write(to: ProjectStore.fileURL(id), options: .atomic)
        }
        func line(_ p: Project, _ n: Int) -> String? { p.lines.first { $0.n == n }?.text }

        do {
            let lines = (1...3).map { ScriptLine(n: $0, start: Double($0 - 1) * 3, finish: Double($0 - 1) * 3 + 2.5,
                                                onScreen: "", text: "line \($0)", original: "line \($0)") }
            try ProjectStore.save(Project(id: id, title: "t", scriptPath: nil, videoPath: "/dev/null", referencePath: nil,
                                          videoDuration: 10, lines: lines))

            // 1. The app holds a copy and records a take while the MCP edits a line.
            var app = ProjectStore.load(id)!
            try external { $0.lines[1].text = "edited over MCP" }
            app.passes = app.passes + [Pass(id: "p1", kind: .full, file: "take.wav", start: 0, from: 0, to: 9,
                                            label: "Full pass", created: Date(), enabled: true)]
            app = try ProjectStore.save(app)
            var disk = ProjectStore.peek(id)!
            check(line(disk, 2) == "edited over MCP" && disk.passes.map(\.id) == ["p1"],
                  "the app's new take and the MCP's line edit both survive (line 2: \(line(disk, 2) ?? "-"), takes: \(disk.passes.count))")
            check(line(app, 2) == "edited over MCP", "the save hands the app the merged project")

            // 2. Both change the same line: the saving side wins.
            try external { $0.lines[0].text = "theirs" }
            app.lines[0].text = "mine"
            app = try ProjectStore.save(app)
            check(line(ProjectStore.peek(id)!, 1) == "mine", "same value changed on both sides: the saver's edit wins")

            // 3. The app deletes line 3 while the MCP edits line 1.
            try external { $0.lines[0].text = "theirs again" }
            app.lines.removeAll { $0.n == 3 }
            app = try ProjectStore.save(app)
            disk = ProjectStore.peek(id)!
            check(line(disk, 3) == nil && line(disk, 1) == "theirs again",
                  "a deletion on one side and an edit of another line on the other both apply")

            // 4. The app deletes a line the MCP just edited: the edit keeps it.
            try external { $0.lines[1].text = "keep me" }
            app.lines.removeAll { $0.n == 2 }
            app = try ProjectStore.save(app)
            let d4 = ProjectStore.peek(id)!
            check(line(d4, 2) == "keep me", "a line deleted on one side but edited on the other is kept (\(d4.lines.map { "\($0.n):\($0.text)" }))")

            // 5. Nobody else wrote: a plain save, byte for byte what the app had.
            app.title = "plain"
            app = try ProjectStore.save(app)
            check(ProjectStore.peek(id)!.title == "plain" && ProjectStore.peek(id)!.lines.count == app.lines.count,
                  "no outside change: a plain save")

            // 6. Reading a list must not move the baseline (a stale window would then overwrite).
            try external { $0.lines[0].text = "listed" }
            _ = ProjectStore.list()
            app.title = "after list"
            app = try ProjectStore.save(app)
            check(line(ProjectStore.peek(id)!, 1) == "listed", "listing projects doesn't hide an outside edit from the next save")
        } catch {
            check(false, "error: \(error)")
        }
        print(failed ? "FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }
}
