import AppKit
import SwiftUI
import WebKit

// Board's canvas: the player scaled to fit, with selection, hover, handles (resize on the edges and corners,
// rotate above), the camera's frame in the free view, text edited in place, and the keyboard.

struct BoardToolbar: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        // Full labels when there's room, icons (with the same help) when the window is narrow, so the toolbar never
        // pushes the window wider than the screen and the sidebar off its left edge.
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder private func item(_ title: String, _ icon: String, compact: Bool) -> some View {
        if compact { Image(systemName: icon) } else { Label(title, systemImage: icon) }
    }

    private func bar(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            Button { model.showLibrary = true } label: { item("Add", "plus.rectangle.on.rectangle", compact: compact) }
                .help("Library: text, shapes, code, math, graphs, sprites from the scene and go-draw (⇧⌘L)")
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Menu {
                Button("Text") { model.addText() }
                Button("Rectangle") { model.addShape("rect") }
                Button("Ellipse") { model.addShape("ellipse") }
                Button("Line") { model.addLine(arrow: false) }
                Button("Arrow") { model.addLine(arrow: true) }
                Divider()
                Button("Code") { model.addCode() }
                Button("Math (TeX)") { model.addMath() }
                Button("Axes and Graph") { model.addGraph() }
                Divider()
                Button("New Sprite in go-draw…") { Task { await model.newSpriteInGoDraw() } }
            } label: { item("Quick Add", "bolt", compact: compact) }
            .help("Quick Add")
            .fixedSize()
            Button { Task { await model.importAndRefresh() } } label: { item(compact ? "go-draw" : "Import/Refresh from go-draw", "arrow.triangle.2.circlepath", compact: compact) }
                .help(model.pendingSprites.isEmpty ? "Re-export sprites whose go-draw drawing changed" : "Bring in \(model.pendingSprites.count) new drawing(s) and re-export changed sprites")
                .onAppear { Task { await model.loadDrawings() } }
            Divider().frame(height: 18)
            Group {
                Button { model.duplicate() } label: { Image(systemName: "plus.square.on.square") }.help("Duplicate (⌘D)")
                Button { model.group() } label: { Image(systemName: "square.on.square.squareshape.controlhandles") }.help("Group (⌘G)")
                Button { model.deleteSelection() } label: { Image(systemName: "trash") }.help("Delete (⌫)")
                Button { model.showSaveToKit = true } label: { Image(systemName: "tray.and.arrow.down") }.help("Save to Kit: keep the selection as a component for other films")
            }
            .disabled(model.selection == nil)
            if let url = model.project.flatMap(BoardProject.document)?.source?.editURL {
                Button { NSWorkspace.shared.open(url) } label: { item("Open in go-draw", "pencil.and.outline", compact: compact) }.help("Open in go-draw")
            }
            Spacer(minLength: 0)
            if let r = model.rendering {
                ProgressView(value: r).frame(width: compact ? 60 : 120)
                if !compact { Text("Rendering").font(.caption).foregroundStyle(.secondary) }
            } else if model.stale {
                Button { Task { _ = await model.renderPicture() } } label: { item("Render Picture", "film", compact: compact) }
                    .help("Booth, Cutting Room and export use the rendered picture; it's out of date after edits")
            }
            Menu {
                Picker("Resolution", selection: Binding(get: { model.outputHeight }, set: { model.setResolution($0) })) {
                    Text("1080p").tag(1080.0); Text("1440p").tag(1440.0); Text("4K").tag(2160.0)
                }
                .pickerStyle(.inline)
            } label: { item(model.outputHeight >= 2160 ? "4K" : "\(Int(model.outputHeight))p", "rectangle.expand.vertical", compact: compact) }
            .help("Picture resolution: the film renders at this size (4K is drawn at 4K, not enlarged), and exports keep it")
            .fixedSize()
            Button { model.showMusic = true } label: { item("Music", "music.note", compact: compact) }
                .help("Background music: make some, use your own, search free music, or loop a section of a YouTube video")
            Button { model.voiceInBooth() } label: { item("Voice it in Booth", "mic", compact: compact) }.help("Voice it in Booth")
            ExportButton(make: { model.exportModel() }, title: compact ? "" : "Export…").help("Export…")
        }
        .lineLimit(1)
    }
}

/// Handle positions on a box (unit coordinates).
enum BoardHandle: CaseIterable {
    case tl, t, tr, r, br, b, bl, l
    var unit: CGPoint {
        switch self {
        case .tl: CGPoint(x: 0, y: 0)
        case .t: CGPoint(x: 0.5, y: 0)
        case .tr: CGPoint(x: 1, y: 0)
        case .r: CGPoint(x: 1, y: 0.5)
        case .br: CGPoint(x: 1, y: 1)
        case .b: CGPoint(x: 0.5, y: 1)
        case .bl: CGPoint(x: 0, y: 1)
        case .l: CGPoint(x: 0, y: 0.5)
        }
    }
    var corner: Bool { [.tl, .tr, .br, .bl].contains(self) }

    /// `r` with this handle dragged by `d` (corners keep the aspect when `keep`).
    func apply(_ r: CGRect, _ d: CGSize, keep: Bool) -> CGRect {
        var x0 = r.minX, y0 = r.minY, x1 = r.maxX, y1 = r.maxY
        let u = unit
        if u.x == 0 { x0 = min(x1 - 4, x0 + d.width) } else if u.x == 1 { x1 = max(x0 + 4, x1 + d.width) }
        if u.y == 0 { y0 = min(y1 - 4, y0 + d.height) } else if u.y == 1 { y1 = max(y0 + 4, y1 + d.height) }
        var out = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        if keep, corner, r.width > 0, r.height > 0 {
            let k = max(out.width / r.width, out.height / r.height)
            let w = r.width * k, h = r.height * k
            out = CGRect(x: u.x == 0 ? r.maxX - w : r.minX, y: u.y == 0 ? r.maxY - h : r.minY, width: w, height: h)
        }
        return out
    }
}

/// What a drag on the canvas is doing.
struct CanvasDrag {
    enum Mode: Equatable { case none, pending, move, resize(BoardHandle), rotate, camMove, camResize(BoardHandle), nothing }
    var mode = Mode.none
    var translation = CGSize.zero
    /// Where the move started counting (a press that selects first starts moving partway into the drag).
    var origin = CGSize.zero
    var location = CGPoint.zero
    var unitsPerPixel: Double?
    var lastPreview = Date.distantPast
}

/// The player, scaled to fit, with selection, handles and the camera frame on top.
struct BoardCanvas: View {
    @ObservedObject var model: BoardEditorModel
    @StateObject private var drag = LocalState(CanvasDrag())

    private func layout(_ size: CGSize) -> (scale: Double, origin: CGPoint) {
        let c = model.canvas
        let s = min(size.width / c.width, size.height / c.height)
        return (s, CGPoint(x: (size.width - c.width * s) / 2, y: (size.height - c.height * s) / 2))
    }

    /// The scene camera's frame in canvas pixels, seen through the free view.
    private var cameraFrame: CGRect? {
        guard model.freeView, let v = model.view, let c = model.camera, let vz = v["zoom"], let z = c["zoom"], z > 0 else { return nil }
        let W = model.canvas.width, H = model.canvas.height
        let cx = ((c["cx"] ?? 0) - (v["cx"] ?? 0)) * vz + W / 2, cy = ((c["cy"] ?? 0) - (v["cy"] ?? 0)) * vz + H / 2
        let w = W / z * vz, h = H / z * vz
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    private func toView(_ r: CGRect, _ s: Double, _ o: CGPoint) -> CGRect {
        CGRect(x: o.x + r.minX * s, y: o.y + r.minY * s, width: r.width * s, height: r.height * s)
    }

    private var single: Bool { model.selection != nil && model.multi.isEmpty && !(model.selection.map(model.locked) ?? true) }

    var body: some View {
        GeometryReader { g in
            let (s, o) = layout(g.size)
            ZStack(alignment: .topLeading) {
                Color.black
                BoardKeys(focus: model.keyFocus, onKey: handleKey, onCommand: command).frame(width: 1, height: 1)
                if let p = model.player {
                    PlayerView(webView: p.webView)
                } else if let e = model.error {
                    Text(e).foregroundStyle(.red).padding()
                } else {
                    ProgressView()
                }
                overlays(s, o)
                if let id = model.editingText {
                    InPlaceTextEditor(model: model, id: id, rect: model.selection == id ? model.selectionRect.map { toView($0, s, o) } : nil, scale: s)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case let .active(p): if drag.value.mode == .none { model.hoverAt(CGPoint(x: (p.x - o.x) / s, y: (p.y - o.y) / s)) }
                case .ended: model.hoverAt(nil)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in changed(v, s, o) }
                    .onEnded { v in ended(v, s, o) }
            )
        }
    }

    @ViewBuilder
    private func overlays(_ s: Double, _ o: CGPoint) -> some View {
        let d = drag.value
        let moving = d.mode == .move ? CGSize(width: d.translation.width - d.origin.width, height: d.translation.height - d.origin.height) : .zero
        if let h = model.hover, h != model.selection, !model.multi.contains(h), let r = model.hoverRect, d.mode == .none {
            let vr = toView(r, s, o)
            Rectangle().strokeBorder(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .frame(width: max(4, vr.width), height: max(4, vr.height)).offset(x: vr.minX, y: vr.minY).allowsHitTesting(false)
        }
        ForEach(Array(model.extraRects.keys.sorted()), id: \.self) { id in
            if let r = model.extraRects[id] {
                let vr = toView(r, s, o)
                Rectangle().strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1.5)
                    .frame(width: max(6, vr.width), height: max(6, vr.height)).offset(x: vr.minX + moving.width, y: vr.minY + moving.height).allowsHitTesting(false)
            }
        }
        if let cam = cameraFrame {
            let vr = toView(cam, s, o)
            let live = liveCamera(vr)
            ZStack(alignment: .topLeading) {
                Rectangle().strokeBorder(Color.orange, lineWidth: 2)
                Text("Camera" + (model.editShotID.map { " · \($0)" } ?? "")).font(.caption2.weight(.semibold)).foregroundStyle(.black)
                    .padding(.horizontal, 4).background(Color.orange)
            }
            .frame(width: live.width, height: live.height)
            .rotationEffect(.degrees(-(model.camera?["roll"] ?? 0)))
            .offset(x: live.minX, y: live.minY).allowsHitTesting(false)
            ForEach(BoardHandle.allCases.filter(\.corner), id: \.self) { h in
                handleDot(Color.orange).offset(x: live.minX + live.width * h.unit.x - 5, y: live.minY + live.height * h.unit.y - 5)
            }
        }
        if let r = model.selectionRect {
            let vr = live(toView(r, s, o), moving)
            Rectangle()
                .strokeBorder(model.selection.map(model.locked) == true ? Color.gray : Color.accentColor, lineWidth: 2)
                .background(Color.accentColor.opacity(0.06))
                .frame(width: max(8, vr.width), height: max(8, vr.height))
                .rotationEffect(.degrees(d.mode == .rotate ? rotationDelta(vr) : 0))
                .offset(x: vr.minX, y: vr.minY)
                .allowsHitTesting(false)
            if single, model.editingText == nil {
                ForEach(BoardHandle.allCases, id: \.self) { h in
                    handleDot(Color.accentColor).offset(x: vr.minX + vr.width * h.unit.x - 5, y: vr.minY + vr.height * h.unit.y - 5)
                }
                Path { p in p.move(to: CGPoint(x: vr.midX, y: vr.minY)); p.addLine(to: CGPoint(x: vr.midX, y: vr.minY - 22)) }
                    .stroke(Color.accentColor, lineWidth: 1).allowsHitTesting(false)
                Circle().fill(Color.white).overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                    .frame(width: 11, height: 11).offset(x: vr.midX - 5.5, y: vr.minY - 27.5).allowsHitTesting(false)
            }
        }
        if model.autoKey {
            HStack(spacing: 5) { Circle().fill(Color.red).frame(width: 9, height: 9); Text("Auto-key").font(.caption.weight(.semibold)) }
                .padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.6)).foregroundStyle(.white).clipShape(Capsule())
                .offset(x: o.x + 8, y: o.y + 8).allowsHitTesting(false)
        }
    }

    private func handleDot(_ c: Color) -> some View {
        Rectangle().fill(Color.white).overlay(Rectangle().strokeBorder(c, lineWidth: 1.5)).frame(width: 10, height: 10).allowsHitTesting(false)
    }

    /// The selection's view rect while a move or resize is in progress.
    private func live(_ vr: CGRect, _ moving: CGSize) -> CGRect {
        let d = drag.value
        if case let .resize(h) = d.mode { return h.apply(vr, d.translation, keep: !NSEvent.modifierFlags.contains(.shift) && keepsAspect) }
        return vr.offsetBy(dx: moving.width, dy: moving.height)
    }

    private func liveCamera(_ vr: CGRect) -> CGRect {
        let d = drag.value
        switch d.mode {
        case .camMove: return vr.offsetBy(dx: d.translation.width, dy: d.translation.height)
        case let .camResize(h): return h.apply(vr, d.translation, keep: true)
        default: return vr
        }
    }

    private var keepsAspect: Bool { ["sprite", "image"].contains(model.selectedElement?["type"] as? String ?? "") }

    private func rotationDelta(_ vr: CGRect) -> Double {
        let d = drag.value
        let c = CGPoint(x: vr.midX, y: vr.midY)
        let start = CGPoint(x: d.location.x - d.translation.width, y: d.location.y - d.translation.height)
        var deg = (atan2(d.location.y - c.y, d.location.x - c.x) - atan2(start.y - c.y, start.x - c.x)) * 180 / .pi
        if NSEvent.modifierFlags.contains(.shift) { deg = (deg / 15).rounded() * 15 }
        return deg
    }

    // MARK: Gestures

    private func changed(_ v: DragGesture.Value, _ s: Double, _ o: CGPoint) {
        guard model.editingText == nil else { return }
        var d = drag.value
        d.translation = v.translation
        d.location = v.location
        if d.mode == .none {
            d.mode = startMode(v.startLocation, s, o)
            if d.mode == .move { fetchUnits() }
        }
        if d.mode == .pending, hypot(v.translation.width, v.translation.height) > 3 {
            // Pressed on something not selected: select it, then move it from here on.
            d.mode = .nothing
            let p = CGPoint(x: (v.startLocation.x - o.x) / s, y: (v.startLocation.y - o.y) / s)
            Task {
                if let id = await model.hit(p) {
                    if !model.selectionIDs.contains(id) { await model.select(id, extend: NSEvent.modifierFlags.contains(.shift)) }
                    drag.value.mode = .move
                    drag.value.origin = drag.value.translation
                    fetchUnits()
                }
            }
        }
        if d.mode == .move, let k = d.unitsPerPixel, let id = model.selection, model.multi.isEmpty, !model.keys(id, "x"), !model.keys(id, "y"),
           Date().timeIntervalSince(d.lastPreview) > 1 / 30 {
            d.lastPreview = Date()
            let dx = (d.translation.width - d.origin.width) / s * k, dy = (d.translation.height - d.origin.height) / s * k
            let p = model.selectedProps
            model.preview(id, ["x": (MotionDocument.num(p["x"]) ?? 0) + dx, "y": (MotionDocument.num(p["y"]) ?? 0) + dy])
        }
        drag.value = d
    }

    private func fetchUnits() {
        guard let id = model.selection else { return }
        Task { drag.value.unitsPerPixel = await model.unitsPerPixel(id) }
    }

    private func startMode(_ p: CGPoint, _ s: Double, _ o: CGPoint) -> CanvasDrag.Mode {
        if let r = model.selectionRect, model.editingText == nil {
            let vr = toView(r, s, o)
            if single {
                if hypot(p.x - vr.midX, p.y - (vr.minY - 22)) < 9 { return .rotate }
                for h in BoardHandle.allCases where hypot(p.x - (vr.minX + vr.width * h.unit.x), p.y - (vr.minY + vr.height * h.unit.y)) < 8 { return .resize(h) }
            }
            if vr.insetBy(dx: -2, dy: -2).contains(p), !(model.selection.map(model.locked) ?? true) { return .move }
        }
        for (_, r) in model.extraRects where toView(r, s, o).contains(p) { return .move }
        if let cam = cameraFrame {
            let vr = toView(cam, s, o)
            for h in BoardHandle.allCases where h.corner && hypot(p.x - (vr.minX + vr.width * h.unit.x), p.y - (vr.minY + vr.height * h.unit.y)) < 9 { return .camResize(h) }
            if vr.insetBy(dx: -7, dy: -7).contains(p), !vr.insetBy(dx: 7, dy: 7).contains(p) { return .camMove }
        }
        return .pending
    }

    private func ended(_ v: DragGesture.Value, _ s: Double, _ o: CGPoint) {
        guard model.editingText == nil else { return }
        let d = drag.value
        drag.value = CanvasDrag()
        let shift = NSEvent.modifierFlags.contains(.shift)
        let dist = hypot(v.translation.width, v.translation.height)
        switch d.mode {
        case .move:
            let m = CGSize(width: (d.translation.width - d.origin.width) / s, height: (d.translation.height - d.origin.height) / s)
            if hypot(m.width, m.height) > 0.5 { Task { await model.move(by: m) } }
            else {
                if let id = model.selection, d.lastPreview != .distantPast { model.preview(id, [:]) }
                if dist < 3 { click(v, s, o, shift) }
            }
        case let .resize(h):
            guard let id = model.selection, let r = model.selectionRect, dist > 1 else { return }
            let vr = toView(r, s, o)
            let nr = h.apply(vr, d.translation, keep: !shift && keepsAspect)
            let r1 = CGRect(x: (nr.minX - o.x) / s, y: (nr.minY - o.y) / s, width: nr.width / s, height: nr.height / s)
            Task { await model.resize(id, from: r, to: r1, corner: h.corner) }
        case .rotate:
            guard let id = model.selection, let r = model.selectionRect, dist > 1 else { return }
            var dd = d
            dd.translation = v.translation
            drag.value = dd
            let deg = rotationDelta(toView(r, s, o))
            drag.value = CanvasDrag()
            model.rotate(id, by: (deg * 10).rounded() / 10)
        case .camMove, .camResize:
            guard dist > 1, let cam = cameraFrame, let vw = model.view, let vz = vw["zoom"], let z = model.camera?["zoom"] else { return }
            let vr = toView(cam, s, o)
            var dd = d
            dd.translation = v.translation
            drag.value = dd
            let nr = liveCamera(vr)
            drag.value = CanvasDrag()
            // view points → canvas pixels → world units through the free view
            let cxCanvas = (nr.midX - o.x) / s, cyCanvas = (nr.midY - o.y) / s
            let W = model.canvas.width, H = model.canvas.height
            let cx = (vw["cx"] ?? 0) + (cxCanvas - W / 2) / vz, cy = (vw["cy"] ?? 0) + (cyCanvas - H / 2) / vz
            let zoom = z * vr.width / max(nr.width, 1)
            model.setCameraFrame(cx: cx, cy: cy, zoom: zoom)
        case .pending, .none:
            if dist < 3 { click(v, s, o, shift) }
        case .nothing:
            break
        }
    }

    private func click(_ v: DragGesture.Value, _ s: Double, _ o: CGPoint, _ shift: Bool) {
        let p = CGPoint(x: (v.location.x - o.x) / s, y: (v.location.y - o.y) / s)
        Task { await model.click(canvasPoint: p, extend: shift) }
    }

    // MARK: Keys

    private func handleKey(_ e: NSEvent) -> Bool {
        let f = e.modifierFlags, cmd = f.contains(.command), shift = f.contains(.shift)
        let step: Double = shift ? 10 : 1
        switch e.keyCode {
        case 123: guard !cmd else { return false }; model.nudge(dx: -step, dy: 0); return true
        case 124: guard !cmd else { return false }; model.nudge(dx: step, dy: 0); return true
        case 125: guard !cmd else { return false }; model.nudge(dx: 0, dy: step); return true
        case 126: guard !cmd else { return false }; model.nudge(dx: 0, dy: -step); return true
        case 51, 117: model.deleteSelected(); return true
        case 53: Task { await model.deselectAll() }; return true
        case 36, 76:
            if let id = model.selection, ["text", "code", "math"].contains(model.selectedElement?["type"] as? String ?? "") { model.editingText = id; return true }
            return false
        default: break
        }
        let c = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if cmd {
            switch c {
            case "d": model.duplicate(); return true
            case "c": model.copySelection(); return true
            case "v": model.paste(); return true
            case "x": model.cutSelection(); return true
            case "g": if shift { model.ungroup() } else { model.group() }; return true
            case "]": model.order("front"); return true
            case "[": model.order("back"); return true
            default: return false
            }
        }
        switch c {
        case "]": model.order("forward"); return true
        case "[": model.order("backward"); return true
        case "k": model.keyAll(); return true
        default: return false
        }
    }

    private func command(_ c: String) {
        switch c {
        case "copy": model.copySelection()
        case "paste": model.paste()
        case "cut": model.cutSelection()
        case "delete": model.deleteSelected()
        default: break
        }
    }
}

/// Takes the canvas's keys while it has focus (a click on the canvas gives it focus; text fields keep theirs), and
/// answers the Edit menu's Copy, Cut, Paste and Delete.
struct BoardKeys: NSViewRepresentable {
    let focus: TimelineFocus
    let onKey: (NSEvent) -> Bool
    let onCommand: (String) -> Void

    final class V: NSView {
        var onKey: ((NSEvent) -> Bool)?
        var onCommand: ((String) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with e: NSEvent) { if onKey?(e) != true { super.keyDown(with: e) } }
        override func performKeyEquivalent(with e: NSEvent) -> Bool {
            guard window?.firstResponder === self, e.modifierFlags.contains(.command) else { return false }
            return onKey?(e) ?? false
        }
        @objc func copy(_ sender: Any?) { onCommand?("copy") }
        @objc func cut(_ sender: Any?) { onCommand?("cut") }
        @objc func paste(_ sender: Any?) { onCommand?("paste") }
        @objc func delete(_ sender: Any?) { onCommand?("delete") }
    }

    func makeNSView(context: Context) -> V {
        let v = V()
        v.onKey = onKey
        v.onCommand = onCommand
        focus.view = v
        return v
    }

    func updateNSView(_ v: V, context: Context) {
        v.onKey = onKey
        v.onCommand = onCommand
        focus.view = v
    }
}

/// Text, code or TeX typed over the element itself. Return applies (⌘Return for code; ⌥Return adds a line), Esc
/// cancels.
struct InPlaceTextEditor: View {
    @ObservedObject var model: BoardEditorModel
    let id: String
    let rect: CGRect?
    let scale: Double
    @StateObject private var text = LocalState("")

    var body: some View {
        let type = model.doc?.element(id)?["type"] as? String ?? "text"
        let zoom = model.doc?.element(id)?["layer"] as? String == "screen" ? 1 : (model.view?["zoom"] ?? model.camera?["zoom"] ?? 1)
        let size = max(11, min(48, (MotionDocument.num(model.doc?.props(id)["size"]) ?? 24) * scale * zoom))
        let r = rect ?? CGRect(x: 40, y: 40, width: 420, height: 120)
        VStack(alignment: .trailing, spacing: 4) {
            FocusedTextView(text: $text.value, fontSize: type == "text" ? size : min(size, 22), mono: type != "text", commitOnReturn: type != "code",
                            onCommit: { model.commitText(id, text.value) }, onCancel: { model.editingText = nil; model.keyFocus.focus() })
                .background(Color(nsColor: .textBackgroundColor).opacity(0.94))
                .overlay(Rectangle().strokeBorder(Color.accentColor, lineWidth: 2))
                .frame(width: max(240, r.width + 16), height: max(size * 1.6 + 16, r.height + 16))
            HStack {
                Text(type == "code" ? "⌘Return applies · Esc cancels" : "Return applies · ⌥Return new line · Esc cancels").font(.caption2).foregroundStyle(.white)
                    .padding(.horizontal, 4).background(.black.opacity(0.55))
                Button("Cancel") { model.editingText = nil; model.keyFocus.focus() }
                Button("Done") { model.commitText(id, text.value) }
            }
            .controlSize(.small)
        }
        .offset(x: r.minX - 8, y: r.minY - 8)
        .onAppear { text.value = model.textOf(id) }
    }
}

/// A plain text view that takes focus when it appears (with everything selected).
struct FocusedTextView: NSViewRepresentable {
    @Binding var text: String
    let fontSize: Double
    let mono: Bool
    let commitOnReturn: Bool
    let onCommit: () -> Void
    let onCancel: () -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: FocusedTextView
        init(_ p: FocusedTextView) { parent = p }
        func textDidChange(_ n: Notification) { if let tv = n.object as? NSTextView { parent.text = tv.string } }
        func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
            if sel == #selector(NSResponder.cancelOperation(_:)) { parent.onCancel(); return true }
            if sel == #selector(NSResponder.insertNewline(_:)) {
                let f = NSEvent.modifierFlags
                if f.contains(.command) || (parent.commitOnReturn && !f.contains(.option) && !f.contains(.shift)) { parent.text = tv.string; parent.onCommit(); return true }
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSTextView.scrollableTextView()
        sv.drawsBackground = false
        let tv = sv.documentView as! NSTextView
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.font = mono ? .monospacedSystemFont(ofSize: fontSize, weight: .regular) : .systemFont(ofSize: fontSize)
        tv.string = text
        tv.textContainerInset = NSSize(width: 4, height: 4)
        DispatchQueue.main.async {
            tv.window?.makeFirstResponder(tv)
            tv.selectAll(nil)
        }
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        context.coordinator.parent = self
        if let tv = sv.documentView as? NSTextView, tv.string != text, tv.window?.firstResponder !== tv { tv.string = text }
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
            PlayheadTime(now: model.now)
            Text("/ " + String(format: "%05.2f", model.duration)).font(.body.monospacedDigit()).foregroundStyle(.secondary)
            Divider().frame(height: 16)
            Toggle(isOn: Binding(get: { model.autoKey }, set: { model.autoKey = $0 })) {
                HStack(spacing: 4) {
                    Circle().fill(model.autoKey ? Color.red : Color.secondary.opacity(0.5)).frame(width: 9, height: 9)
                    Text("Auto-key")
                }
            }
            .toggleStyle(.button)
            .help("Moving, resizing or setting a prop at or after an element's first key writes a key at the playhead")
            Picker("", selection: Binding(get: { model.freeView }, set: { on in Task { await model.setFreeView(on) } })) {
                Text("Camera").tag(false)
                Text("Free View").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 170)
            .help("Free View shows the whole world with the camera's frame; drag the frame (or its corners) to set the shot")
            if model.freeView {
                Button("Refit") { Task { await model.setFreeView(true) } }.controlSize(.small)
            }
            Spacer()
            if let n = model.undoName { Text("Undo \(n)").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

/// The transport's time readout (follows the playhead without redrawing the rest of the editor).
struct PlayheadTime: View {
    @ObservedObject var now: BoardClock
    var body: some View {
        Text(String(format: "%05.2f", now.time)).font(.body.monospacedDigit()).frame(width: 56, alignment: .trailing)
    }
}
