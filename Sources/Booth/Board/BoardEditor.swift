import AppKit
import AVFoundation
import SwiftUI
import WebKit

// Board's editor: the motion document live in its player. On the canvas: click to select (shift adds), drag to
// move, handles to resize and rotate, double-click to edit text in place, arrows to nudge, copy/paste/duplicate,
// and a free view that shows the whole world with the camera's frame to drag. Auto-key turns changes into keys at
// the playhead. A timeline (BoardTimeline.swift) holds rows for lines, camera shots and elements with draggable
// presets and keys; the inspector (BoardInspector.swift) edits the selection, keys, shots and layers; the library
// (BoardLibrary.swift) adds things. Every change is a MotionDocument op (the MCP `motion` tool uses the same
// ones), written to scene.json (debounced) and pushed live with setProps where the player can apply it; other
// changes reload the scene in place. Edits on disk from elsewhere (MCP, CLI) come in live, merged with any
// unsaved ones here.

@MainActor
final class BoardEditorModel: ObservableObject {
    struct KeyRef: Equatable {
        var id: String
        var prop: String?
        var t: Double
    }

    let state: AppState
    let projectID: String
    @Published var player: MotionPlayer?
    @Published var doc: MotionDocument?
    /// The playhead time lives in its own object so playback only redraws what shows it (the playhead line and the time),
    /// not the timeline's rows and the inspector; a change while paused (a seek) still refreshes the whole editor.
    let now = BoardClock()
    var time: Double {
        get { now.time }
        set { if !playing { objectWillChange.send() }; now.time = newValue }
    }
    @Published var duration = 0.0
    @Published var playing = false
    /// The primary selection; `multi` holds the others (shift-click).
    @Published var selection: String?
    @Published var multi: [String] = []
    /// The selection's bounds in canvas pixels (for the handles), and the others'.
    @Published var selectionRect: CGRect?
    @Published var extraRects: [String: CGRect] = [:]
    @Published var hover: String?
    @Published var hoverRect: CGRect?
    @Published var selectedShot: String?
    @Published var selectedKey: KeyRef?
    @Published var selectedAnim: String?
    /// Changes at the playhead become keys (see MotionDocument.autoKeyOps).
    @Published var autoKey = false
    /// The world through a view that fits everything, with the scene's camera drawn as a frame.
    @Published var freeView = false
    /// The scene's camera at the playhead, and the free view's camera ({cx, cy, zoom, roll, tiltX, tiltY}).
    @Published var camera: [String: Double]?
    @Published var view: [String: Double]?
    /// Timeline zoom (points per second; 0 fits the scene) and its left edge in seconds.
    @Published var pxPerSecond = 0.0
    @Published var viewStart = 0.0
    @Published var expanded: Set<String> = []
    @Published var animatedOnly = true
    @Published var editingText: String?
    @Published var showLibrary = false
    @Published var showSaveToKit = false
    @Published var showMusic = false
    /// Bumped when a kit changes, so the library re-reads kits.
    @Published var kitsVersion = 0
    @Published var enterPreset = "FadeIn"
    @Published var onScreen = false
    @Published var rendering: Double?
    @Published var error: String?
    @Published var drawings: [GoDrawClient.Summary] = []
    let keyFocus = TimelineFocus()
    private let undoStack = UndoStack<Data>()
    /// The editor on screen (for the app's control socket: seek, play, select, views, and a look at the player).
    static weak var current: BoardEditorModel?
    private var playhead: BoardPlayhead?
    private var saveTask: Task<Void, Never>?
    private var clock: Timer?
    private var watch: Timer?
    /// scene.json as last read or written here; a different file means someone else (MCP, the CLI) changed it.
    private var onDisk: Data?
    /// Ops applied since the last save, replayed over the file if someone else changed it meanwhile (nil after an
    /// undo, which can't be replayed).
    private var pendingOps: [[String: Any]]? = []
    private var lastClick: (id: String, at: Date)?
    private var hoverBusy = false

    static let presets = ["Write", "Create", "FadeIn", "Indicate", "Circumscribe", "fade-in", "fade-out", "pop-in", "slide-in", "slide-out", "move-to",
                          "draw-on", "draw-off", "type-on", "words-in", "words-out", "swing", "stamp", "pulse", "bump", "shatter", "flow", "drift",
                          "spin", "wobble", "shake", "trace"]
    static let enterPresets = ["FadeIn", "Write", "Create", "pop-in", "slide-in", "words-in", "draw-on", "none"]
    static let exitPresets: Set<String> = ["fade-out", "slide-out", "draw-off", "words-out", "shatter", "fadeout"]
    static let eases = ["power2.inOut", "power2.out", "power2.in", "power1.inOut", "power3.out", "power4.inOut", "sine.inOut", "sine.out",
                        "expo.out", "expo.inOut", "back.out(1.7)", "elastic.out", "bounce.out", "circ.inOut", "none"]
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
    var t2: Double { (time * 100).rounded() / 100 }

    func open() async {
        guard let bundle else { return }
        do {
            let d = try MotionDocument.load(bundle)
            // Players only add features under the same API, so an older copy in the bundle is brought up to Booth's
            // (faster live playback, newer effects) before it's shown.
            if let t = MotionDocument.playerTemplate { try? d.upgradePlayer(to: MotionDocument.playerFeatures(t)) }
            doc = d
            let p = MotionPlayer(bundle: bundle, offscreen: false, editor: true)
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
    func reloadIfChangedOnDisk() {
        guard let d = doc, let data = try? Data(contentsOf: d.sceneURL), data != onDisk else { return }
        if saveTask != nil { flushSave(); return }
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        onDisk = data
        undoStack.push(d.data, "Outside Edit")
        var nd = d
        nd.scene = o
        doc = nd
        dropMissing()
        Task { await reloadPlayer() }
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
                clock = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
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
                let t = await p.currentTime
                time = t
                await refreshSelection()
            }
        }
    }

    // MARK: Selection

    var selectionIDs: [String] {
        guard let s = selection else { return [] }
        return [s] + multi.filter { $0 != s }
    }

    /// Locked itself or inside a locked group.
    func locked(_ id: String) -> Bool {
        var cur: String? = id
        while let c = cur, let e = doc?.element(c) {
            if e["locked"] as? Bool == true { return true }
            cur = e["parent"] as? String
        }
        return false
    }

    /// The topmost element under a canvas point that isn't locked.
    func hit(_ p: CGPoint) async -> String? {
        (await player?.ids(at: p) ?? []).first { !locked($0) }
    }

    /// A click in the preview, in canvas pixels. Returns true when it was a double-click on the same element.
    @discardableResult
    func click(canvasPoint p: CGPoint, extend: Bool = false) async -> Bool {
        let id = await hit(p)
        let double = id != nil && lastClick?.id == id && Date().timeIntervalSince(lastClick?.at ?? .distantPast) < 0.45
        lastClick = id.map { ($0, Date()) }
        if extend, let id {
            if selection == nil { selection = id } else if selection == id || multi.contains(id) {
                multi.removeAll { $0 == id }
                if selection == id { selection = multi.popLast() }
            } else { multi.append(id) }
        } else {
            if selection != id { selectedKey = nil; selectedAnim = nil }
            selection = id
            multi = []
        }
        if id != nil { selectedShot = nil }
        keyFocus.focus()
        await refreshSelection()
        if double, let id, ["text", "code", "math"].contains(doc?.element(id)?["type"] as? String ?? "") { editingText = id }
        return double
    }

    func select(_ id: String?, extend: Bool = false) async {
        keyFocus.focus()
        if extend, let id, selection != nil {
            if !selectionIDs.contains(id) { multi.append(id) }
        } else {
            if selection != id { selectedKey = nil; selectedAnim = nil }
            selection = id
            multi = []
        }
        if id != nil { selectedShot = nil }
        await refreshSelection()
    }

    func selectMany(_ ids: [String]) async {
        selection = ids.first
        multi = Array(ids.dropFirst())
        selectedKey = nil
        selectedAnim = nil
        if !ids.isEmpty { selectedShot = nil }
        await refreshSelection()
    }

    func deselectAll() async {
        if editingText != nil { editingText = nil; return }
        selection = nil
        multi = []
        selectedKey = nil
        selectedAnim = nil
        selectedShot = nil
        await refreshSelection()
    }

    func hoverAt(_ p: CGPoint?) {
        guard let p else { hover = nil; hoverRect = nil; return }
        guard !hoverBusy else { return }
        hoverBusy = true
        Task {
            defer { hoverBusy = false }
            let id = await hit(p)
            if id != hover { hover = id; hoverRect = nil }
            if let id { hoverRect = await player?.rect(id) }
        }
    }

    func refreshSelection() async {
        selectionRect = nil
        if let id = selection { selectionRect = await player?.rect(id) }
        var r: [String: CGRect] = [:]
        for id in multi where id != selection { r[id] = await player?.rect(id) }
        extraRects = r
        if let h = hover { hoverRect = await player?.rect(h) }
        if let s = await player?.editorState() { camera = s.real; view = s.view }
    }

    /// Forget selections that no longer exist (after an undo or an outside edit).
    private func dropMissing() {
        guard let d = doc else { return }
        if let s = selection, d.element(s) == nil { selection = nil }
        multi.removeAll { d.element($0) == nil }
        if let s = selectedShot, !d.shots.contains(where: { $0["id"] as? String == s }) { selectedShot = nil }
        if let a = selectedAnim, !d.animations.contains(where: { $0["id"] as? String == a }) { selectedAnim = nil }
        if let k = selectedKey, d.keys(k.id, prop: k.prop).first(where: { abs($0.t - k.t) < 0.005 }) == nil { selectedKey = nil }
        if let h = hover, d.element(h) == nil { hover = nil; hoverRect = nil }
    }

    var selectedElement: [String: Any]? { selection.flatMap { doc?.element($0) } }
    var selectedProps: [String: Any] { selection.flatMap { doc?.props($0) } ?? [:] }
    var selectedAnimations: [[String: Any]] { (doc?.animations ?? []).filter { $0["target"] as? String == selection } }

    // MARK: Editing

    /// Apply ops to the document; push prop edits live, reload the scene for anything else.
    func edit(_ ops: [[String: Any]], name: String) {
        guard var d = doc, !ops.isEmpty else { return }
        let old = d
        do {
            _ = try d.apply(ops)
        } catch {
            state.message = error.localizedDescription
            return
        }
        undoStack.push(old.data, name)
        doc = d
        pendingOps?.append(contentsOf: ops)
        scheduleSave()
        // New kinds of elements and presets need a newer player than an older bundle shipped with.
        let upgraded = MotionDocument.needsV2(ops) && ((try? d.upgradePlayer()) ?? false)
        let live = upgraded ? nil : Self.liveChanges(old, d)
        Task {
            if upgraded, let p = player {
                // reload the page so the new player script runs
                try? await p.load(scene: try? JSONSerialization.data(withJSONObject: d.scene))
                duration = p.duration
                if freeView { await p.setView(view) }
                try? await p.seek(time)
            } else if let live {
                for id in live { try? await player?.setProps(id, d.props(id)) }
                try? await player?.seek(time)
            } else {
                await reloadPlayer()
                return
            }
            await refreshSelection()
        }
    }

    private func reloadPlayer() async {
        guard let d = doc else { return }
        try? await player?.reload(scene: d.scene)
        duration = player?.duration ?? duration
        try? await player?.seek(time)
        await refreshSelection()
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): (a as AnyObject).isEqual(b)
        default: false
        }
    }

    /// The elements whose props changed when nothing else did (and no prop was removed): those setProps can apply.
    static func liveChanges(_ a: MotionDocument, _ b: MotionDocument) -> [String]? {
        for k in Set(a.scene.keys).union(b.scene.keys) where k != "elements" { if !same(a.scene[k], b.scene[k]) { return nil } }
        let ea = a.elements, eb = b.elements
        guard ea.count == eb.count else { return nil }
        var out: [String] = []
        for (x, y) in zip(ea, eb) {
            let strip: ([String: Any]) -> [String: Any] = { $0.filter { !["props", "locked", "name"].contains($0.key) } }
            guard same(strip(x), strip(y)) else { return nil }
            let px = x["props"] as? [String: Any] ?? [:], py = y["props"] as? [String: Any] ?? [:]
            if !same(px, py) {
                guard Set(px.keys).isSubset(of: Set(py.keys)) else { return nil }
                out.append(x["id"] as? String ?? "")
            }
        }
        return out
    }

    /// The ops that change props of `id` at the playhead: through auto-key when it's on; a prop that already has keys
    /// gets a key at the playhead either way (a base value under keys wouldn't show).
    func writeOps(_ id: String, _ props: [String: Any]) -> [[String: Any]] {
        guard let d = doc else { return [] }
        if autoKey { return [["op": "set", "id": id, "props": props, "at": t2]] }
        var rest: [String: Any] = [:], ops: [[String: Any]] = []
        for (k, v) in props {
            if MotionDocument.keyable.contains(k), !d.keys(id, prop: k).isEmpty { ops.append(["op": "key", "id": id, "prop": k, "t": t2, "value": v]) }
            else { rest[k] = v }
        }
        if !rest.isEmpty { ops.insert(["op": "set", "id": id, "props": rest], at: 0) }
        return ops
    }

    /// True when a change to `prop` of `id` now would write a key rather than the base value.
    func keys(_ id: String, _ prop: String) -> Bool {
        guard let d = doc, MotionDocument.keyable.contains(prop) else { return false }
        return !d.keys(id, prop: prop).isEmpty || (autoKey && d.keyedAt(id, time))
    }

    /// A prop as it is at the playhead (keyed value if keyed, else the base value).
    func value(_ id: String, _ prop: String) -> Double? {
        guard let d = doc else { return nil }
        if MotionDocument.keyable.contains(prop), !d.keys(id, prop: prop).isEmpty { return d.valueAt(id, prop, time) }
        return MotionDocument.num(d.props(id)[prop])
    }

    func set(_ props: [String: Any], name: String = "Edit") {
        let ids = selectionIDs
        guard !ids.isEmpty else { return }
        edit(ids.flatMap { writeOps($0, props) }, name: name)
    }

    /// Preview props on the player only (while dragging); the edit commits on release.
    func preview(_ id: String, _ props: [String: Any]) {
        guard let d = doc else { return }
        Task { try? await player?.setProps(id, d.props(id).merging(props) { _, b in b }) }
    }

    /// Canvas pixels per element unit for `id` (screen size over world size), so drags work zoomed and inside groups.
    func unitsPerPixel(_ id: String) async -> Double {
        guard let p = player, let screen = await p.rect(id), let world = await p.rect(id, world: true), screen.width > 0.5 else { return 1 }
        return world.width / screen.width
    }

    /// Drag (or nudge) the selection by a distance in canvas pixels.
    func move(by d: CGSize) async {
        var ops: [[String: Any]] = []
        for id in selectionIDs where !locked(id) {
            let k = await unitsPerPixel(id)
            ops += moveOps(id, dx: d.width * k, dy: d.height * k)
        }
        edit(ops, name: "Move")
    }

    /// Nudge by element units (arrow keys).
    func nudge(dx: Double, dy: Double) {
        edit(selectionIDs.filter { !locked($0) }.flatMap { moveOps($0, dx: dx, dy: dy) }, name: "Nudge")
    }

    private func moveOps(_ id: String, dx: Double, dy: Double) -> [[String: Any]] {
        let x = (value(id, "x") ?? 0) + dx, y = (value(id, "y") ?? 0) + dy
        return writeOps(id, ["x": (x * 10).rounded() / 10, "y": (y * 10).rounded() / 10])
    }

    /// The selection's handles: a new screen rect (canvas pixels) from a handle drag. Shapes, sprites and images get a
    /// new w/h (and x/y when a left or top edge moved); text gets a wrap width from the sides and a font size from the
    /// corners; code and math scale their size; anything without a size scales. Keyed elements (or under auto-key)
    /// scale through a key instead.
    func resize(_ id: String, from r0: CGRect, to r1: CGRect, corner: Bool) async {
        guard let d = doc, let e = d.element(id), r0.width > 0.5, r0.height > 0.5, !locked(id) else { return }
        let type = e["type"] as? String ?? "", p = d.props(id)
        let k = await unitsPerPixel(id)
        let fx = r1.width / r0.width, fy = r1.height / r0.height
        let uniform = corner ? (abs(fx - 1) > abs(fy - 1) ? fx : fy) : (abs(r1.width - r0.width) > 0.5 ? fx : fy)
        if keys(id, "scale") || (autoKey && d.keyedAt(id, time)) {
            let s = (value(id, "scale") ?? 1) * uniform
            edit(writeOps(id, ["scale": (s * 1000).rounded() / 1000]), name: "Resize")
            return
        }
        var props: [String: Any] = [:]
        let w = MotionDocument.num(p["w"]), h = MotionDocument.num(p["h"])
        let ax = MotionDocument.num(p["anchorX"]) ?? 0, ay = MotionDocument.num(p["anchorY"]) ?? 0
        func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        switch type {
        case "shape", "sprite", "image", "axes":
            guard let w, let h else { fallthrough }
            props["w"] = round1(max(1, w * fx))
            props["h"] = round1(max(1, h * fy))
            let dl = (r1.minX - r0.minX) * k, dr = (r1.maxX - r0.maxX) * k, dt = (r1.minY - r0.minY) * k, db = (r1.maxY - r0.maxY) * k
            if abs(dl) > 0.01 || abs(dr) > 0.01 { props["x"] = round1((value(id, "x") ?? 0) + dl * (1 - ax) + dr * ax) }
            if abs(dt) > 0.01 || abs(db) > 0.01 { props["y"] = round1((value(id, "y") ?? 0) + dt * (1 - ay) + db * ay) }
        case "text" where !corner && abs(r1.width - r0.width) > 0.5:
            props["w"] = round1(max(10, (w ?? r0.width * k) * fx))
            if abs(r1.minX - r0.minX) > 0.5 { props["x"] = round1((value(id, "x") ?? 0) + (r1.minX - r0.minX) * k) }
        case "text", "code", "math":
            props["size"] = MotionDocument.r2(max(4, (MotionDocument.num(p["size"]) ?? (type == "math" ? 56 : type == "code" ? 28 : 24)) * uniform))
            if let w { props["w"] = round1(w * uniform) }
        default:
            props["scale"] = (((MotionDocument.num(p["scale"]) ?? 1) * uniform) * 1000).rounded() / 1000
        }
        edit(writeOps(id, props), name: "Resize")
    }

    func rotate(_ id: String, by degrees: Double) {
        guard !locked(id) else { return }
        let r = ((value(id, "rotation") ?? 0) + degrees) * 10
        edit(writeOps(id, ["rotation": r.rounded() / 10]), name: "Rotate")
    }

    func step(undo isUndo: Bool) -> Bool {
        guard let d = doc else { return false }
        guard let data = isUndo ? undoStack.undo(current: d.data) : undoStack.redo(current: d.data),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        var nd = d
        nd.scene = o
        doc = nd
        pendingOps = nil
        dropMissing()
        scheduleSave()
        Task { await reloadPlayer() }
        return true
    }

    var undoName: String? { undoStack.undoName }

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
        guard var d = doc else { return }
        // Someone else saved meanwhile: replay this editor's ops over their file, so neither side's edits are lost.
        if let disk = try? Data(contentsOf: d.sceneURL), disk != onDisk, let ops = pendingOps,
           let o = try? JSONSerialization.jsonObject(with: disk) as? [String: Any] {
            var merged = d
            merged.scene = o
            if (try? merged.apply(ops)) != nil {
                undoStack.push(d.data, "Outside Edit")
                d = merged
                doc = merged
                dropMissing()
                Task { await reloadPlayer() }
            }
        }
        if (try? JSONSerialization.jsonObject(with: onDisk ?? Data()) as? NSDictionary) != (d.scene as NSDictionary) {
            do { try d.save(); onDisk = try? Data(contentsOf: d.sceneURL) } catch { state.message = "Saving the scene: \(error.localizedDescription)" }
        }
        pendingOps = []
        objectWillChange.send()
    }

    // MARK: Clipboard, duplicate, delete, group, order, lock, hide

    static let pasteType = NSPasteboard.PasteboardType("com.booth.motion-elements")

    func copySelection() {
        guard let d = doc, !selectionIDs.isEmpty else { return }
        var tree: Set<String> = []
        for id in selectionIDs { tree.formUnion(d.subtree(id)) }
        let els = d.elements.filter { tree.contains($0["id"] as? String ?? "") }
        let anims = d.animations.filter { tree.contains($0["target"] as? String ?? "") }
        guard let data = try? JSONSerialization.data(withJSONObject: ["elements": els, "animations": anims, "roots": selectionIDs]) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: Self.pasteType)
        pb.setString(String(decoding: data, as: UTF8.self), forType: .string)
    }

    func cutSelection() {
        copySelection()
        deleteSelection()
    }

    /// Paste copied elements (with their animations) beside the originals, under new ids.
    func paste() {
        guard let d = doc, let data = NSPasteboard.general.data(forType: Self.pasteType),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let els = o["elements"] as? [[String: Any]], !els.isEmpty else { return }
        let roots = Set(o["roots"] as? [String] ?? [])
        var map: [String: String] = [:]
        for e in els { if let id = e["id"] as? String { map[id] = d.freeID(id, avoiding: Set(map.values)) } }
        var ops: [[String: Any]] = []
        for e in els {
            guard let id = e["id"] as? String else { continue }
            var c = e
            c["id"] = map[id]
            if let par = e["parent"] as? String { c["parent"] = map[par] ?? (d.element(par) != nil ? par : nil) }
            if roots.contains(id) || c["parent"] == nil {
                var p = c["props"] as? [String: Any] ?? [:]
                p["x"] = (MotionDocument.num(p["x"]) ?? 0) + 30
                p["y"] = (MotionDocument.num(p["y"]) ?? 0) + 30
                c["props"] = p
            }
            ops.append(["op": "add", "element": c])
        }
        var taken = Set(d.animations.compactMap { $0["id"] as? String })
        for a in o["animations"] as? [[String: Any]] ?? [] {
            guard let tg = a["target"] as? String, let nt = map[tg] else { continue }
            var c = a
            c["target"] = nt
            var aid = (a["id"] as? String ?? "a").replacingOccurrences(of: tg, with: nt)
            while taken.contains(aid) { aid += "-p" }
            taken.insert(aid)
            c["id"] = aid
            ops.append(["op": "animate", "animation": c])
        }
        edit(ops, name: "Paste")
        Task { await selectMany(els.compactMap { e in (e["id"] as? String).flatMap { roots.contains($0) ? map[$0] : nil } }) }
    }

    func duplicate() {
        guard let d = doc, !selectionIDs.isEmpty else { return }
        var ops: [[String: Any]] = [], made: [String] = [], taken: Set<String> = []
        for id in selectionIDs {
            let nid = d.freeID(id, avoiding: taken)
            taken.formUnion(d.subtree(id).map { $0 + "-copy" })
            taken.insert(nid)
            made.append(nid)
            ops.append(["op": "duplicate", "id": id, "new_id": nid])
        }
        edit(ops, name: "Duplicate")
        Task { await selectMany(made) }
    }

    func deleteSelection() {
        let ids = selectionIDs.filter { !locked($0) }
        guard let d = doc, !ids.isEmpty else { return }
        // Removing a group removes its children: skip ids already inside another removed one.
        let inside = Set(ids.flatMap { d.subtree($0).subtracting([$0]) })
        edit(ids.filter { !inside.contains($0) }.map { ["op": "remove", "id": $0] }, name: "Delete")
        Task { await select(nil) }
    }

    /// Delete whatever is selected most specifically: a key, else a preset, else a shot, else the elements.
    func deleteSelected() {
        if let k = selectedKey {
            var op: [String: Any] = ["op": "unkey", "id": k.id, "t": k.t]
            if let p = k.prop { op["prop"] = p }
            edit([op], name: "Delete Key")
            selectedKey = nil
        } else if let a = selectedAnim {
            removeAnimation(a)
            selectedAnim = nil
        } else if let s = selectedShot {
            removeShot(s)
            selectedShot = nil
        } else {
            deleteSelection()
        }
    }

    func group() {
        guard let d = doc, selectionIDs.count >= 1 else { return }
        let gid = d.freeID("group")
        edit([["op": "group", "ids": selectionIDs, "id": gid]], name: "Group")
        Task { await select(gid) }
    }

    func ungroup() {
        guard let id = selection, let d = doc, d.element(id)?["type"] as? String == "group" else { return }
        let kids = d.elements.filter { $0["parent"] as? String == id }.compactMap { $0["id"] as? String }
        edit([["op": "ungroup", "id": id]], name: "Ungroup")
        Task { await selectMany(kids) }
    }

    func order(_ to: String) {
        guard let id = selection else { return }
        edit([["op": "z", "id": id, "to": to]], name: "Arrange")
    }

    func order(_ id: String, above other: String) {
        edit([["op": "z", "id": id, "above": other]], name: "Arrange")
    }

    func setLocked(_ ids: [String], _ on: Bool) { edit([["op": "lock", "ids": ids, "on": on]], name: on ? "Lock" : "Unlock") }
    func setHidden(_ ids: [String], _ on: Bool) { edit([["op": "hide", "ids": ids, "on": on]], name: on ? "Hide" : "Show") }

    /// Text, code or TeX edited in place.
    func commitText(_ id: String, _ text: String) {
        editingText = nil
        guard let e = doc?.element(id) else { return }
        let key = ["code": "code", "math": "tex"][e["type"] as? String ?? ""] ?? "text"
        edit([["op": "set", "id": id, "props": [key: text]]], name: "Text")
        keyFocus.focus()
    }

    func textOf(_ id: String) -> String {
        let p = doc?.props(id) ?? [:]
        switch doc?.element(id)?["type"] as? String {
        case "code": return p["code"] as? String ?? ""
        case "math": return p["tex"] as? String ?? ""
        default: return p["text"] as? String ?? ((p["spans"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? "")
        }
    }

    // MARK: Adding things

    /// Where new things go: the middle of the view (the camera's centre for the world, the canvas centre on screen),
    /// and element units per canvas pixel there.
    var insertPoint: (x: Double, y: Double, k: Double, layer: String?) {
        if onScreen { return (canvas.width / 2, canvas.height / 2, 1, "screen") }
        let c = camera ?? [:]
        let z = max(0.05, c["zoom"] ?? 1)
        return (c["cx"] ?? canvas.width / 2, c["cy"] ?? canvas.height / 2, 1 / z, nil)
    }

    /// Add an element centred on the view, with the enter preset at the playhead, and select it.
    func insert(_ type: String, base: String, props p0: [String: Any], size: CGSize, enter: String? = nil, name: String) {
        guard let d = doc else { return }
        let id = d.freeID(base)
        let ip = insertPoint
        var props = p0
        let w = size.width * ip.k, h = size.height * ip.k
        props["x"] = ((ip.x - w / 2) * 10).rounded() / 10
        props["y"] = ((ip.y - h / 2) * 10).rounded() / 10
        if props["z"] == nil { props["z"] = 40 }
        for key in ["w", "h", "size", "strokeWidth"] { if let v = MotionDocument.num(props[key]) { props[key] = (v * ip.k * 10).rounded() / 10 } }
        var e: [String: Any] = ["id": id, "type": type, "props": props]
        if let l = ip.layer { e["layer"] = l }
        var op: [String: Any] = ["op": "add", "element": e]
        let pre = enter ?? enterPreset
        if pre != "none" { op["enter"] = pre; op["at"] = t2; op["duration"] = ["Write", "Create", "draw-on", "words-in"].contains(pre) ? 1.2 : 0.6 }
        edit([op], name: name)
        Task { await select(id) }
    }

    // MARK: Kits

    /// Put a kit component at the middle of the view, at the playhead (its own animations, or the chosen entrance).
    func insertComponent(kit: String, component: String) {
        guard var d = doc else { return }
        let ip = insertPoint
        var op: [String: Any] = ["op": "insert", "kit": kit, "component": component, "at": [(ip.x * 10).rounded() / 10, (ip.y * 10).rounded() / 10], "t": t2]
        if let l = ip.layer { op["layer"] = l }
        if enterPreset != "none" { op["enter"] = enterPreset }
        do {
            let x = try MotionKit.expand([op], doc: &d)
            let root = (x.ops.first { $0["op"] as? String == "add" }?["element"] as? [String: Any])?["id"] as? String
            edit(x.ops, name: "Insert \(component)")
            if let root { Task { await select(root) } }
        } catch { state.message = error.localizedDescription }
    }

    /// Give the film a kit's look (theme, fonts, background, camera defaults).
    func useKit(_ kit: String) {
        guard var d = doc else { return }
        do { edit(try MotionKit.expand([["op": "use_kit", "kit": kit]], doc: &d).ops, name: "Use Kit") } catch { state.message = error.localizedDescription }
    }

    /// Save the selection (with what's inside it and its animations) into a kit as a component.
    func saveSelectionToKit(kit: String, id: String, name: String, keepAnimations: Bool) {
        guard let d = doc, let sel = selection else { return }
        do {
            var k = try MotionKit.create(kit, extends: kit == "house" ? [] : ["house"])
            try k.saveComponent(id, name: name, from: d, element: sel, animations: keepAnimations)
            state.message = "Saved \(name) to \(k.name)"
            kitsVersion += 1
        } catch { state.message = error.localizedDescription }
    }

    func addText() {
        insert("text", base: "text", props: ["w": 900, "text": "New headline", "font": "sans", "size": 64, "weight": 700, "color": "ink", "align": "center"],
               size: CGSize(width: 900, height: 80), name: "Add Text")
    }

    func addShape(_ shape: String) {
        insert("shape", base: shape, props: ["w": 240, "h": 140, "shape": shape, "fill": "rgba(46,125,91,0.12)", "stroke": "#2E7D5B", "strokeWidth": 3, "radius": 18],
               size: CGSize(width: 240, height: 140), name: "Add Shape")
    }

    func addLine(arrow: Bool) {
        let k = insertPoint.k
        insert("path", base: arrow ? "arrow" : "line", props: ["d": "M 0 0 L \(Int(320 * k)) 0", "stroke": "ink", "strokeWidth": 4, "arrow": arrow],
               size: CGSize(width: 320, height: 0), enter: enterPreset == "FadeIn" ? "draw-on" : nil, name: arrow ? "Add Arrow" : "Add Line")
    }

    /// Code, highlighted by a small vendored tokenizer.
    func addCode() {
        insert("code", base: "code", props: ["lang": "python", "size": 30, "lineNumbers": true, "code": "def greet(name):\n    return f\"Hello, {name}\""],
               size: CGSize(width: 620, height: 160), name: "Add Code")
    }

    /// TeX through KaTeX.
    func addMath() {
        insert("math", base: "math", props: ["tex": "a^2 + b^2 = c^2", "size": 72, "color": "ink"], size: CGSize(width: 420, height: 90), name: "Add Math")
    }

    /// Axes with a graph inside, both drawn on, and a dot that traces the curve.
    func addGraph() {
        guard let d = doc else { return }
        let ax = d.freeID("axes"), g = d.freeID("graph"), t0 = t2, ip = insertPoint
        var e: [String: Any] = ["id": ax, "type": "axes", "props": ["x": ((ip.x - 360 * ip.k) * 10).rounded() / 10, "y": ((ip.y - 200 * ip.k) * 10).rounded() / 10,
                                                                     "w": 720 * ip.k, "h": 400 * ip.k, "xRange": [-4, 4, 1], "yRange": [-2, 2, 1], "stroke": "ink", "z": 30]]
        if let l = ip.layer { e["layer"] = l }
        edit([["op": "add", "element": e],
              ["op": "add", "element": ["id": g, "type": "graph", "parent": ax, "props": ["fn": "sin(x)", "stroke": "accent", "strokeWidth": 5, "dot": ["r": 10]]]],
              ["op": "animate", "animation": ["target": ax, "preset": "Create", "start": t0, "duration": 1.0]],
              ["op": "animate", "animation": ["target": g, "preset": "Create", "start": t0 + 1, "duration": 1.4]],
              ["op": "animate", "animation": ["target": g, "preset": "trace", "start": t0 + 2.6, "duration": 2.4]]], name: "Add Graph")
        Task { await select(g) }
    }

    /// A sprite from an asset already in the scene.
    func addSprite(asset: String) {
        guard let a = (doc?.scene["assets"] as? [String: Any])?[asset] as? [String: Any] else { return }
        let pad = MotionDocument.num(a["pad"]) ?? 0
        let aw = max(1, (MotionDocument.num(a["width"]) ?? 400) - 2 * pad), ah = max(1, (MotionDocument.num(a["height"]) ?? 300) - 2 * pad)
        let k = min(1, canvas.width * 0.3 / aw, canvas.height * 0.3 / ah)
        insert("sprite", base: "sprite", props: ["asset": asset, "w": (aw * k).rounded(), "h": (ah * k).rounded(), "z": 30],
               size: CGSize(width: (aw * k).rounded(), height: (ah * k).rounded()), name: "Add Sprite")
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
        edit([["op": "morph", "id": id, "to": next, "start": t2, "duration": duration]], name: "Morph to Next")
    }

    /// Focus lines of the selected code (a box glides there, the rest dims); empty clears the focus.
    func focusLines(_ spec: String) {
        guard let id = selection else { return }
        let n = spec.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        var a: [String: Any] = ["target": id, "preset": n.isEmpty ? "unfocus" : "focus", "start": t2, "duration": 0.6]
        if !n.isEmpty { a["params"] = ["lines": n.count == 1 ? [n[0], n[0]] : [n[0], n[n.count - 1]]] }
        edit([["op": "animate", "animation": a]], name: n.isEmpty ? "Unfocus" : "Focus Lines")
    }

    /// A go-draw drawing as an SVG sprite (kept in the bundle's assets, linked back to go-draw), centred on the view.
    func addSprite(from drawing: GoDrawClient.Summary) async {
        await addSprites([drawing.id])
    }

    private func addSprites(_ ids: [String]) async {
        guard var d = doc, !ids.isEmpty else { return }
        do {
            var ops: [[String: Any]] = []
            let ip = insertPoint
            for gid in ids {
                let imp = try await MotionSprites.importDrawing(gid, into: &d)
                let kk = min(1, canvas.width * 0.3 / imp.contentWidth, canvas.height * 0.3 / imp.contentHeight) * ip.k
                let w = imp.contentWidth * kk, h = imp.contentHeight * kk
                let o: [String: Any] = ["id": d.freeID("sprite", avoiding: Set(ops.compactMap { ($0["element"] as? [String: Any])?["id"] as? String })),
                                        "x": ip.x - w / 2, "y": ip.y - h / 2, "w": w]
                var e = MotionSprites.element(imp, o, doc: d)
                e["layer"] = ip.layer
                var op: [String: Any] = ["op": "add", "element": e]
                if enterPreset != "none" { op["enter"] = enterPreset; op["at"] = t2; op["duration"] = 0.7 }
                ops.append(op)
            }
            // The import wrote the assets into `d`; keep them as the state before the add, so undo keeps the files' entries.
            doc = d
            edit(ops, name: ids.count == 1 ? "Add Sprite" : "Add Sprites")
            if let last = ops.last, let id = (last["element"] as? [String: Any])?["id"] as? String { await select(id) }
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
            pendingOps = nil
            scheduleSave()
            await reloadPlayer()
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

    // MARK: Animation and keys

    func addPreset(_ preset: String) {
        guard let id = selection else { return }
        let aid = "a-\(id)-\(preset)-\(Int(time * 100))"
        edit([["op": "animate", "animation": ["id": aid, "target": id, "preset": preset, "start": t2, "duration": 0.8]]], name: "Add \(preset)")
        selectedAnim = aid
    }

    /// Key the selection's value of `prop` at the playhead, or remove the key that's there.
    func toggleKey(_ prop: String) {
        guard let d = doc else { return }
        var ops: [[String: Any]] = []
        for id in selectionIDs {
            if d.keys(id, prop: prop).contains(where: { abs($0.t - time) < 0.005 }) {
                ops.append(["op": "unkey", "id": id, "prop": prop, "t": t2])
            } else {
                ops.append(["op": "key", "id": id, "prop": prop, "t": t2, "value": value(id, prop) ?? d.baseValue(id, prop), "ease": "power2.inOut"])
            }
        }
        edit(ops, name: "Keyframe \(prop)")
    }

    func keyed(_ id: String, _ prop: String, at t: Double) -> Bool {
        doc?.keys(id, prop: prop).contains { abs($0.t - t) < 0.005 } ?? false
    }

    /// Key every keyable prop the selection has (or x and y) at the playhead.
    func keyAll() {
        guard let d = doc else { return }
        var ops: [[String: Any]] = []
        for id in selectionIDs {
            let p = d.props(id)
            let props = Set(["x", "y"]).union(MotionDocument.keyable.filter { p[$0] != nil || !d.keys(id, prop: $0).isEmpty })
            for k in props.sorted() { ops.append(["op": "key", "id": id, "prop": k, "t": t2, "value": value(id, k) ?? d.baseValue(id, k)]) }
        }
        edit(ops, name: "Keyframe")
    }

    func moveKey(_ k: KeyRef, to t: Double) {
        var op: [String: Any] = ["op": "edit_key", "id": k.id, "t": k.t, "to": MotionDocument.r2(max(0, min(duration, t)))]
        if let p = k.prop { op["prop"] = p }
        edit([op], name: "Move Key")
        selectedKey = KeyRef(id: k.id, prop: k.prop, t: MotionDocument.r2(max(0, min(duration, t))))
    }

    func setKeyEase(_ k: KeyRef, _ ease: String) {
        var op: [String: Any] = ["op": "edit_key", "id": k.id, "t": k.t, "ease": ease]
        if let p = k.prop { op["prop"] = p }
        edit([op], name: "Key Easing")
    }

    func setKeyValue(_ k: KeyRef, _ v: Double) {
        guard let p = k.prop else { return }
        edit([["op": "edit_key", "id": k.id, "prop": p, "t": k.t, "value": v]], name: "Key Value")
    }

    func removeAnimation(_ aid: String) { edit([["op": "unanimate", "id": aid]], name: "Remove Animation") }

    func updateAnimation(_ aid: String, start: Double? = nil, duration: Double? = nil, ease: String? = nil) {
        var op: [String: Any] = ["op": "edit_anim", "id": aid]
        if let start { op["start"] = MotionDocument.r2(max(0, start)) }
        if let duration { op["duration"] = MotionDocument.r2(max(0.05, duration)) }
        if let ease { op["ease"] = ease.isEmpty ? NSNull() : ease }
        edit([op], name: ease != nil ? "Easing" : "Animation Timing")
    }

    // MARK: Camera

    /// The shot being edited: the selected one, else the one the playhead is in (or last started).
    var editShotID: String? {
        selectedShot ?? doc?.shots.last { (MotionDocument.num($0["start"]) ?? 0) <= time + 1e-3 }?["id"] as? String
    }

    func shot(_ id: String) -> [String: Any]? { doc?.shots.first { $0["id"] as? String == id } }

    func selectShot(_ id: String?) async {
        keyFocus.focus()
        selectedShot = id
        if id != nil { selection = nil; multi = []; selectedKey = nil; selectedAnim = nil }
        // Show the shot's framing: the camera is there once its move is done.
        if let id, let s = shot(id) { await seek((MotionDocument.num(s["start"]) ?? 0) + (MotionDocument.num(s["duration"]) ?? 0)) }
        else { await refreshSelection() }
    }

    /// A camera shot at the playhead that frames the selection (or everything).
    func addShot(move: String) {
        let ids = selectionIDs.isEmpty
            ? (doc?.elements.filter { $0["parent"] == nil && $0["layer"] as? String != "screen" }.compactMap { $0["id"] as? String } ?? [])
            : selectionIDs
        let n = (doc?.shots.count ?? 0) + 1
        let id = "shot-\(n)-\(Int(time * 10))"
        edit([["op": "shot", "shot": ["id": id, "start": t2, "duration": 1.2, "move": move,
                                       "ease": move == "whip" ? "expo.inOut" : "power2.inOut", "frame": ["ids": ids, "padding": 80]]]], name: "Add Shot")
        selectedShot = id
    }

    func updateShot(_ id: String, _ props: [String: Any], name: String = "Shot") {
        edit([["op": "shot", "shot": props.merging(["id": id]) { a, _ in a }]], name: name)
    }

    func removeShot(_ id: String) { edit([["op": "unshot", "id": id]], name: "Remove Shot") }

    /// The shot's target becomes the camera as it is at the playhead.
    func setShotToCurrentView() {
        guard let id = editShotID, let c = camera else { state.message = "Add a shot first."; return }
        var to: [String: Any] = [:]
        for k in ["cx", "cy", "zoom", "roll", "tiltX", "tiltY"] { if let v = c[k] { to[k] = (v * 1000).rounded() / 1000 } }
        updateShot(id, ["to": to], name: "Shot to Current View")
    }

    /// The shot frames the selection (the player fits it at render time, so it follows the elements).
    func frameSelection() {
        guard !selectionIDs.isEmpty else { state.message = "Select what the shot should frame."; return }
        guard let id = editShotID else { addShot(move: "ease"); return }
        updateShot(id, ["frame": ["ids": selectionIDs, "padding": 80]], name: "Frame Selection")
    }

    /// The camera frame dragged in the free view: the edited shot's target (or the camera's start, with no shots).
    func setCameraFrame(cx: Double, cy: Double, zoom: Double) {
        let to: [String: Any] = ["cx": (cx * 10).rounded() / 10, "cy": (cy * 10).rounded() / 10, "zoom": (zoom * 1000).rounded() / 1000]
        if let id = editShotID { updateShot(id, ["to": to], name: "Shot Framing") }
        else { edit([["op": "camera", "props": ["initial": to]]], name: "Camera") }
    }

    func setFreeView(_ on: Bool) async {
        guard let p = player else { return }
        freeView = on
        if on {
            await p.setView(nil)
            await p.setView(await p.fitView())
        } else {
            await p.setView(nil)
        }
        await refreshSelection()
    }

    // MARK: Beats

    /// Beats from the project's lines (the voice-over windows), so the timeline and the script agree.
    func syncBeats() {
        guard let p = project else { return }
        let ops: [[String: Any]] = p.lines.map { l in
            ["op": "beat", "beat": ["id": "b\(l.n)", "start": l.start, "finish": l.finish, "line": l.n, "label": String(l.text.prefix(40)), "vo": l.text]]
        }
        edit(ops, name: "Beats from Lines")
    }

    func updateBeat(_ id: String, start: Double, finish: Double) {
        edit([["op": "beat", "beat": ["id": id, "start": MotionDocument.r2(max(0, start)), "finish": MotionDocument.r2(max(start + 0.1, finish))]]], name: "Beat Timing")
    }

    // MARK: Timeline view

    func zoomTimeline(_ factor: Double, around t: Double? = nil, width: Double) {
        let fit = width / max(duration, 0.1)
        let cur = pxPerSecond > 0 ? pxPerSecond : fit
        let next = min(max(800, fit * 4), max(fit, cur * factor))
        let anchor = t ?? time
        let frac = (anchor - viewStart) * cur / max(width, 1)
        pxPerSecond = abs(next - fit) < 0.5 ? 0 : next
        let px = pxPerSecond > 0 ? pxPerSecond : fit
        viewStart = clampStart(anchor - frac * width / px, width: width)
    }

    func clampStart(_ s: Double, width: Double) -> Double {
        let px = pxPerSecond > 0 ? pxPerSecond : width / max(duration, 0.1)
        return max(0, min(s, duration - width / px))
    }

    /// A compact summary of the editor (for the control socket).
    func status() -> [String: Any] {
        var o: [String: Any] = ["project": projectID, "time": ControlActions.r2(time), "duration": ControlActions.r2(duration), "playing": playing,
                                "view": freeView ? "free" : "camera", "auto_key": autoKey,
                                "timeline_zoom": pxPerSecond > 0 ? ControlActions.r2(pxPerSecond) as Any : "fit"]
        if !selectionIDs.isEmpty { o["selection"] = selectionIDs }
        if let s = selectedShot { o["shot"] = s }
        if let a = selectedAnim { o["anim"] = a }
        if let k = selectedKey { o["key"] = "\(k.id)\(k.prop.map { ".\($0)" } ?? "")@\(k.t)" }
        if let c = camera { o["camera"] = c.mapValues { ControlActions.r2($0) } }
        if saveTask != nil { o["unsaved"] = true }
        return o
    }

    // MARK: Picture

    /// Render the picture if the scene changed (Booth, Cutting Room and export use it).
    func renderPicture() async -> Bool {
        flushSave()
        guard let p = project, BoardProject.isStale(p) else { return true }
        // through the app's render queue, so it shows with the other renders (and isn't run twice)
        let j = Jobs.shared.renderPicture(p.id)
        rendering = j.progress
        defer { rendering = nil }
        let watch = Task { [weak self] in
            while !Task.isCancelled, j.active { self?.rendering = j.progress; try? await Task.sleep(nanoseconds: 200_000_000) }
        }
        await Jobs.shared.wait(j)
        watch.cancel()
        if j.status == .failed { state.message = "Rendering: \(j.error ?? "failed")" }
        return j.status == .done
    }

    /// The picture's resolution (1080p, 1440p, 4K): it renders again at that size.
    var outputHeight: Double { project.flatMap(BoardProject.document)?.outputHeight ?? 1080 }

    func setResolution(_ h: Double) {
        guard var p = project, h != outputHeight else { return }
        flushSave()
        do {
            try BoardProject.setOutputHeight(&p, h)
            state.show(try ProjectStore.save(p))
            objectWillChange.send()
        } catch { state.message = error.localizedDescription }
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
                VSplitView {
                    BoardCanvas(model: model).frame(minWidth: 340, minHeight: 220)
                    VStack(spacing: 0) {
                        BoardTransport(model: model)
                        Divider()
                        BoardTimeline(model: model)
                    }
                    .frame(minHeight: 170, idealHeight: 280)
                }
            }
            BoardInspector(model: model).frame(minWidth: 250, idealWidth: 320, maxWidth: 460)
        }
        .sheet(isPresented: $model.showLibrary) { BoardLibrary(model: model) }
        .sheet(isPresented: $model.showSaveToKit) { SaveToKitSheet(model: model) }
        .sheet(isPresented: $model.showMusic) { BoardMusicSheet(state: model.state) }
        .onDisappear { model.close() }
    }
}

/// Board as a mode.
struct BoardMode: BoothMode {
    let id = "board"
    let title = "Board"
    let systemImage = "square.on.square.dashed"

    func makeView(_ state: AppState) -> AnyView { AnyView(BoardView().environmentObject(state)) }
}

/// The editor's playhead time (see `BoardEditorModel.now`).
final class BoardClock: ObservableObject {
    @Published var time = 0.0
}

/// Board's music: the shared music panel (also in Booth's finishing panel) in a sheet.
struct BoardMusicSheet: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Music").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Form { MusicSection() }
                .formStyle(.grouped)
        }
        .frame(width: 520, height: 640)
        .environmentObject(state)
    }
}
