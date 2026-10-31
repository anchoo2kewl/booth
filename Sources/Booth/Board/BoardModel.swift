import AppKit
import AVFoundation
import CryptoKit
import Foundation

// Board: videos made inside Booth as motion documents (`.boothmotion`, see docs/MOTION.md). The bundle lives in the
// project (`motion/<name>.boothmotion`) and is the source of truth: elements, animations, camera shots and beats,
// all editable. Its rendered picture (`motion/render.mp4`, made by seeking the HTML player frame by frame) is the
// project's picture track, so Booth voices it with the teleprompter and Cutting Room/export treat it like any video.
// A diagram from go-draw is one way to start a bundle: auto-direction turns it plus the lines into a first cut.

/// Where a diagram came from.
struct DiagramRef: Codable, Hashable {
    /// "godraw" (a drawing on the user's go-draw server) or "file" (.excalidraw, go-draw JSON, SVG or image).
    var kind: String
    var id: String?
    var base: String?
    var path: String?
    var revision: String?
    var title: String?

    var editURL: URL? {
        guard kind == "godraw", let id, let base, let u = URL(string: base) else { return nil }
        return u.appendingPathComponent(id).appendingPathComponent("edit")
    }
}

/// The project's Board settings (`documents["board"]`).
struct BoardDocument: Codable, Hashable {
    /// The motion bundle, relative to the project folder.
    var bundle: String
    /// The diagram the bundle was made from, if any.
    var source: DiagramRef?
    /// SHA-256 of scene.json when `motion/render.mp4` was rendered; a different hash means the picture is stale.
    var renderedHash: String?
    /// Height `motion/render.mp4` was rendered at (nil: the scene's own, from before this was kept). Changing
    /// `outputHeight` makes the picture stale, and it renders again at the new size (1080p, 1440p, 4K).
    var renderedHeight: Double?
    /// Diagram-made scenes: "brand" (cream/sage/rust), "source" (the drawing's own colours) or "dark".
    var theme = "brand"
    /// "16:9", "1:1", "9:16", "4:5".
    var aspect = "16:9"
    var outputHeight: Double = 1080
    var fps: Double = 60
    /// Space around a shot's target, as a fraction of the frame.
    var padding: Double = 0.14
    /// How far the camera keeps creeping in during a shot.
    var drift: Double = 0.035
    var motionBlur = true
    /// Seconds held after the last line.
    var tail: Double = 1.5
    /// The bundle was attached to a project that has its own video: that stays the project's picture (Booth voices
    /// it, Cutting Room edits it), and the motion render is used only for Board's preview and export.
    var keepVideo: Bool?

    static let modeID = "board"

    init(bundle: String, source: DiagramRef? = nil) {
        self.bundle = bundle
        self.source = source
    }

    var aspectRatio: Double {
        let p = aspect.split(separator: ":").compactMap { Double($0) }
        return p.count == 2 && p[1] > 0 ? p[0] / p[1] : 16 / 9
    }

    var outputSize: CGSize {
        let h = outputHeight.rounded()
        var w = (h * aspectRatio).rounded()
        if Int(w) % 2 != 0 { w += 1 }
        return CGSize(width: w, height: h)
    }
}

enum CameraMove: String, Codable, CaseIterable, Identifiable {
    case cut, ease, push, pull, track, whip, orbit, drift

    var id: String { rawValue }
    var defaultDuration: Double {
        switch self {
        case .cut: 0
        case .ease: 1.1
        case .push: 1.3
        case .pull: 1.8
        case .track: 1.0
        case .whip: 0.5
        case .orbit: 1.5
        case .drift: 0.9
        }
    }
}

/// What a shot frames: element ids, a go-draw frame (by name or id), a world rect, or everything.
struct ShotTarget: Codable, Hashable {
    var ids: [String]?
    var frame: String?
    var rect: [Double]?
    var all: Bool?

    static let everything = ShotTarget(all: true)
    static func elements(_ ids: [String]) -> ShotTarget { ShotTarget(ids: ids) }
}

/// One thing that happens during a shot (the director's vocabulary; it becomes presets in the scene).
struct ShotAction: Codable, Hashable {
    enum Kind: String, Codable, CaseIterable { case reveal, draw, highlight, pulse, dim, flow, emphasis, swap, hide }
    var kind: Kind
    var ids: [String]
    /// Seconds after the shot starts.
    var at: Double = 0
    var duration: Double?
    var color: String?
    var speed: Double?
    var to: String?
}

/// The director's plan for one line: where the camera goes and what happens.
struct Shot: Codable, Hashable, Identifiable {
    var id: String
    var start: Double
    var end: Double
    var target: ShotTarget
    var padding: Double?
    var move: CameraMove = .ease
    var moveDuration: Double?
    var actions: [ShotAction] = []
    var line: Int?
    var tilt: Double?

    init(id: String, start: Double, end: Double, target: ShotTarget, move: CameraMove = .ease, actions: [ShotAction] = [], line: Int? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.target = target
        self.move = move
        self.actions = actions
        self.line = line
    }
}

enum BoardProject {
    static let modeID = BoardDocument.modeID

    static func isBoard(_ p: Project) -> Bool { p.documents?[modeID] != nil }
    static func document(_ p: Project) -> BoardDocument? { p.document(modeID, as: BoardDocument.self) }
    static func bundleURL(_ p: Project) -> URL? { document(p).map { p.dir.appendingPathComponent($0.bundle) } }
    static func renderURL(_ p: Project) -> URL { p.dir.appendingPathComponent("motion/render.mp4") }

    static func hash(_ bundle: URL) -> String? {
        guard let d = try? Data(contentsOf: bundle.appendingPathComponent("scene.json")) else { return nil }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// The rendered picture is older than the scene.
    static func isStale(_ p: Project) -> Bool {
        guard let doc = document(p), let b = bundleURL(p) else { return false }
        return doc.renderedHash != hash(b) || !FileManager.default.fileExists(atPath: renderURL(p).path)
            || (doc.renderedHeight ?? 1080) != doc.outputHeight.rounded()
    }

    // MARK: Loading a diagram

    /// A diagram from a go-draw id or URL, or a file (.excalidraw / go-draw .json / .svg / image).
    static func loadDiagram(_ ref: String, client: GoDrawClient = .shared) async throws -> (Diagram, DiagramRef) {
        let url = URL(fileURLWithPath: (ref as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: url.path) {
            switch url.pathExtension.lowercased() {
            case "json", "excalidraw":
                var d = try Diagram.decode(try Data(contentsOf: url), title: url.deletingPathExtension().lastPathComponent)
                if d.title.isEmpty { d.title = url.deletingPathExtension().lastPathComponent }
                return (d, DiagramRef(kind: "file", path: url.path, title: d.title))
            default:
                guard let img = (try? Data(contentsOf: url)).flatMap(NSImage.init(data:)), img.size.width > 0 else {
                    throw VideoError.readFailed("Can't read \(url.lastPathComponent) as a diagram")
                }
                let d = Diagram.fromImage(url, size: img.size)
                return (d, DiagramRef(kind: "file", path: url.path, title: d.title))
            }
        }
        let id = GoDrawClient.id(from: ref)
        let (d, rev, _) = try await client.fetch(id)
        return (d, DiagramRef(kind: "godraw", id: id, base: client.base.absoluteString, revision: rev, title: d.title))
    }

    // MARK: Lines

    /// Lines from plain text (a paragraph or sentence each), timed back to back at a natural reading pace.
    static func timedLines(_ texts: [String], pace: Double = 3.9, lead: Double = 0.6, gap: Double = 0.45) -> [ScriptLine] {
        var t = lead
        return texts.enumerated().map { i, text in
            let d = max(1.4, Fit.estimate(text, pace: pace) * 1.08)
            defer { t += d + gap }
            return ScriptLine(n: i + 1, start: (t * 100).rounded() / 100, finish: ((t + d) * 100).rounded() / 100, onScreen: "", text: text, original: text)
        }
    }

    static func split(text: String) -> [String] {
        let paras = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return paras.count > 1 ? paras : text.components(separatedBy: CharacterSet(charactersIn: ".!?")).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }.map { $0 + "." }
    }

    /// Lines from a scene's beats (`vo`, else `label`, as the text).
    static func lines(fromBeats doc: MotionDocument) -> [ScriptLine] {
        doc.beats.enumerated().compactMap { i, b in
            guard let s = (b["start"] as? NSNumber)?.doubleValue, let f = (b["finish"] as? NSNumber)?.doubleValue else { return nil }
            let text = (b["vo"] as? String) ?? (b["label"] as? String) ?? ""
            return ScriptLine(n: (b["line"] as? NSNumber)?.intValue ?? i + 1, start: s, finish: f, onScreen: b["label"] as? String ?? "", text: text, original: text)
        }
    }

    // MARK: Scenes from diagrams

    /// A first cut: the director's shots for these lines, as a motion scene.
    static func scene(diagram d: Diagram, lines: [ScriptLine], document doc: BoardDocument) -> (scene: [String: Any], shots: [Shot], duration: Double) {
        let shots = BoardDirector.direct(diagram: d, lines: lines, document: doc)
        let dur = max((lines.map(\.finish).max() ?? 0) + doc.tail, shots.map(\.end).max() ?? 0, 2)
        return (MotionFromDiagram.scene(diagram: d, lines: lines, shots: shots, document: doc, duration: dur), shots, dur)
    }

    // MARK: Projects

    /// A new saved Board project around a motion bundle (copied into the project). Lines come from `lines`, else the
    /// bundle's beats. The picture is rendered before returning.
    @MainActor
    static func create(bundle src: URL, title: String? = nil, lines: [ScriptLine]? = nil, source: DiagramRef? = nil,
                       settings: BoardDocument? = nil, progress: ((Double) -> Void)? = nil) async throws -> Project {
        let doc0 = try MotionDocument.load(src)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("booth-motion-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await MotionRender.movie(bundle: src, to: tmp, progress: progress)
        // The short name comes from the bundle's folder (ciso-ep1.boothmotion → ciso-ep1); the scene's title is kept
        // as the project's title.
        var p = try await ProjectStore.create(video: tmp, title: title ?? src.deletingPathExtension().lastPathComponent)
        if title == nil, let t = (doc0.scene["meta"] as? [String: Any])?["title"] as? String, !t.isEmpty { p.title = t }
        let bundle = try MotionDocument.copy(src, into: p.dir.appendingPathComponent("motion"))
        try? FileManager.default.removeItem(at: renderURL(p))
        try FileManager.default.copyItem(at: tmp, to: renderURL(p))
        p.videoPath = renderURL(p).path
        p.videoDuration = doc0.duration
        p.lines = lines ?? Self.lines(fromBeats: doc0)
        var doc = settings ?? BoardDocument(bundle: "")
        doc.bundle = "motion/\(bundle.lastPathComponent)"
        doc.source = source
        doc.renderedHash = hash(bundle)
        doc.fps = doc0.fps
        doc.outputHeight = doc0.height
        doc.renderedHeight = doc0.height
        try p.setDocument(modeID, doc)
        try ProjectStore.save(p)
        return p
    }

    /// A Board project from a diagram: auto-directed into a new bundle, then rendered.
    @MainActor
    static func create(diagram d: Diagram, ref: DiagramRef?, lines: [ScriptLine], title: String? = nil,
                       settings: BoardDocument? = nil, progress: ((Double) -> Void)? = nil) async throws -> Project {
        var doc = settings ?? BoardDocument(bundle: "")
        doc.source = ref
        let (scene, _, _) = scene(diagram: d, lines: lines, document: doc)
        let name = ProjectStore.slug(title ?? (d.title.isEmpty ? "board" : d.title))
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("booth-motion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let bundle = tmpDir.appendingPathComponent("\(name).boothmotion")
        _ = try MotionDocument.create(at: bundle, scene: scene)
        try saveDiagram(d, in: bundle)
        return try await create(bundle: bundle, title: title ?? d.title, lines: lines, source: ref, settings: doc, progress: progress)
    }

    /// Keep the diagram next to the scene, so the bundle can be re-directed later.
    static func saveDiagram(_ d: Diagram, in bundle: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try enc.encode(d).write(to: bundle.appendingPathComponent("assets/diagram.json"), options: .atomic)
    }

    static func diagram(in bundle: URL) -> Diagram? {
        (try? Data(contentsOf: bundle.appendingPathComponent("assets/diagram.json"))).flatMap { try? JSONDecoder().decode(Diagram.self, from: $0) }
    }

    /// Re-direct a diagram-made bundle for the project's current lines: replaces animations, camera, beats and
    /// canvas; elements the user edited keep their edits (by id).
    static func redirect(_ p: Project) throws {
        guard let doc = document(p), let url = bundleURL(p), let d = diagram(in: url) else {
            throw VideoError.readFailed("This motion document wasn't made from a diagram, so there's nothing to re-direct")
        }
        var m = try MotionDocument.load(url)
        let (fresh, _, _) = scene(diagram: d, lines: p.lines, document: doc)
        let edited = Dictionary(m.elements.compactMap { e in (e["id"] as? String).map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
        var els = fresh["elements"] as? [[String: Any]] ?? []
        for i in els.indices { if let id = els[i]["id"] as? String, let old = edited[id] { els[i] = old } }
        m.scene["elements"] = els
        for k in ["animations", "camera", "beats", "canvas"] { m.scene[k] = fresh[k] }
        try m.save()
    }

    /// Re-read the diagram from go-draw (or its file) into the bundle, then re-direct.
    static func refreshDiagram(_ p: Project) async throws {
        guard let doc = document(p), let src = doc.source, let url = bundleURL(p) else { return }
        let ref = src.kind == "godraw" ? (src.id ?? "") : (src.path ?? "")
        let client = src.base.flatMap(URL.init(string:)).map { GoDrawClient(base: $0, token: GoDrawClient.shared.token) } ?? .shared
        let (d, _) = try await loadDiagram(ref, client: client)
        try saveDiagram(d, in: url)
        try redirect(p)
    }

    /// Render the picture again if the scene changed, and fit the timeline to the scene's length (unless the
    /// project keeps its own video).
    @MainActor
    static func renderIfNeeded(_ p: inout Project, progress: ((Double) -> Void)? = nil) async throws {
        guard var doc = document(p), let url = bundleURL(p), isStale(p) else { return }
        let m = try MotionDocument.load(url)
        let out = renderURL(p)
        let tmp = out.deletingLastPathComponent().appendingPathComponent("render-new.mp4")
        // at the chosen output height (the player draws vectors, so 4K is sharp, not a blow-up of 1080p)
        let h = doc.outputHeight.rounded()
        var w = (m.width * h / max(1, m.height)).rounded()
        if Int(w) % 2 != 0 { w += 1 }
        try await MotionRender.movie(bundle: url, to: tmp, size: CGSize(width: w, height: h), progress: progress)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.moveItem(at: tmp, to: out)
        if doc.keepVideo != true {
            p.videoPath = out.path
            p.videoDuration = m.duration
        }
        doc.renderedHash = hash(url)
        doc.renderedHeight = h
        try p.setDocument(modeID, doc)
    }

    /// Set the picture's height (1080, 1440, 2160 for 4K); the next render makes it at that size.
    static func setOutputHeight(_ p: inout Project, _ h: Double) throws {
        guard var doc = document(p) else { throw ProjectError.notFound("\(p.id) has no motion document") }
        doc.outputHeight = max(360, min(2160, h.rounded()))
        try p.setDocument(modeID, doc)
    }

    /// Attach a motion document to an existing project (a copy goes into `motion/`). The project keeps its video,
    /// lines and takes; Board edits and exports the motion render under the project's voice.
    static func attach(_ src: URL, to p: inout Project) throws {
        _ = try MotionDocument.load(src)
        let bundle = try MotionDocument.copy(src, into: p.dir.appendingPathComponent("motion"))
        var doc = document(p) ?? BoardDocument(bundle: "")
        doc.bundle = "motion/\(bundle.lastPathComponent)"
        doc.keepVideo = !p.videoPath.isEmpty && p.videoPath != renderURL(p).path
        doc.renderedHash = nil
        let m = try MotionDocument.load(bundle)
        doc.fps = m.fps
        // a re-attach keeps the resolution the project was set to (4K stays 4K)
        if document(p) == nil { doc.outputHeight = m.height }
        try p.setDocument(modeID, doc)
    }

    /// Make the motion render the project's picture (it stops keeping its own video) and, with `lines`, take the
    /// scene's beats as the lines to read: text from each beat's `vo`, windows from its start and finish. A line that
    /// differs from the .md stays an unsaved edit (its `original` is the .md's) until it's written back.
    static func adopt(_ p: inout Project, picture: Bool, lines: Bool) throws {
        guard var doc = document(p), let b = bundleURL(p) else { throw ProjectError.notFound("\(p.id) has no motion document") }
        let m = try MotionDocument.load(b)
        if picture {
            doc.keepVideo = false
            try p.setDocument(modeID, doc)
            if FileManager.default.fileExists(atPath: renderURL(p).path), !isStale(p) {
                p.videoDuration = m.duration
                p.videoPath = renderURL(p).path
            }
        }
        if lines {
            let old = Dictionary(p.lines.map { ($0.n, $0) }, uniquingKeysWith: { a, _ in a })
            let beats = m.beats.enumerated().compactMap { i, bt -> ScriptLine? in
                guard let vo = bt["vo"] as? String, !vo.isEmpty, let s = MotionDocument.num(bt["start"]), let f = MotionDocument.num(bt["finish"]) else { return nil }
                let n = bt["line"] as? Int ?? i + 1
                return ScriptLine(n: n, start: s, finish: f, onScreen: "", text: vo, original: old[n]?.original ?? vo)
            }
            guard !beats.isEmpty else { throw ProjectError.notFound("the scene's beats have no vo text") }
            p.lines = beats
            p.structureEdited = true
        }
    }

    /// What Board exports: the project with the motion render as its picture (the same project when the render
    /// already is the picture).
    static func pictureProject(_ p: Project) -> Project {
        guard document(p)?.keepVideo == true, let b = bundleURL(p), let m = try? MotionDocument.load(b) else { return p }
        var q = p
        q.videoDuration = m.duration
        q.videoPath = renderURL(p).path
        return q
    }
}
