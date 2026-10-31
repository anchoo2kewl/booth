import AppKit
import AVFoundation
import SwiftUI
import WebKit

// Board's editor: the motion document live in its player (scrub, play, click to select), with handles to move the
// selection, an inspector for its props, animations at the playhead, the camera's shots, beats from the lines,
// sprites from go-draw, and undo. Edits are written to scene.json (debounced) and pushed live with setProps where
// the player can apply them; structural edits reload the scene in place.

@MainActor
final class BoardEditorModel: ObservableObject {
    let state: AppState
    let projectID: String
    @Published var player: MotionPlayer?
    @Published var doc: MotionDocument?
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var playing = false
    @Published var selection: String?
    /// The selection's bounds in canvas pixels (for the handles).
    @Published var selectionRect: CGRect?
    @Published var rendering: Double?
    @Published var error: String?
    @Published var drawings: [GoDrawClient.Summary] = []
    private let undoStack = UndoStack<Data>()
    /// The editor on screen (for the app's control socket: seek, play, and a look at the player's state).
    static weak var current: BoardEditorModel?
    private var playhead: BoardPlayhead?
    private var saveTask: Task<Void, Never>?
    private var clock: Timer?
    private var watch: Timer?
    /// scene.json as last read or written here; a different file means someone else (MCP, the CLI) changed it.
    private var onDisk: Data?

    static let presets = ["Write", "Create", "FadeIn", "Indicate", "Circumscribe", "fade-in", "fade-out", "pop-in", "slide-in", "slide-out", "move-to",
                          "draw-on", "draw-off", "type-on", "words-in", "words-out", "swing", "stamp", "pulse", "bump", "shatter", "flow", "drift",
                          "spin", "wobble", "shake", "trace"]
    /// Types whose content can morph (Transform) into a next state.
    static let morphable: [String: String] = ["code": "code", "math": "tex", "graph": "fn", "path": "d"]
    static let moves = ["push-in", "pull-back", "track", "whip", "crash-zoom", "drift", "orbit", "tilt", "ease", "cut"]

    init(state: AppState, projectID: String) {
        self.state = state
        self.projectID = projectID
        Task { await open() }
    }

    var project: Project? { state.project?.id == projectID ? state.project : nil }
    var bundle: URL? { project.flatMap(BoardProject.bundleURL) }
    var canvas: CGSize { player?.canvas ?? CGSize(width: 1920, height: 1080) }
    var stale: Bool { project.map(BoardProject.isStale) ?? false }

    func open() async {
        guard let bundle else { return }
        do {
            let d = try MotionDocument.load(bundle)
            doc = d
            let p = MotionPlayer(bundle: bundle, offscreen: false)
            player = p
            try await p.load()
            duration = p.duration
            await seek(0)
            state.modeUndo = { [weak self] undo in self?.step(undo: undo) ?? false }
            Self.current = self
            let ph = BoardPlayhead(self)
            playhead = ph
            Playheads.register(ph, mode: "board")
            onDisk = try? Data(contentsOf: d.sceneURL)
            watch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadIfChangedOnDisk() }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Pick up edits made outside the editor (the MCP `motion` tool, `undo`), as one undoable step here.
    private func reloadIfChangedOnDisk() {
        guard saveTask == nil, let d = doc, let data = try? Data(contentsOf: d.sceneURL), data != onDisk,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        onDisk = data
        undoStack.push(d.data, "Outside Edit")
        var nd = d
        nd.scene = o
        doc = nd
        Task {
            try? await player?.reload(scene: o)
            duration = player?.duration ?? duration
            try? await player?.seek(time)
            await refreshSelection()
        }
    }

    func close() {
        watch?.invalidate()
        clock?.invalidate()
        state.modeUndo = nil
        flushSave()
    }

    // MARK: Transport

    func seek(_ t: Double) async {
        time = min(max(t, 0), duration)
        try? await player?.seek(time)
        await refreshSelection()
    }

    func togglePlay() {
        guard let p = player else { return }
        playing.toggle()
        Task {
            if playing {
                if time >= duration - 0.05 { await seek(0) }
                await p.play()
                clock = Timer.scheduledTimer(withTimeInterval: 1 / 15, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        Task {
                            self.time = await p.currentTime
                            if self.time >= self.duration - 0.01 { self.togglePlay() }
                        }
                    }
                }
            } else {
                clock?.invalidate()
                await p.pause()
                time = await p.currentTime
                await refreshSelection()
            }
        }
    }

    // MARK: Selection

    /// A click in the preview, in canvas pixels.
    func click(canvasPoint p: CGPoint) async {
        selection = await player?.element(at: p)
        await refreshSelection()
    }

    func select(_ id: String?) async {
        selection = id
        await refreshSelection()
    }

    func refreshSelection() async {
        guard let id = selection else { selectionRect = nil; return }
        selectionRect = await player?.rect(id)
    }

    var selectedElement: [String: Any]? { selection.flatMap { doc?.element($0) } }
    var selectedProps: [String: Any] { selection.flatMap { doc?.props($0) } ?? [:] }
    var selectedAnimations: [[String: Any]] { (doc?.animations ?? []).filter { $0["target"] as? String == selection } }

    // MARK: Editing

    /// Apply ops to the document; push simple prop edits live, reload the scene for structural ones.
    func edit(_ ops: [[String: Any]], name: String) {
        guard var d = doc else { return }
        let before = d.data
        do {
            _ = try d.apply(ops)
        } catch {
            state.message = error.localizedDescription
            return
        }
        undoStack.push(before, name)
        doc = d
        scheduleSave()
        // New kinds of elements and presets need a newer player than an older bundle shipped with.
        let upgraded = MotionDocument.needsV2(ops) && ((try? d.upgradePlayer()) ?? false)
        let live = !upgraded && ops.allSatisfy { ($0["op"] as? String) == "set" && $0["name"] == nil && $0["parent"] == nil && $0["layer"] == nil }
        Task {
            if upgraded, let p = player {
                // reload the page so the new player script runs
                try? await p.load(scene: try? JSONSerialization.data(withJSONObject: d.scene))
                duration = p.duration
                try? await p.seek(time)
            } else if live {
                for op in ops { if let id = op["id"] as? String, op["props"] is [String: Any] { try? await player?.setProps(id, d.props(id)) } }
                try? await player?.seek(time)
            } else {
                try? await player?.reload(scene: d.scene)
                duration = player?.duration ?? duration
                try? await player?.seek(time)
            }
            await refreshSelection()
        }
    }

    func set(_ props: [String: Any], name: String = "Edit") {
        guard let id = selection else { return }
        edit([["op": "set", "id": id, "props": props]], name: name)
    }

    /// Drag the selection by a distance in canvas pixels (converted to the element's own units through its
    /// screen-vs-world size, so it works zoomed and inside groups).
    func move(by d: CGSize) async {
        guard let id = selection, let p = player, let screen = await p.rect(id), let world = await p.rect(id, world: true), screen.width > 0 else { return }
        let k = world.width / screen.width
        let props = selectedProps
        let x = (props["x"] as? Double ?? 0) + d.width * k, y = (props["y"] as? Double ?? 0) + d.height * k
        set(["x": (x * 10).rounded() / 10, "y": (y * 10).rounded() / 10], name: "Move")
    }

    func step(undo isUndo: Bool) -> Bool {
        guard let d = doc else { return false }
        guard let data = isUndo ? undoStack.undo(current: d.data) : undoStack.redo(current: d.data),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        var nd = d
        nd.scene = o
        doc = nd
        scheduleSave()
        Task {
            try? await player?.reload(scene: o)
            try? await player?.seek(time)
            await refreshSelection()
        }
        return true
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.flushSave()
        }
    }

    func flushSave() {
        saveTask?.cancel()
        saveTask = nil
        guard let d = doc, (try? JSONSerialization.jsonObject(with: onDisk ?? Data()) as? NSDictionary) != (d.scene as NSDictionary) else { return }
        do { try d.save(); onDisk = try? Data(contentsOf: d.sceneURL) } catch { state.message = "Saving the scene: \(error.localizedDescription)" }
        objectWillChange.send()
    }

    // MARK: Adding things

    private func uniqueID(_ base: String) -> String {
        var i = 1
        while doc?.element("\(base)-\(i)") != nil { i += 1 }
        return "\(base)-\(i)"
    }

    func addText() {
        let id = uniqueID("text")
        edit([["op": "add", "element": ["id": id, "type": "text", "layer": "screen",
                                         "props": ["x": canvas.width * 0.1, "y": canvas.height * 0.1, "w": canvas.width * 0.8, "text": "New headline",
                                                   "font": "sans", "size": 64, "weight": 700, "color": "ink", "align": "center", "z": 50]]],
              ["op": "animate", "animation": ["target": id, "preset": "words-in", "start": (time * 100).rounded() / 100, "duration": 0.8]]], name: "Add Text")
        Task { await select(id) }
    }

    func addShape(_ shape: String) {
        let id = uniqueID(shape)
        edit([["op": "add", "element": ["id": id, "type": "shape", "layer": "screen",
                                         "props": ["x": canvas.width / 2 - 120, "y": canvas.height / 2 - 70, "w": 240, "h": 140, "shape": shape,
                                                   "fill": "rgba(46,125,91,0.12)", "stroke": "#2E7D5B", "strokeWidth": 3, "radius": 18, "z": 40]]]],
             name: "Add Shape")
        Task { await select(id) }
    }

    /// Code, typed on line by line (Write), highlighted by a small vendored tokenizer.
    func addCode() {
        let id = uniqueID("code")
        edit([["op": "add", "element": ["id": id, "type": "code", "layer": "screen",
                                         "props": ["x": canvas.width * 0.08, "y": canvas.height * 0.2, "lang": "python", "size": 30, "lineNumbers": true, "z": 40,
                                                   "code": "def greet(name):\n    return f\"Hello, {name}\""]]],
              ["op": "animate", "animation": ["target": id, "preset": "Write", "start": (time * 100).rounded() / 100, "duration": 1.6]]], name: "Add Code")
        Task { await select(id) }
    }

    /// TeX through KaTeX, written on.
    func addMath() {
        let id = uniqueID("math")
        edit([["op": "add", "element": ["id": id, "type": "math", "layer": "screen",
                                         "props": ["x": canvas.width * 0.55, "y": canvas.height * 0.2, "tex": "a^2 + b^2 = c^2", "size": 72, "color": "ink", "z": 40]]],
              ["op": "animate", "animation": ["target": id, "preset": "Write", "start": (time * 100).rounded() / 100, "duration": 1.4]]], name: "Add Math")
        Task { await select(id) }
    }

    /// Axes with a graph inside, both drawn on, and a dot that traces the curve.
    func addGraph() {
        let ax = uniqueID("axes"), g = uniqueID("graph"), t0 = (time * 100).rounded() / 100
        edit([["op": "add", "element": ["id": ax, "type": "axes", "layer": "screen",
                                         "props": ["x": canvas.width * 0.5, "y": canvas.height * 0.45, "w": 720, "h": 400, "xRange": [-4, 4, 1], "yRange": [-2, 2, 1], "stroke": "ink", "z": 30]]],
              ["op": "add", "element": ["id": g, "type": "graph", "parent": ax, "props": ["fn": "sin(x)", "stroke": "accent", "strokeWidth": 5, "dot": ["r": 10]]]],
              ["op": "animate", "animation": ["target": ax, "preset": "Create", "start": t0, "duration": 1.0]],
              ["op": "animate", "animation": ["target": g, "preset": "Create", "start": t0 + 1, "duration": 1.4]],
              ["op": "animate", "animation": ["target": g, "preset": "trace", "start": t0 + 2.6, "duration": 2.4]]], name: "Add Graph")
        Task { await select(g) }
    }

    /// The selection's content as it is at the end (after its last Transform).
    func lastState(_ id: String) -> String {
        guard let e = doc?.element(id), let key = Self.morphable[e["type"] as? String ?? ""] else { return "" }
        let morphs = (doc?.animations ?? []).filter { $0["target"] as? String == id && ($0["preset"] as? String)?.lowercased() == "transform" }
            .sorted { ($0["start"] as? Double ?? 0) < ($1["start"] as? Double ?? 0) }
        return (morphs.last?["params"] as? [String: Any])?["to"] as? String ?? (e["props"] as? [String: Any])?[key] as? String ?? ""
    }

    /// Morph the selection to a next state at the playhead (code: kept tokens glide; math: matching symbols move;
    /// graph: the curve bends; path: the outline reshapes).
    func morphToNext(_ next: String, duration: Double = 1.4) {
        guard let id = selection, !next.isEmpty else { return }
        edit([["op": "morph", "id": id, "to": next, "start": (time * 100).rounded() / 100, "duration": duration]], name: "Morph to Next")
    }

    /// Focus lines of the selected code (a box glides there, the rest dims); empty clears the focus.
    func focusLines(_ spec: String) {
        guard let id = selection else { return }
        let n = spec.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        var a: [String: Any] = ["target": id, "preset": n.isEmpty ? "unfocus" : "focus", "start": (time * 100).rounded() / 100, "duration": 0.6]
        if !n.isEmpty { a["params"] = ["lines": n.count == 1 ? [n[0], n[0]] : [n[0], n[n.count - 1]]] }
        edit([["op": "animate", "animation": a]], name: n.isEmpty ? "Unfocus" : "Focus Lines")
    }

    func duplicate() {
        guard let id = selection, var e = selectedElement else { return }
        let nid = uniqueID(id)
        e["id"] = nid
        var p = e["props"] as? [String: Any] ?? [:]
        p["x"] = (p["x"] as? Double ?? 0) + 30
        p["y"] = (p["y"] as? Double ?? 0) + 30
        e["props"] = p
        edit([["op": "add", "element": e, "after": id]], name: "Duplicate")
        Task { await select(nid) }
    }

    func deleteSelection() {
        guard let id = selection else { return }
        edit([["op": "remove", "id": id]], name: "Delete")
        Task { await select(nil) }
    }

    /// A go-draw drawing as an SVG sprite (kept in the bundle's assets, linked back to go-draw).
    func addSprite(from drawing: GoDrawClient.Summary) async {
        await addSprites([drawing.id])
    }

    private func addSprites(_ ids: [String]) async {
        guard var d = doc, !ids.isEmpty else { return }
        do {
            var ops: [[String: Any]] = []
            for gid in ids {
                let imp = try await MotionSprites.importDrawing(gid, into: &d)
                var e = MotionSprites.element(imp, ["id": uniqueID("sprite")], doc: d)
                if ops.contains(where: { (($0["element"] as? [String: Any])?["id"] as? String) == e["id"] as? String }) { e["id"] = "\(e["id"]!)-\(ops.count)" }
                ops.append(["op": "add", "element": e])
                ops.append(["op": "animate", "animation": ["target": e["id"]!, "preset": "pop-in", "start": (time * 100).rounded() / 100, "duration": 0.7]])
            }
            doc = d
            edit(ops, name: ids.count == 1 ? "Add Sprite" : "Add Sprites")
            if let last = ops.last(where: { $0["op"] as? String == "add" }), let id = (last["element"] as? [String: Any])?["id"] as? String { await select(id) }
        } catch {
            state.message = "go-draw: \(error.localizedDescription)"
        }
    }

    /// Drawings made with "New Sprite in go-draw…" that haven't been imported yet (kept in the scene's meta).
    var pendingSprites: [String] { (doc?.scene["meta"] as? [String: Any])?["pendingSprites"] as? [String] ?? [] }

    /// A blank go-draw drawing opened in the browser; Import/Refresh brings it in once it's drawn.
    func newSpriteInGoDraw() async {
        let c = GoDrawClient.shared
        do {
            let title = "\(projectID) · sprite \(pendingSprites.count + 1)"
            let id = try await c.create(title: title)
            NSWorkspace.shared.open(c.editURL(id))
            edit([["op": "meta", "props": ["pendingSprites": pendingSprites + [id]]]], name: "New go-draw Sprite")
            state.message = "Draw it in go-draw, then Import/Refresh from go-draw."
        } catch {
            state.message = "go-draw: \(error.localizedDescription)"
        }
    }

    /// Bring in drawn pending sprites, and re-export sprites whose drawing changed on go-draw.
    func importAndRefresh() async {
        guard var d = doc else { return }
        flushSave()
        var ready: [String] = [], waiting: [String] = []
        for id in pendingSprites {
            if let (dia, _, _) = try? await GoDrawClient.shared.fetch(id), !dia.elements.isEmpty { ready.append(id) } else { waiting.append(id) }
        }
        let before = d.data
        let r = await MotionSprites.refresh(&d)
        if !r.refreshed.isEmpty {
            undoStack.push(before, "Refresh Sprites")
            doc = d
            scheduleSave()
            try? await player?.reload(scene: d.scene)
            try? await player?.seek(time)
        }
        if !ready.isEmpty {
            await addSprites(ready)
            edit([["op": "meta", "props": ["pendingSprites": waiting.isEmpty ? NSNull() as Any : waiting as Any]]], name: "Import Sprites")
        }
        var parts: [String] = []
        if !ready.isEmpty { parts.append("imported \(ready.count)") }
        if !r.refreshed.isEmpty { parts.append("refreshed \(r.refreshed.count)") }
        if !waiting.isEmpty { parts.append("\(waiting.count) still empty on go-draw") }
        if !r.failed.isEmpty { parts.append("failed: \(r.failed.joined(separator: "; "))") }
        state.message = parts.isEmpty ? "Sprites are up to date." : "Sprites: " + parts.joined(separator: ", ") + "."
    }

    func loadDrawings() async {
        drawings = (try? await GoDrawClient.shared.list()) ?? []
    }

    // MARK: Animation and camera

    func addPreset(_ preset: String) {
        guard let id = selection else { return }
        edit([["op": "animate", "animation": ["id": "a-\(id)-\(preset)-\(Int(time * 100))", "target": id, "preset": preset,
                                              "start": (time * 100).rounded() / 100, "duration": 0.8]]], name: "Add \(preset)")
    }

    /// Key the selection's current value of `prop` at the playhead.
    func keyframe(_ prop: String) {
        guard let id = selection, let v = selectedProps[prop] else { return }
        edit([["op": "key", "id": id, "prop": prop, "t": (time * 100).rounded() / 100, "value": v, "ease": "power2.inOut"]], name: "Keyframe \(prop)")
    }

    func removeAnimation(_ aid: String) { edit([["op": "unanimate", "id": aid]], name: "Remove Animation") }

    func updateAnimation(_ aid: String, start: Double? = nil, duration: Double? = nil) {
        guard var a = doc?.animations.first(where: { $0["id"] as? String == aid }) else { return }
        if let start { a["start"] = start }
        if let duration { a["duration"] = duration }
        edit([["op": "animate", "animation": a]], name: "Animation Timing")
    }

    /// A camera shot at the playhead that frames the selection (or everything).
    func addShot(move: String) {
        let ids = selection.map { [$0] } ?? (doc?.elements.filter { $0["parent"] == nil && $0["layer"] as? String != "screen" }.compactMap { $0["id"] as? String } ?? [])
        let n = (doc?.shots.count ?? 0) + 1
        edit([["op": "shot", "shot": ["id": "shot-\(n)-\(Int(time * 10))", "start": (time * 100).rounded() / 100, "duration": 1.2, "move": move,
                                       "ease": move == "whip" ? "expo.inOut" : "power2.inOut", "frame": ["ids": ids, "padding": 80]]]], name: "Add Shot")
    }

    func updateShot(_ id: String, _ props: [String: Any]) {
        edit([["op": "shot", "shot": props.merging(["id": id]) { a, _ in a }]], name: "Shot")
    }

    func removeShot(_ id: String) { edit([["op": "unshot", "id": id]], name: "Remove Shot") }

    /// Beats from the project's lines (the voice-over windows), so the timeline and the script agree.
    func syncBeats() {
        guard let p = project else { return }
        let ops: [[String: Any]] = p.lines.map { l in
            ["op": "beat", "beat": ["id": "b\(l.n)", "start": l.start, "finish": l.finish, "line": l.n, "label": String(l.text.prefix(40)), "vo": l.text]]
        }
        edit(ops, name: "Beats from Lines")
    }

    // MARK: Picture

    /// Render the picture if the scene changed (Booth, Cutting Room and export use it).
    func renderPicture() async -> Bool {
        flushSave()
        guard var p = project, BoardProject.isStale(p) else { return true }
        rendering = 0
        defer { rendering = nil }
        do {
            try await BoardProject.renderIfNeeded(&p) { [weak self] f in self?.rendering = f }
            try ProjectStore.save(p)
            state.show(p)
            return true
        } catch {
            state.message = "Rendering: \(error.localizedDescription)"
            return false
        }
    }

    func voiceInBooth() {
        Task { if await renderPicture() { state.switchMode("booth") } }
    }

    func exportModel() -> ExportModel {
        ExportModel(state: state, formats: [.h264, .hevc, .prores422, .prores422HQ, .gif, .m4a, .wav, .mp3]) { [weak self] _ in
            guard let self, let p0 = self.project else { throw VideoError.noVideoTrack }
            let p = BoardProject.pictureProject(p0)
            let comp = try VoiceOverCompositor.forProject(p)
            let f = FinishSettings.of(p)
            return ExportJob(project: p, compositor: comp, naturalFPS: BoardProject.document(p)?.fps,
                             captions: Captions.read(p.timeline), captionStyle: f.captionStyle)
        }
    }
}

/// Board's playhead for the control socket.
@MainActor
final class BoardPlayhead: PlayheadControl {
    weak var model: BoardEditorModel?
    init(_ m: BoardEditorModel) { model = m }
    var time: Double { model?.time ?? 0 }
    var playing: Bool { model?.playing ?? false }
    func seek(_ t: Double) { Task { await model?.seek(t) } }
    func togglePlay() { model?.togglePlay() }
}

// MARK: - Views

struct BoardView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Group {
            if let p = state.project, BoardProject.isBoard(p) {
                BoardEditorHost(state: state, projectID: p.id).id(p.id)
            } else {
                BoardStartView()
            }
        }
        .navigationTitle(state.project?.id ?? "Booth")
    }
}

/// No Board project open: start one from a diagram or a motion document.
struct BoardStartView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var ref = LocalState("")
    @StateObject private var lines = LocalState("")
    @StateObject private var busy = LocalState(false)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Board").font(.largeTitle.weight(.semibold))
            Text("Make the video inside Booth: a motion document you can edit, from a go-draw diagram or an existing .boothmotion.")
                .foregroundStyle(.secondary)
            GroupBox("From a diagram") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("go-draw link or id (draw.biswas.me/draw/…), or a file path", text: $ref.value)
                    Text("Lines (one per paragraph), optional").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $lines.value).font(.body).frame(height: 120).border(Color.secondary.opacity(0.3))
                    HStack {
                        Button("Choose File…") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.json, .svg, .png, .init(filenameExtension: "excalidraw") ?? .json]
                            if panel.runModal() == .OK, let u = panel.url { ref.value = u.path }
                        }
                        Spacer()
                        Button("Make Board Project") { make() }.disabled(ref.value.isEmpty || busy.value).keyboardShortcut(.defaultAction)
                    }
                }.padding(6)
            }
            GroupBox("From a motion document") {
                HStack {
                    Text("Open a .boothmotion folder (e.g. ciso-ep1.boothmotion) as a project.")
                    Spacer()
                    Button("Open…") { openBundle() }.disabled(busy.value)
                }.padding(6)
            }
            if let p = state.project {
                GroupBox("Attach to \(p.id)") {
                    HStack {
                        Text("Add a .boothmotion to this project. It keeps its video, lines and takes; Board exports the motion under its voice.")
                        Spacer()
                        Button("Attach…") { attachBundle(to: p.id) }.disabled(busy.value)
                    }.padding(6)
                }
            }
            if busy.value { ProgressView().controlSize(.small) }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: 760)
    }

    private func make() {
        busy.value = true
        let r = ref.value, text = lines.value
        Task { @MainActor in
            defer { busy.value = false }
            do {
                let (d, src) = try await BoardProject.loadDiagram(r)
                let ls = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : BoardProject.timedLines(BoardProject.split(text: text))
                state.busy = "Rendering the first cut…"
                let p = try await BoardProject.create(diagram: d, ref: src, lines: ls)
                state.busy = nil
                state.show(p)
                state.refreshProjects()
            } catch {
                state.busy = nil
                state.message = error.localizedDescription
            }
        }
    }

    private func attachBundle(to id: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a .boothmotion folder to attach to \(id)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy.value = true
        Task { @MainActor in
            defer { busy.value = false; state.busy = nil }
            do {
                var p = try ProjectStore.find(id)
                try BoardProject.attach(url, to: &p)
                state.busy = "Rendering \(url.lastPathComponent)…"
                try await BoardProject.renderIfNeeded(&p)
                p = try ProjectStore.save(p)
                state.show(p)
            } catch {
                state.message = error.localizedDescription
            }
        }
    }

    private func openBundle() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a .boothmotion folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy.value = true
        Task { @MainActor in
            defer { busy.value = false }
            do {
                state.busy = "Rendering \(url.lastPathComponent)…"
                let p = try await BoardProject.create(bundle: url)
                state.busy = nil
                state.show(p)
                state.refreshProjects()
            } catch {
                state.busy = nil
                state.message = error.localizedDescription
            }
        }
    }
}

struct BoardEditorHost: View {
    @StateObject private var model: BoardEditorModel

    init(state: AppState, projectID: String) {
        _model = StateObject(wrappedValue: BoardEditorModel(state: state, projectID: projectID))
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                BoardToolbar(model: model)
                Divider()
                BoardCanvas(model: model).frame(minWidth: 520, minHeight: 300)
                Divider()
                BoardTransport(model: model)
                Divider()
                BoardTimelineStrip(model: model).frame(height: 150)
            }
            BoardInspector(model: model).frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
        }
        .onDisappear { model.close() }
    }
}

struct BoardToolbar: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        HStack(spacing: 10) {
            Menu("Add") {
                Button("Text") { model.addText() }
                Button("Rectangle") { model.addShape("rect") }
                Button("Ellipse") { model.addShape("ellipse") }
                Divider()
                Button("Code") { model.addCode() }
                Button("Math (TeX)") { model.addMath() }
                Button("Axes and Graph") { model.addGraph() }
                Divider()
                Menu("Sprite from go-draw") {
                    if model.drawings.isEmpty { Text("Loading…") }
                    ForEach(model.drawings) { d in
                        Button(d.title.isEmpty ? d.id : "\(d.title) (\(d.id))") { Task { await model.addSprite(from: d) } }
                    }
                }
                Divider()
                Button("New Sprite in go-draw…") { Task { await model.newSpriteInGoDraw() } }
            }
            .fixedSize()
            Button("Import/Refresh from go-draw") { Task { await model.importAndRefresh() } }
                .help(model.pendingSprites.isEmpty ? "Re-export sprites whose go-draw drawing changed" : "Bring in \(model.pendingSprites.count) new drawing(s) and re-export changed sprites")
            .onAppear { Task { await model.loadDrawings() } }
            Button { model.duplicate() } label: { Image(systemName: "plus.square.on.square") }.help("Duplicate").disabled(model.selection == nil)
            Button { model.deleteSelection() } label: { Image(systemName: "trash") }.help("Delete").disabled(model.selection == nil)
            Divider().frame(height: 18)
            if let url = model.project.flatMap(BoardProject.document)?.source?.editURL {
                Button("Open in go-draw") { NSWorkspace.shared.open(url) }
            }
            Spacer()
            if let r = model.rendering {
                ProgressView(value: r).frame(width: 120)
                Text("Rendering").font(.caption).foregroundStyle(.secondary)
            } else if model.stale {
                Button("Render Picture") { Task { _ = await model.renderPicture() } }
                    .help("Booth, Cutting Room and export use the rendered picture; it's out of date after edits")
            }
            Button("Voice it in Booth") { model.voiceInBooth() }
            ExportButton(make: { model.exportModel() })
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// The player, scaled to fit, with click-to-select and drag-to-move on top.
struct BoardCanvas: View {
    @ObservedObject var model: BoardEditorModel
    @StateObject private var drag = LocalState(CGSize.zero)

    private func layout(_ size: CGSize) -> (scale: Double, origin: CGPoint) {
        let c = model.canvas
        let s = min(size.width / c.width, size.height / c.height)
        return (s, CGPoint(x: (size.width - c.width * s) / 2, y: (size.height - c.height * s) / 2))
    }

    var body: some View {
        GeometryReader { g in
            let (s, o) = layout(g.size)
            ZStack(alignment: .topLeading) {
                Color.black
                if let p = model.player {
                    PlayerView(webView: p.webView)
                } else if let e = model.error {
                    Text(e).foregroundStyle(.red).padding()
                } else {
                    ProgressView()
                }
                if let r = model.selectionRect {
                    Rectangle()
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .background(Color.accentColor.opacity(0.06))
                        .frame(width: max(8, r.width * s), height: max(8, r.height * s))
                        .offset(x: o.x + r.minX * s + drag.value.width, y: o.y + r.minY * s + drag.value.height)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if model.selection != nil, model.selectionRect.map({ rect in
                            CGRect(x: o.x + rect.minX * s, y: o.y + rect.minY * s, width: rect.width * s, height: rect.height * s).contains(v.startLocation)
                        }) == true {
                            drag.value = v.translation
                        }
                    }
                    .onEnded { v in
                        let moved = drag.value
                        drag.value = .zero
                        if hypot(moved.width, moved.height) > 2 {
                            Task { await model.move(by: CGSize(width: moved.width / s, height: moved.height / s)) }
                        } else if hypot(v.translation.width, v.translation.height) < 3 {
                            let p = CGPoint(x: (v.location.x - o.x) / s, y: (v.location.y - o.y) / s)
                            Task { await model.click(canvasPoint: p) }
                        }
                    }
            )
        }
    }
}

struct PlayerView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ v: WKWebView, context: Context) {}
}

struct BoardTransport: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        HStack(spacing: 10) {
            Button { model.togglePlay() } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill") }
                .keyboardShortcut(.space, modifiers: [])
            Text(String(format: "%05.2f", model.time)).font(.body.monospacedDigit()).frame(width: 56, alignment: .trailing)
            Slider(value: Binding(get: { model.time }, set: { t in Task { await model.seek(t) } }), in: 0...max(model.duration, 0.1))
            Text(String(format: "%05.2f", model.duration)).font(.body.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

/// Beats (the lines) and camera shots on one strip, with the playhead.
struct BoardTimelineStrip: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        GeometryReader { g in
            let d = max(model.duration, 0.1)
            let x: (Double) -> Double = { $0 / d * g.size.width }
            ZStack(alignment: .topLeading) {
                Color(nsColor: .windowBackgroundColor)
                // Beats.
                ForEach(Array((model.doc?.beats ?? []).enumerated()), id: \.offset) { _, b in
                    let s = (b["start"] as? Double) ?? 0, f = (b["finish"] as? Double) ?? s
                    RoundedRectangle(cornerRadius: 4).fill(Color.green.opacity(0.25))
                        .overlay(Text((b["vo"] as? String) ?? (b["label"] as? String) ?? "").font(.caption2).lineLimit(2).padding(3), alignment: .topLeading)
                        .frame(width: max(4, x(f) - x(s)), height: 48).offset(x: x(s), y: 8)
                        .onTapGesture { Task { await model.seek(s) } }
                }
                // Camera shots.
                ForEach(Array((model.doc?.shots ?? []).enumerated()), id: \.offset) { _, sh in
                    let s = (sh["start"] as? Double) ?? 0, du = (sh["duration"] as? Double) ?? 0
                    RoundedRectangle(cornerRadius: 4).fill(Color.purple.opacity(0.3))
                        .overlay(Text((sh["move"] as? String) ?? "").font(.caption2).lineLimit(1).padding(2), alignment: .leading)
                        .frame(width: max(6, x(s + du) - x(s)), height: 24).offset(x: x(s), y: 64)
                        .onTapGesture { Task { await model.seek(s) } }
                }
                // The selection's animations.
                ForEach(Array(model.selectedAnimations.enumerated()), id: \.offset) { _, a in
                    let s = (a["start"] as? Double) ?? 0, du = (a["duration"] as? Double) ?? 0.5
                    RoundedRectangle(cornerRadius: 4).fill(Color.orange.opacity(0.35))
                        .overlay(Text((a["preset"] as? String) ?? "keys").font(.caption2).lineLimit(1).padding(2), alignment: .leading)
                        .frame(width: max(6, x(s + du) - x(s)), height: 22).offset(x: x(s), y: 96)
                }
                Rectangle().fill(Color.red).frame(width: 1.5).offset(x: x(model.time))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in Task { await model.seek(v.location.x / g.size.width * d) } })
        }
    }
}

struct BoardInspector: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let id = model.selection, let e = model.selectedElement {
                    ElementInspector(model: model, id: id, element: e).id(id)
                    AnimationInspector(model: model)
                } else {
                    Text("Click something in the picture to edit it.").foregroundStyle(.secondary)
                    ElementList(model: model)
                }
                Divider()
                CameraInspector(model: model)
                Divider()
                HStack {
                    Text("Beats").font(.headline)
                    Spacer()
                    Button("From Lines") { model.syncBeats() }.help("Set the beats to the project's lines")
                }
                Text("\(model.doc?.beats.count ?? 0) beats · \(model.project?.lines.count ?? 0) lines").font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
        }
    }
}

struct ElementList: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Elements").font(.headline)
            ForEach(Array((model.doc?.elements ?? []).filter { $0["parent"] == nil }.prefix(80).enumerated()), id: \.offset) { _, e in
                let id = e["id"] as? String ?? ""
                Button {
                    Task { await model.select(id) }
                } label: {
                    HStack {
                        Text(id).lineLimit(1)
                        Spacer()
                        Text(e["type"] as? String ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Position, size, rotation, opacity, z and the type's own props (text, font size, colours).
struct ElementInspector: View {
    @ObservedObject var model: BoardEditorModel
    let id: String
    let element: [String: Any]
    @StateObject private var text = LocalState("")
    @StateObject private var next = LocalState("")
    @StateObject private var focus = LocalState("")

    private var props: [String: Any] { element["props"] as? [String: Any] ?? [:] }
    private var type: String { element["type"] as? String ?? "" }

    private func number(_ key: String, _ label: String, step: Double = 1) -> some View {
        HStack {
            Text(label).frame(width: 64, alignment: .leading)
            TextField(label, value: Binding(get: { props[key] as? Double ?? 0 }, set: { model.set([key: $0], name: label) }),
                      format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.roundedBorder)
            Stepper("", value: Binding(get: { props[key] as? Double ?? 0 }, set: { model.set([key: $0], name: label) }), step: step).labelsHidden()
            Button { model.keyframe(key) } label: { Image(systemName: "diamond") }.buttonStyle(.plain).help("Keyframe \(label) at the playhead")
        }
    }

    private func color(_ key: String, _ label: String) -> some View {
        HStack {
            Text(label).frame(width: 64, alignment: .leading)
            TextField(label, text: Binding(get: { props[key] as? String ?? "" }, set: { model.set([key: $0], name: label) }))
                .textFieldStyle(.roundedBorder)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(id).font(.headline)
                Text(type).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { Task { await model.select(nil) } } label: { Image(systemName: "xmark.circle") }.buttonStyle(.plain)
            }
            if type == "text" {
                TextEditor(text: $text.value).font(.body).frame(height: 70).border(Color.secondary.opacity(0.3))
                    .onAppear { text.value = props["text"] as? String ?? ((props["spans"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? "") }
                Button("Apply Text") { model.set(["text": text.value], name: "Text") }
                number("size", "Size")
                color("color", "Colour")
            }
            number("x", "X", step: 10)
            number("y", "Y", step: 10)
            if props["w"] != nil || type != "text" { number("w", "Width", step: 10) }
            if props["h"] != nil || ["shape", "sprite", "image"].contains(type) { number("h", "Height", step: 10) }
            number("rotation", "Rotation", step: 5)
            number("scale", "Scale", step: 0.05)
            number("opacity", "Opacity", step: 0.1)
            number("z", "Z")
            if type == "shape" { color("fill", "Fill"); color("stroke", "Stroke") }
            if type == "path" { color("stroke", "Stroke"); color("fill", "Fill"); number("draw", "Drawn", step: 0.1) }
            if type == "code" {
                TextEditor(text: $text.value).font(.system(.body, design: .monospaced)).frame(height: 120).border(Color.secondary.opacity(0.3))
                    .onAppear { text.value = props["code"] as? String ?? "" }
                Button("Apply Code") { model.set(["code": text.value], name: "Code") }
                color("lang", "Language")
                number("size", "Size")
                color("theme", "Theme")
                HStack {
                    Text("Focus").frame(width: 64, alignment: .leading)
                    TextField("lines, e.g. 2-3 (empty clears)", text: $focus.value).textFieldStyle(.roundedBorder)
                    Button("At Playhead") { model.focusLines(focus.value) }
                }
            }
            if type == "math" {
                TextField("TeX", text: $text.value).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                    .onAppear { text.value = props["tex"] as? String ?? "" }
                Button("Apply TeX") { model.set(["tex": text.value], name: "TeX") }
                number("size", "Size")
                color("color", "Colour")
            }
            if type == "graph" {
                TextField("f(x)", text: $text.value).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                    .onAppear { text.value = props["fn"] as? String ?? "" }
                Button("Apply f(x)") { model.set(["fn": text.value], name: "Function") }
                color("stroke", "Stroke")
                number("dotT", "Dot", step: 0.05)
            }
            if type == "axes" { color("stroke", "Stroke"); number("draw", "Drawn", step: 0.1) }
            if let key = BoardEditorModel.morphable[type] {
                Divider()
                Text("Morph to next").font(.subheadline.weight(.semibold))
                TextEditor(text: $next.value).font(.system(.body, design: .monospaced)).frame(height: type == "code" ? 110 : 44).border(Color.secondary.opacity(0.3))
                    .onAppear { next.value = model.lastState(id) }
                HStack {
                    Text(key == "code" ? "Kept tokens glide, removed fade, added grow." : key == "tex" ? "Matching symbols move into place." : key == "fn" ? "The curve bends into the new one." : "The outline reshapes.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Morph at Playhead") { model.morphToNext(next.value) }.disabled(next.value.isEmpty || next.value == model.lastState(id))
                }
            }
        }
    }
}

struct AnimationInspector: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Animation").font(.headline)
                Spacer()
                Menu("Add at Playhead") {
                    ForEach(BoardEditorModel.presets, id: \.self) { p in Button(p) { model.addPreset(p) } }
                }.fixedSize()
            }
            ForEach(Array(model.selectedAnimations.enumerated()), id: \.offset) { _, a in
                let aid = a["id"] as? String ?? ""
                HStack {
                    Text((a["preset"] as? String) ?? "keys: " + ((a["tracks"] as? [String: Any])?.keys.sorted().joined(separator: ",") ?? "")).lineLimit(1)
                    Spacer()
                    if a["preset"] != nil {
                        TextField("at", value: Binding(get: { a["start"] as? Double ?? 0 }, set: { model.updateAnimation(aid, start: $0) }),
                                  format: .number.precision(.fractionLength(0...2))).frame(width: 52)
                        TextField("for", value: Binding(get: { a["duration"] as? Double ?? 0.5 }, set: { model.updateAnimation(aid, duration: $0) }),
                                  format: .number.precision(.fractionLength(0...2))).frame(width: 44)
                    }
                    Button { model.removeAnimation(aid) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                }
                .font(.callout)
            }
        }
    }
}

struct CameraInspector: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Camera").font(.headline)
                Spacer()
                Menu("Add Shot") {
                    ForEach(BoardEditorModel.moves, id: \.self) { m in Button(m) { model.addShot(move: m) } }
                }.fixedSize().help("At the playhead, framing the selection (or everything)")
            }
            ForEach(Array((model.doc?.shots ?? []).enumerated()), id: \.offset) { _, s in
                let id = s["id"] as? String ?? ""
                HStack {
                    Button(String(format: "%.1f", s["start"] as? Double ?? 0)) { Task { await model.seek(s["start"] as? Double ?? 0) } }
                        .buttonStyle(.plain).font(.callout.monospacedDigit())
                    Picker("", selection: Binding(get: { s["move"] as? String ?? "ease" }, set: { model.updateShot(id, ["move": $0]) })) {
                        ForEach(BoardEditorModel.moves, id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().frame(width: 110)
                    TextField("for", value: Binding(get: { s["duration"] as? Double ?? 1 }, set: { model.updateShot(id, ["duration": $0]) }),
                              format: .number.precision(.fractionLength(0...2))).frame(width: 44)
                    Spacer()
                    Button { model.removeShot(id) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                }
            }
        }
    }
}

/// Board as a mode.
struct BoardMode: BoothMode {
    let id = "board"
    let title = "Board"
    let systemImage = "square.on.square.dashed"

    func makeView(_ state: AppState) -> AnyView { AnyView(BoardView().environmentObject(state)) }
}
