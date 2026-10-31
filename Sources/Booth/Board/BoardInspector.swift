import AppKit
import SwiftUI

// Board's inspector: the selection (name, lock, hide, order; content; transform with keys; style; morph), its
// presets and keys with their easing, the camera (shots, the selected shot's framing, view and framing actions),
// the layers, and the scene.

struct BoardInspector: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let id = model.selection, let e = model.selectedElement {
                    if !model.multi.isEmpty {
                        HStack {
                            Text("\(model.selectionIDs.count) selected").font(.headline)
                            Spacer()
                            Button("Group") { model.group() }
                            Button("Deselect") { Task { await model.deselectAll() } }
                        }
                    }
                    ElementInspector(model: model, id: id, element: e).id(id)
                    KeysInspector(model: model, id: id)
                    AnimationInspector(model: model)
                } else {
                    Text("Click something in the picture to edit it, or add something from the library (⇧⌘L).").foregroundStyle(.secondary).font(.callout)
                }
                Divider()
                InspectorSection("Camera") { CameraInspector(model: model) }
                Divider()
                InspectorSection("Layers") { LayersList(model: model) }
                Divider()
                InspectorSection("Scene", open: false) { SceneInspector(model: model) }
            }
            .padding(12)
        }
    }
}

/// A titled section that folds.
struct InspectorSection<Content: View>: View {
    let title: String
    @StateObject private var open: LocalState<Bool>
    @ViewBuilder let content: () -> Content

    init(_ title: String, open: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        _open = StateObject(wrappedValue: LocalState(open))
        self.content = content
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open.value) {
            VStack(alignment: .leading, spacing: 6) { content() }.padding(.top, 4)
        } label: {
            Text(title).font(.headline)
        }
    }
}

/// An easing menu (empty: the preset's or key's default).
struct EasePicker: View {
    let ease: String?
    let set: (String) -> Void

    var body: some View {
        Menu(ease ?? "default") {
            Button("default") { set("") }
            Divider()
            ForEach(BoardEditorModel.eases, id: \.self) { e in Button(e) { set(e) } }
        }
        .menuStyle(.borderlessButton).fixedSize().font(.caption)
        .help("Easing")
    }
}

/// Name, lock, hide, order; the type's content; position, size, rotation, scale, opacity, z (keyable ones with a
/// key button); colours; morph.
struct ElementInspector: View {
    @ObservedObject var model: BoardEditorModel
    let id: String
    let element: [String: Any]
    @StateObject private var text = LocalState("")
    @StateObject private var next = LocalState("")
    @StateObject private var focus = LocalState("")
    @StateObject private var name = LocalState("")

    private var props: [String: Any] { element["props"] as? [String: Any] ?? [:] }
    private var type: String { element["type"] as? String ?? "" }

    private func number(_ key: String, _ label: String, step: Double = 1) -> some View {
        let keyable = MotionDocument.keyable.contains(key)
        let keyedNow = model.keyed(id, key, at: model.time)
        let hasKeys = !(model.doc?.keys(id, prop: key).isEmpty ?? true)
        let get = { model.value(id, key) ?? (keyable ? (model.doc?.baseValue(id, key) ?? 0) : 0) }
        return HStack {
            Text(label).frame(width: 64, alignment: .leading).foregroundStyle(hasKeys ? Color.orange : Color.primary)
            TextField(label, value: Binding(get: get, set: { model.set([key: $0], name: label) }), format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.roundedBorder)
            Stepper("", value: Binding(get: get, set: { model.set([key: $0], name: label) }), step: step).labelsHidden()
            if keyable {
                Button { model.toggleKey(key) } label: { Image(systemName: keyedNow ? "diamond.fill" : (hasKeys ? "diamond.bottomhalf.filled" : "diamond")) }
                    .buttonStyle(.plain).foregroundStyle(hasKeys ? Color.orange : Color.secondary)
                    .help(keyedNow ? "Remove the \(label) key at the playhead" : "Key \(label) at the playhead")
            } else {
                Image(systemName: "diamond").opacity(0)
            }
        }
    }

    private func field(_ key: String, _ label: String) -> some View {
        HStack {
            Text(label).frame(width: 64, alignment: .leading)
            TextField(label, text: Binding(get: { props[key] as? String ?? "" }, set: { model.set([key: $0], name: label) }))
                .textFieldStyle(.roundedBorder)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            InspectorSection("Content") { content }
            InspectorSection("Transform") {
                number("x", "X", step: 10)
                number("y", "Y", step: 10)
                if props["w"] != nil || type != "text" { number("w", "Width", step: 10) }
                if props["h"] != nil || ["shape", "sprite", "image"].contains(type) { number("h", "Height", step: 10) }
                number("rotation", "Rotation", step: 5)
                number("scale", "Scale", step: 0.05)
                number("opacity", "Opacity", step: 0.1)
                HStack {
                    number("z", "Z")
                }
                HStack(spacing: 6) {
                    Text("Arrange").frame(width: 64, alignment: .leading)
                    Button { model.order("back") } label: { Image(systemName: "square.3.layers.3d.bottom.filled") }.help("Send to back (⌘[)")
                    Button { model.order("backward") } label: { Image(systemName: "arrow.down.square") }.help("Send backward ([)")
                    Button { model.order("forward") } label: { Image(systemName: "arrow.up.square") }.help("Bring forward (])")
                    Button { model.order("front") } label: { Image(systemName: "square.3.layers.3d.top.filled") }.help("Bring to front (⌘])")
                }
                .buttonStyle(.borderless)
            }
            if ["shape", "path", "text", "math", "graph", "axes"].contains(type) {
                InspectorSection("Style") { style }
            }
            if let key = BoardEditorModel.morphable[type] { InspectorSection("Morph to Next", open: false) { morph(key) } }
        }
    }

    private var header: some View {
        let locked = model.doc?.isLocked(id) ?? false, hidden = model.doc?.isHidden(id) ?? false
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(id).font(.headline).lineLimit(1)
                Text(type).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { model.setHidden([id], !hidden) } label: { Image(systemName: hidden ? "eye.slash" : "eye") }.buttonStyle(.plain).help(hidden ? "Show" : "Hide")
                Button { model.setLocked([id], !locked) } label: { Image(systemName: locked ? "lock.fill" : "lock.open") }.buttonStyle(.plain).help(locked ? "Unlock" : "Lock")
                Button { Task { await model.deselectAll() } } label: { Image(systemName: "xmark.circle") }.buttonStyle(.plain).help("Deselect (Esc)")
            }
            HStack {
                TextField("Name", text: $name.value).textFieldStyle(.roundedBorder)
                    .onAppear { name.value = element["name"] as? String ?? "" }
                    .onSubmit { model.edit([["op": "set", "id": id, "props": [String: Any](), "name": name.value.isEmpty ? NSNull() : name.value]], name: "Rename") }
                if let par = element["parent"] as? String {
                    Button("in \(par)") { Task { await model.select(par) } }.controlSize(.small).help("Select the group it's in")
                }
                if type == "group" { Button("Ungroup") { model.ungroup() }.controlSize(.small) }
            }
            HStack {
                Text(element["layer"] as? String == "screen" ? "On screen (the camera doesn't move it)" : "In the world (the camera films it)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if element["parent"] == nil {
                    Button(element["layer"] as? String == "screen" ? "Put in World" : "Put on Screen") {
                        model.edit([["op": "set", "id": id, "props": [String: Any](), "layer": element["layer"] as? String == "screen" ? NSNull() : "screen"]], name: "Layer")
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch type {
        case "text":
            TextEditor(text: $text.value).font(.body).frame(height: 70).border(Color.secondary.opacity(0.3))
                .onAppear { text.value = model.textOf(id) }
            HStack {
                Button("Apply Text") { model.set(["text": text.value], name: "Text") }
                Button("Edit on Canvas") { model.editingText = id }.help("Or double-click the text (Return with it selected)")
            }
            number("size", "Size")
        case "code":
            TextEditor(text: $text.value).font(.system(.body, design: .monospaced)).frame(height: 120).border(Color.secondary.opacity(0.3))
                .onAppear { text.value = props["code"] as? String ?? "" }
            Button("Apply Code") { model.set(["code": text.value], name: "Code") }
            field("lang", "Language")
            number("size", "Size")
            field("theme", "Theme")
            HStack {
                Text("Focus").frame(width: 64, alignment: .leading)
                TextField("lines, e.g. 2-3 (empty clears)", text: $focus.value).textFieldStyle(.roundedBorder)
                Button("At Playhead") { model.focusLines(focus.value) }
            }
        case "math":
            TextField("TeX", text: $text.value).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                .onAppear { text.value = props["tex"] as? String ?? "" }
            Button("Apply TeX") { model.set(["tex": text.value], name: "TeX") }
            number("size", "Size")
        case "graph":
            TextField("f(x)", text: $text.value).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                .onAppear { text.value = props["fn"] as? String ?? "" }
            Button("Apply f(x)") { model.set(["fn": text.value], name: "Function") }
            number("dotT", "Dot", step: 0.05)
        case "sprite":
            Text("Asset: \(props["asset"] as? String ?? "")").font(.caption).foregroundStyle(.secondary)
            Button("Replace from Library…") { model.showLibrary = true }.controlSize(.small)
        case "path", "axes":
            number("draw", "Drawn", step: 0.1)
        default:
            Text("No content to edit for a \(type).").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var style: some View {
        switch type {
        case "text", "math": field("color", "Colour")
        case "shape": field("fill", "Fill"); field("stroke", "Stroke"); number("strokeWidth", "Stroke W"); number("radius", "Radius")
        case "path": field("stroke", "Stroke"); field("fill", "Fill"); number("strokeWidth", "Stroke W")
        case "graph", "axes": field("stroke", "Stroke")
        default: EmptyView()
        }
    }

    private func morph(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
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

/// The selection's keys by prop: time, value and easing, with the selected one (from the timeline) first.
struct KeysInspector: View {
    @ObservedObject var model: BoardEditorModel
    let id: String

    var body: some View {
        let keys = model.doc?.keys(id) ?? []
        if !keys.isEmpty {
            InspectorSection("Keys") {
                if let k = model.selectedKey, k.id == id { selectedKey(k) }
                HStack {
                    Button("Key All at Playhead") { model.keyAll() }.controlSize(.small).help("K")
                    Spacer()
                    Text("\(keys.count) keys").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(Set(keys.map(\.prop)).sorted()), id: \.self) { p in
                    let ks = keys.filter { $0.prop == p }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p).font(.caption.weight(.semibold))
                        ForEach(Array(ks.prefix(24).enumerated()), id: \.offset) { _, k in
                            let ref = BoardEditorModel.KeyRef(id: id, prop: p, t: k.t)
                            HStack(spacing: 6) {
                                Button(String(format: "%.2f s", k.t)) {
                                    model.selectedKey = ref
                                    Task { await model.seek(k.t) }
                                }
                                .buttonStyle(.plain).font(.caption.monospacedDigit())
                                .foregroundStyle(model.selectedKey == ref ? Color.accentColor : .primary)
                                Text(k.value.map { String(format: "%.2f", $0) } ?? "–").font(.caption.monospacedDigit()).frame(width: 64, alignment: .trailing)
                                EasePicker(ease: k.ease) { model.setKeyEase(ref, $0) }
                                Spacer()
                                Button { model.edit([["op": "unkey", "id": id, "prop": p, "t": k.t]], name: "Delete Key") } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.plain)
                            }
                        }
                        if ks.count > 24 { Text("… \(ks.count - 24) more").font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    private func selectedKey(_ k: BoardEditorModel.KeyRef) -> some View {
        let v = k.prop.flatMap { p in model.doc?.keys(id, prop: p).first { abs($0.t - k.t) < 0.005 } }
        return VStack(alignment: .leading, spacing: 4) {
            Text("Selected key\(k.prop.map { ": \($0)" } ?? " (all props at this time)")").font(.caption.weight(.semibold))
            HStack {
                Text("At").frame(width: 40, alignment: .leading)
                TextField("t", value: Binding(get: { k.t }, set: { model.moveKey(k, to: $0) }), format: .number.precision(.fractionLength(0...2)))
                    .textFieldStyle(.roundedBorder).frame(width: 70)
                if k.prop != nil {
                    Text("Value")
                    TextField("v", value: Binding(get: { v?.value ?? 0 }, set: { model.setKeyValue(k, $0) }), format: .number.precision(.fractionLength(0...2)))
                        .textFieldStyle(.roundedBorder).frame(width: 80)
                }
                EasePicker(ease: v?.ease) { model.setKeyEase(k, $0) }
            }
        }
        .padding(6).background(Color.accentColor.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Presets on the selection: start, length, easing; add one at the playhead.
struct AnimationInspector: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        InspectorSection("Animation") {
            HStack {
                Menu("Add at Playhead") {
                    ForEach(BoardEditorModel.presets, id: \.self) { p in Button(p) { model.addPreset(p) } }
                }
                .fixedSize()
                Spacer()
            }
            ForEach(Array(model.selectedAnimations.filter { $0["preset"] != nil }.enumerated()), id: \.offset) { _, a in
                let aid = a["id"] as? String ?? ""
                HStack(spacing: 6) {
                    Text(a["preset"] as? String ?? "").lineLimit(1).frame(width: 82, alignment: .leading)
                        .foregroundStyle(model.selectedAnim == aid ? Color.accentColor : .primary)
                        .onTapGesture { model.selectedAnim = aid; Task { await model.seek(MotionDocument.num(a["start"]) ?? 0) } }
                    TextField("at", value: Binding(get: { MotionDocument.num(a["start"]) ?? 0 }, set: { model.updateAnimation(aid, start: $0) }),
                              format: .number.precision(.fractionLength(0...2))).frame(width: 50).help("Start (s)")
                    TextField("for", value: Binding(get: { MotionDocument.num(a["duration"]) ?? 0.6 }, set: { model.updateAnimation(aid, duration: $0) }),
                              format: .number.precision(.fractionLength(0...2))).frame(width: 44).help("Length (s)")
                    EasePicker(ease: a["ease"] as? String) { model.updateAnimation(aid, ease: $0) }
                    Spacer()
                    Button { model.removeAnimation(aid) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                }
                .font(.callout)
            }
        }
    }
}

/// Shots (click one to edit its framing), view and framing actions.
struct CameraInspector: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu("Add Shot") {
                    ForEach(BoardEditorModel.moves, id: \.self) { m in Button(m) { model.addShot(move: m) } }
                }
                .fixedSize().help("At the playhead, framing the selection (or everything)")
                Toggle("Free View", isOn: Binding(get: { model.freeView }, set: { on in Task { await model.setFreeView(on) } })).toggleStyle(.checkbox)
                    .help("See the whole world with the camera's frame; drag the frame to set the shot")
            }
            HStack {
                Button("Set Shot to Current View") { model.setShotToCurrentView() }.controlSize(.small)
                    .help("The shot's target becomes the camera as it is at the playhead")
                Button("Frame Selection") { model.frameSelection() }.controlSize(.small).disabled(model.selection == nil)
                    .help("The shot frames the selected elements")
            }
            if let c = model.camera {
                Text(String(format: "Camera now: %.0f, %.0f × %.2f%@", c["cx"] ?? 0, c["cy"] ?? 0, c["zoom"] ?? 1, (c["roll"] ?? 0) != 0 ? String(format: " · roll %.1f°", c["roll"] ?? 0) : ""))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            ForEach(Array((model.doc?.shots ?? []).enumerated()), id: \.offset) { _, s in
                let id = s["id"] as? String ?? ""
                let selected = model.selectedShot == id
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Button {
                            Task { await model.selectShot(selected ? nil : id) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: selected ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .bold))
                                Text(String(format: "%.2f", MotionDocument.num(s["start"]) ?? 0)).font(.callout.monospacedDigit())
                                Text(s["move"] as? String ?? "").font(.callout)
                            }
                        }
                        .buttonStyle(.plain).foregroundStyle(selected ? Color.accentColor : .primary)
                        Spacer()
                        Text(s["frame"] != nil ? "frames" : "target").font(.caption2).foregroundStyle(.secondary)
                        Button { model.removeShot(id) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                    }
                    if selected { ShotEditor(model: model, id: id, shot: s) }
                }
            }
        }
    }
}

struct ShotEditor: View {
    @ObservedObject var model: BoardEditorModel
    let id: String
    let shot: [String: Any]

    private func num(_ key: String, _ label: String, _ get: @escaping () -> Double, _ set: @escaping (Double) -> Void, step: Double) -> some View {
        HStack {
            Text(label).frame(width: 64, alignment: .leading)
            TextField(label, value: Binding(get: get, set: set), format: .number.precision(.fractionLength(0...3))).textFieldStyle(.roundedBorder)
            Stepper("", value: Binding(get: get, set: set), step: step).labelsHidden()
        }
    }

    private func target(_ k: String, _ label: String, step: Double, fallback: Double) -> some View {
        let to = shot["to"] as? [String: Any] ?? [:]
        return num(k, label, { MotionDocument.num(to[k]) ?? model.camera?[k] ?? fallback }, { v in model.updateShot(id, ["to": [k: v]], name: "Shot \(label)") }, step: step)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            num("start", "Start", { MotionDocument.num(shot["start"]) ?? 0 }, { model.updateShot(id, ["start": MotionDocument.r2(max(0, $0))], name: "Shot Timing") }, step: 0.1)
            num("duration", "Length", { MotionDocument.num(shot["duration"]) ?? 1 }, { model.updateShot(id, ["duration": MotionDocument.r2(max(0, $0))], name: "Shot Timing") }, step: 0.1)
            HStack {
                Text("Move").frame(width: 64, alignment: .leading)
                Picker("", selection: Binding(get: { shot["move"] as? String ?? "ease" }, set: { model.updateShot(id, ["move": $0]) })) {
                    ForEach(BoardEditorModel.moves, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                EasePicker(ease: shot["ease"] as? String) { e in model.updateShot(id, ["ease": e.isEmpty ? NSNull() : e], name: "Shot Easing") }
            }
            if let f = shot["frame"] as? [String: Any] {
                Text("Frames \(((f["ids"] as? [String]) ?? []).prefix(6).joined(separator: ", "))\(((f["ids"] as? [String])?.count ?? 0) > 6 ? "…" : "") · padding \(Int(MotionDocument.num(f["padding"]) ?? 0))")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Use a Fixed Target") { model.setShotToCurrentView() }.controlSize(.small)
                        .help("Replace the framing with the camera as it is now (the playhead is at the end of this shot's move)")
                    Button("Frame Selection") { model.frameSelection() }.controlSize(.small).disabled(model.selection == nil)
                }
            }
            target("cx", "Centre X", step: 10, fallback: 0)
            target("cy", "Centre Y", step: 10, fallback: 0)
            target("zoom", "Zoom", step: 0.05, fallback: 1)
            target("roll", "Rotation", step: 1, fallback: 0)
            target("tiltX", "Tilt X", step: 1, fallback: 0)
            target("tiltY", "Tilt Y", step: 1, fallback: 0)
        }
        .padding(6).background(Color.purple.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Top-level elements front to back, on screen and in the world: show/hide, lock, order, select.
struct LayersList: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        let els = model.doc?.elements ?? []
        let order = Dictionary(uniqueKeysWithValues: els.enumerated().compactMap { i, e in (e["id"] as? String).map { ($0, i) } })
        func z(_ e: [String: Any]) -> Double { MotionDocument.num((e["props"] as? [String: Any])?["z"]) ?? 0 }
        func sorted(_ list: [[String: Any]]) -> [[String: Any]] {
            list.sorted { (z($0), order[$0["id"] as? String ?? ""] ?? 0) > (z($1), order[$1["id"] as? String ?? ""] ?? 0) }
        }
        let top = els.filter { $0["parent"] == nil }
        let screen = sorted(top.filter { $0["layer"] as? String == "screen" }), world = sorted(top.filter { $0["layer"] as? String != "screen" })
        return VStack(alignment: .leading, spacing: 2) {
            if !screen.isEmpty {
                Text("On screen").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(screen.prefix(150).enumerated()), id: \.offset) { _, e in layerRow(e, depth: 0, els: els) }
            }
            Text("World").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
            ForEach(Array(world.prefix(300).enumerated()), id: \.offset) { _, e in layerRow(e, depth: 0, els: els) }
            if world.count > 300 { Text("… \(world.count - 300) more").font(.caption2).foregroundStyle(.secondary) }
        }
    }

    private func layerRow(_ e: [String: Any], depth: Int, els: [[String: Any]]) -> AnyView {
        let id = e["id"] as? String ?? ""
        let kids = els.filter { $0["parent"] as? String == id }
        let open = model.expanded.contains("layers:" + id)
        let hidden = model.doc?.isHidden(id) ?? false, locked = model.doc?.isLocked(id) ?? false
        let selected = model.selectionIDs.contains(id)
        return AnyView(VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button {
                    if open { model.expanded.remove("layers:" + id) } else { model.expanded.insert("layers:" + id) }
                } label: { Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .bold)).frame(width: 10) }
                    .buttonStyle(.plain).opacity(kids.isEmpty ? 0 : 1).disabled(kids.isEmpty)
                Button { model.setHidden([id], !hidden) } label: { Image(systemName: hidden ? "eye.slash" : "eye") }.buttonStyle(.plain)
                    .foregroundStyle(hidden ? .primary : .secondary)
                Button { model.setLocked([id], !locked) } label: { Image(systemName: locked ? "lock.fill" : "lock.open") }.buttonStyle(.plain)
                    .foregroundStyle(locked ? .primary : .secondary)
                Text((e["name"] as? String) ?? id).lineLimit(1).font(.callout).opacity(hidden ? 0.5 : 1)
                    .foregroundStyle(selected ? Color.accentColor : .primary)
                    .onTapGesture { Task { await model.select(id, extend: NSEvent.modifierFlags.contains(.shift)) } }
                Spacer()
                Text(e["type"] as? String ?? "").font(.caption2).foregroundStyle(.secondary)
                Button { model.edit([["op": "z", "id": id, "to": "forward"]], name: "Arrange") } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).help("Bring forward")
                Button { model.edit([["op": "z", "id": id, "to": "backward"]], name: "Arrange") } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).help("Send backward")
            }
            .padding(.leading, Double(depth) * 12)
            .padding(.vertical, 1)
            .background(selected ? Color.accentColor.opacity(0.12) : Color.clear)
            if open {
                ForEach(Array(kids.prefix(100).enumerated()), id: \.offset) { _, k in layerRow(k, depth: depth + 1, els: els) }
            }
        })
    }
}

struct SceneInspector: View {
    @ObservedObject var model: BoardEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Length").frame(width: 64, alignment: .leading)
                TextField("s", value: Binding(get: { model.doc?.duration ?? 0 }, set: { model.edit([["op": "canvas", "props": ["duration": MotionDocument.r2(max(0.5, $0))]]], name: "Scene Length") }),
                          format: .number.precision(.fractionLength(0...2))).textFieldStyle(.roundedBorder).frame(width: 80)
                Text("s").foregroundStyle(.secondary)
            }
            Text("\(model.doc?.elements.count ?? 0) elements · \(model.doc?.animations.count ?? 0) animations · \(model.doc?.shots.count ?? 0) shots · \(model.doc?.beats.count ?? 0) beats · \(model.project?.lines.count ?? 0) lines")
                .font(.caption).foregroundStyle(.secondary)
            Button("Beats from Lines") { model.syncBeats() }.controlSize(.small)
            Text("Keys: ←→↑↓ nudge (⇧ ×10) · ⌫ delete · ⌘D duplicate · ⌘C/⌘V · ⌘G group (⇧⌘G ungroup) · [ ] order · K key · Return edits text · Esc deselects")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}
