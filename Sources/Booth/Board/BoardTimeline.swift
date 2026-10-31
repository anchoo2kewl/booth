import AppKit
import SwiftUI

// Board's timeline: a ruler to scrub, a row for the lines (beats), one for the camera's shots, and one per element
// (groups open to their children, keyed elements open to a row per prop). Presets, shots and beats are bars to
// drag and stretch; keys are diamonds to drag, click and delete. Zoom with the slider, a pinch or ⌘-scroll; pan by
// scrolling sideways.

struct TLMap {
    var start: Double
    var px: Double
    func x(_ t: Double) -> Double { (t - start) * px }
    func t(_ x: Double) -> Double { start + x / px }
}

struct BoardTimeline: View {
    @ObservedObject var model: BoardEditorModel
    static let labelWidth = 200.0
    static let rowHeight = 22.0

    struct Row: Identifiable {
        enum Kind { case element, prop(String) }
        var id: String
        var element: String
        var depth: Int
        var kind: Kind
    }

    var body: some View {
        GeometryReader { g in
            let tw = max(60, g.size.width - Self.labelWidth)
            let fit = tw / max(model.duration, 0.1)
            let px = model.pxPerSecond > 0 ? model.pxPerSecond : fit
            let map = TLMap(start: model.pxPerSecond > 0 ? model.viewStart : 0, px: px)
            VStack(spacing: 0) {
                header(tw, fit: fit, px: px)
                Divider()
                HStack(spacing: 0) {
                    Text("").frame(width: Self.labelWidth)
                    TimelineRuler(model: model, map: map, width: tw)
                }
                .frame(height: 20)
                Divider()
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        BeatsRow(model: model, map: map, width: tw)
                        ShotsRow(model: model, map: map, width: tw)
                        ForEach(rows()) { r in
                            ElementRow(model: model, row: r, map: map, width: tw)
                        }
                    }
                }
            }
            .background(TimelineEvents { e, x in scroll(e, x, tw: tw, map: map) })
        }
    }

    private func header(_ tw: Double, fit: Double, px: Double) -> some View {
        HStack(spacing: 8) {
            Text("Timeline").font(.caption.weight(.semibold))
            Toggle("Animated only", isOn: Binding(get: { model.animatedOnly }, set: { model.animatedOnly = $0 })).toggleStyle(.checkbox).font(.caption)
            Spacer()
            if model.pxPerSecond > 0 {
                Slider(value: Binding(get: { model.viewStart }, set: { model.viewStart = model.clampStart($0, width: tw) }),
                       in: 0...max(0.01, model.duration - tw / px)).frame(width: 140).controlSize(.mini).help("Scroll the timeline")
            }
            Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
            let top = max(800, fit * 4)
            Slider(value: Binding(get: { log(px / fit) / log(top / fit) },
                                  set: { v in model.zoomTimeline(fit * pow(top / fit, v) / px, width: tw) }),
                   in: 0...1).frame(width: 130).controlSize(.mini)
            Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
            Button("Fit") { model.pxPerSecond = 0; model.viewStart = 0 }.controlSize(.mini)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    /// Trackpad and wheel: sideways pans, ⌘ or ⌥ with a vertical scroll zooms, a pinch zooms; plain vertical scrolls
    /// go on to the rows.
    private func scroll(_ e: NSEvent, _ x: Double, tw: Double, map: TLMap) -> Bool {
        let fit = tw / max(model.duration, 0.1)
        let at = map.t(max(0, x - Self.labelWidth))
        if e.type == .magnify {
            model.zoomTimeline(1 + e.magnification, around: at, width: tw)
            return true
        }
        let dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) {
            model.zoomTimeline(exp(dy * (e.hasPreciseScrollingDeltas ? 0.01 : 0.06)), around: at, width: tw)
            return true
        }
        let sideways = abs(dx) > abs(dy) ? dx : (e.modifierFlags.contains(.shift) ? dy : 0)
        guard sideways != 0 else { return false }
        if model.pxPerSecond <= 0 { return true }
        model.viewStart = model.clampStart(model.viewStart - sideways / (model.pxPerSecond > 0 ? model.pxPerSecond : fit), width: tw)
        return true
    }

    /// The element rows in document order: top level, then children of open (or selected-into) groups; with
    /// "Animated only", just elements that animate (or hold something that does) and the selection.
    private func rows() -> [Row] {
        guard let d = model.doc else { return [] }
        let els = d.elements
        let kids = Dictionary(grouping: els.filter { $0["parent"] is String }, by: { $0["parent"] as! String })
        let animated = Set(d.animations.compactMap { $0["target"] as? String })
        var memo: [String: Bool] = [:]
        func hasAnim(_ id: String) -> Bool {
            if let m = memo[id] { return m }
            let r = animated.contains(id) || (kids[id] ?? []).contains { hasAnim($0["id"] as? String ?? "") }
            memo[id] = r
            return r
        }
        var openToSelection: Set<String> = []
        for s in model.selectionIDs {
            var p = d.element(s)?["parent"] as? String
            while let q = p { openToSelection.insert(q); p = d.element(q)?["parent"] as? String }
        }
        let selected = Set(model.selectionIDs)
        var out: [Row] = []
        func visit(_ e: [String: Any], _ depth: Int) {
            guard let id = e["id"] as? String else { return }
            guard !model.animatedOnly || hasAnim(id) || selected.contains(id) || openToSelection.contains(id) else { return }
            out.append(Row(id: id, element: id, depth: depth, kind: .element))
            guard model.expanded.contains(id) || openToSelection.contains(id) else { return }
            for p in Set(d.keys(id).map(\.prop)).sorted() { out.append(Row(id: "\(id)·\(p)", element: id, depth: depth + 1, kind: .prop(p))) }
            for k in kids[id] ?? [] { visit(k, depth + 1) }
        }
        let ids = Set(els.compactMap { $0["id"] as? String })
        for e in els where !((e["parent"] as? String).map(ids.contains) ?? false) { visit(e, 0) }
        return out
    }
}

/// Seconds along the top: ticks, labels, the playhead; drag to scrub.
struct TimelineRuler: View {
    @ObservedObject var model: BoardEditorModel
    let map: TLMap
    let width: Double

    var body: some View {
        let step = CutFormat.tickStep(map.px)
        let first = (map.start / step).rounded(.down) * step
        let ticks = Array(stride(from: first, through: map.t(width) + step, by: step))
        ZStack(alignment: .topLeading) {
            Color(nsColor: .controlBackgroundColor)
            ForEach(ticks, id: \.self) { t in
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 1, height: 6)
                    Text(CutFormat.ruler(t)).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
                .offset(x: map.x(t))
            }
            PlayheadLine(model: model, map: map)
        }
        .frame(width: width, height: 20)
        .clipped()
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in Task { await model.seek(map.t(v.location.x)) } })
    }
}

struct PlayheadLine: View {
    @ObservedObject var now: BoardClock
    let map: TLMap
    init(model: BoardEditorModel, map: TLMap) { now = model.now; self.map = map }
    var body: some View {
        Rectangle().fill(Color.red).frame(width: 1.5).offset(x: map.x(now.time)).allowsHitTesting(false)
    }
}

/// A label column cell and a track area.
struct TrackRow<Label: View, Track: View>: View {
    let selected: Bool
    let width: Double
    @ViewBuilder let label: () -> Label
    @ViewBuilder let track: () -> Track

    var body: some View {
        HStack(spacing: 0) {
            label()
                .frame(width: BoardTimeline.labelWidth, height: BoardTimeline.rowHeight, alignment: .leading)
                .background(selected ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor))
            ZStack(alignment: .leading) {
                Rectangle().fill(selected ? Color.accentColor.opacity(0.07) : Color.clear)
                track()
            }
            .frame(width: width, height: BoardTimeline.rowHeight, alignment: .leading)
            .clipped()
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Color.secondary.opacity(0.12)).frame(height: 1) }
    }
}

struct BeatsRow: View {
    @ObservedObject var model: BoardEditorModel
    let map: TLMap
    let width: Double

    var body: some View {
        TrackRow(selected: false, width: width) {
            HStack {
                Image(systemName: "text.quote").foregroundStyle(.secondary)
                Text("Lines").font(.caption.weight(.medium))
                Spacer()
                Button("From Lines") { model.syncBeats() }.buttonStyle(.plain).font(.caption2).foregroundStyle(Color.accentColor)
                    .help("Set the beats to the project's lines")
            }
            .padding(.horizontal, 6)
        } track: {
            ForEach(Array((model.doc?.beats ?? []).enumerated()), id: \.offset) { _, b in
                let id = b["id"] as? String ?? ""
                let s = MotionDocument.num(b["start"]) ?? 0, f = MotionDocument.num(b["finish"]) ?? s
                TimelineBar(model: model, start: s, duration: max(0.05, f - s), label: (b["vo"] as? String) ?? (b["label"] as? String) ?? id,
                            color: .green, selected: false, map: map,
                            onSelect: { Task { await model.seek(s) } },
                            onCommit: { ns, nd in model.updateBeat(id, start: ns, finish: ns + nd) })
            }
            PlayheadLine(model: model, map: map)
        }
    }
}

struct ShotsRow: View {
    @ObservedObject var model: BoardEditorModel
    let map: TLMap
    let width: Double

    var body: some View {
        TrackRow(selected: model.selectedShot != nil, width: width) {
            HStack {
                Image(systemName: "video").foregroundStyle(.secondary)
                Text("Camera").font(.caption.weight(.medium))
                Spacer()
                Menu {
                    ForEach(BoardEditorModel.moves, id: \.self) { m in Button(m) { model.addShot(move: m) } }
                } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton).fixedSize().help("Add a shot at the playhead, framing the selection (or everything)")
            }
            .padding(.horizontal, 6)
        } track: {
            ForEach(Array((model.doc?.shots ?? []).enumerated()), id: \.offset) { _, sh in
                let id = sh["id"] as? String ?? ""
                TimelineBar(model: model, start: MotionDocument.num(sh["start"]) ?? 0, duration: max(0.01, MotionDocument.num(sh["duration"]) ?? 0),
                            label: (sh["move"] as? String) ?? id, color: .purple, selected: model.selectedShot == id, map: map,
                            onSelect: { Task { await model.selectShot(id) } },
                            onCommit: { ns, nd in model.updateShot(id, ["start": ns, "duration": nd], name: "Shot Timing") })
            }
            PlayheadLine(model: model, map: map)
        }
    }
}

struct ElementRow: View {
    @ObservedObject var model: BoardEditorModel
    let row: BoardTimeline.Row
    let map: TLMap
    let width: Double

    var body: some View {
        let id = row.element
        let e = model.doc?.element(id) ?? [:]
        let sel = model.selectionIDs.contains(id)
        switch row.kind {
        case .element:
            TrackRow(selected: sel, width: width) { label(id, e) } track: {
                Color.clear.contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { v in Task { await model.select(id); await model.seek(map.t(v.location.x)) } })
                ForEach(Array(model.selectedAnimationsFor(id).enumerated()), id: \.offset) { _, a in
                    let aid = a["id"] as? String ?? ""
                    let pre = a["preset"] as? String ?? ""
                    TimelineBar(model: model, start: MotionDocument.num(a["start"]) ?? 0, duration: max(0.01, MotionDocument.num(a["duration"]) ?? 0.6),
                                label: pre, color: BoardTimeline.color(pre), selected: model.selectedAnim == aid, map: map,
                                onSelect: { Task { await model.select(id); model.selectedAnim = aid; model.selectedKey = nil } },
                                onCommit: { ns, nd in model.updateAnimation(aid, start: ns, duration: nd) })
                }
                ForEach(model.doc?.keyTimes(id) ?? [], id: \.self) { t in
                    KeyDiamond(model: model, ref: .init(id: id, prop: nil, t: t), map: map)
                }
                PlayheadLine(model: model, map: map)
            }
        case let .prop(p):
            TrackRow(selected: false, width: width) {
                HStack(spacing: 4) {
                    Text(p).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    Spacer()
                    Button { Task { await model.select(id); model.toggleKey(p) } } label: {
                        Image(systemName: model.keyed(id, p, at: model.time) ? "diamond.fill" : "diamond")
                    }
                    .buttonStyle(.plain).font(.caption2).help("Key \(p) at the playhead (again to remove)")
                }
                .padding(.leading, 18 + Double(row.depth) * 12).padding(.trailing, 6)
            } track: {
                ForEach(model.doc?.keyTimes(id, prop: p) ?? [], id: \.self) { t in
                    KeyDiamond(model: model, ref: .init(id: id, prop: p, t: t), map: map)
                }
                PlayheadLine(model: model, map: map)
            }
        }
    }

    private func label(_ id: String, _ e: [String: Any]) -> some View {
        let hasMore = !(model.doc?.keys(id).isEmpty ?? true) || (model.doc?.elements.contains { $0["parent"] as? String == id } ?? false)
        let hidden = model.doc?.isHidden(id) ?? false, locked = model.doc?.isLocked(id) ?? false
        return HStack(spacing: 3) {
            Button {
                if model.expanded.contains(id) { model.expanded.remove(id) } else { model.expanded.insert(id) }
            } label: {
                Image(systemName: model.expanded.contains(id) ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .bold)).frame(width: 10)
            }
            .buttonStyle(.plain).opacity(hasMore ? 1 : 0).disabled(!hasMore)
            Text((e["name"] as? String) ?? id).font(.caption).lineLimit(1).opacity(hidden ? 0.45 : 1)
                .onTapGesture { Task { await model.select(id, extend: NSEvent.modifierFlags.contains(.shift)) } }
            Spacer(minLength: 2)
            Button { model.setHidden([id], !hidden) } label: { Image(systemName: hidden ? "eye.slash" : "eye") }
                .buttonStyle(.plain).font(.caption2).foregroundStyle(hidden ? .primary : .secondary).help(hidden ? "Show" : "Hide")
            Button { model.setLocked([id], !locked) } label: { Image(systemName: locked ? "lock.fill" : "lock.open") }
                .buttonStyle(.plain).font(.caption2).foregroundStyle(locked ? .primary : .secondary).help(locked ? "Unlock" : "Lock")
        }
        .padding(.leading, 4 + Double(row.depth) * 12).padding(.trailing, 6)
    }
}

extension BoardTimeline {
    static func color(_ preset: String) -> Color {
        let p = preset.lowercased().replacingOccurrences(of: "_", with: "-")
        if BoardEditorModel.exitPresets.contains(p) { return .red }
        if ["fadein", "fade-in", "pop-in", "slide-in", "write", "create", "draw-on", "words-in", "type-on", "stamp"].contains(p) { return .teal }
        if ["transform", "morph", "move-to", "focus", "unfocus"].contains(p) { return .indigo }
        return .orange
    }
}

extension BoardEditorModel {
    func selectedAnimationsFor(_ id: String) -> [[String: Any]] {
        (doc?.animations ?? []).filter { $0["target"] as? String == id && $0["preset"] != nil }
    }
}

/// A bar for a preset, shot or beat: drag the middle to move it, an end to stretch it; a click selects it.
struct TimelineBar: View {
    @ObservedObject var model: BoardEditorModel
    let start: Double
    let duration: Double
    let label: String
    let color: Color
    let selected: Bool
    let map: TLMap
    let onSelect: () -> Void
    let onCommit: (Double, Double) -> Void
    @StateObject private var drag = LocalState<(mode: Int, dx: Double)>((0, 0))

    private func snapped(_ t: Double) -> Double {
        if abs(map.x(t) - map.x(model.time)) < 6 { return MotionDocument.r2(model.time) }
        return MotionDocument.r2(max(0, t))
    }

    /// The bar's start and duration with the drag applied (mode 1 moves, 2 stretches the start, 3 the end).
    private var live: (Double, Double) {
        let dt = drag.value.dx / map.px
        switch drag.value.mode {
        case 1: return (snapped(start + dt), duration)
        case 2: let s = min(start + duration - 0.05, snapped(start + dt)); return (s, start + duration - s)
        case 3: return (start, max(0.05, snapped(start + duration + dt) - start))
        default: return (start, duration)
        }
    }

    var body: some View {
        let (s, d) = live
        let w = max(4, d * map.px)
        RoundedRectangle(cornerRadius: 4)
            .fill(color.opacity(selected ? 0.75 : 0.38))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(selected ? Color.primary.opacity(0.7) : color.opacity(0.8), lineWidth: selected ? 1.5 : 0.5))
            .overlay(alignment: .leading) {
                Text(label).font(.system(size: 9.5)).lineLimit(1).padding(.horizontal, 4).foregroundStyle(.primary)
            }
            .frame(width: w, height: BoardTimeline.rowHeight - 6)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if drag.value.mode == 0 {
                            let x = v.startLocation.x
                            drag.value.mode = w > 14 && x < 5 ? 2 : (w > 14 && x > w - 5 ? 3 : 1)
                        }
                        drag.value.dx = v.translation.width
                    }
                    .onEnded { v in
                        let (ns, nd) = live
                        drag.value = (0, 0)
                        if abs(v.translation.width) < 2 { onSelect() } else { onCommit(ns, nd) }
                    }
            )
            .help(String(format: "%@ · %.2f–%.2f s", label, s, s + d))
            .offset(x: map.x(s))
    }
}

/// A key: drag to retime, click to select (and seek there). Delete removes the selected key.
struct KeyDiamond: View {
    @ObservedObject var model: BoardEditorModel
    let ref: BoardEditorModel.KeyRef
    let map: TLMap
    @StateObject private var dx = LocalState(0.0)

    var body: some View {
        let selected = model.selectedKey == ref
        var t = ref.t + dx.value / map.px
        if abs(map.x(t) - map.x(model.time)) < 6, dx.value != 0 { t = model.time }
        return Rectangle()
            .fill(selected ? Color.yellow : Color.yellow.opacity(0.7))
            .overlay(Rectangle().strokeBorder(selected ? Color.primary : Color.black.opacity(0.5), lineWidth: selected ? 1.5 : 0.7))
            .frame(width: 8, height: 8)
            .rotationEffect(.degrees(45))
            .frame(width: 14, height: BoardTimeline.rowHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in dx.value = v.translation.width }
                    .onEnded { v in
                        dx.value = 0
                        if abs(v.translation.width) < 2 {
                            Task {
                                if !model.selectionIDs.contains(ref.id) { await model.select(ref.id) }
                                model.selectedKey = ref
                                model.selectedAnim = nil
                                await model.seek(ref.t)
                            }
                        } else {
                            model.moveKey(ref, to: t)
                        }
                    }
            )
            .help(String(format: "%@%@ key @ %.2f s", ref.id, ref.prop.map { ".\($0)" } ?? "", ref.t))
            .offset(x: map.x(t) - 7)
    }
}

/// Scroll and pinch events over the timeline (through a local monitor, since SwiftUI rows sit on top). The handler
/// gets the event and its x in the timeline; returning true consumes it.
struct TimelineEvents: NSViewRepresentable {
    let handler: (NSEvent, Double) -> Bool

    final class V: NSView {
        var handler: ((NSEvent, Double) -> Bool)?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] e in
                guard let self, e.window === self.window else { return e }
                let p = self.convert(e.locationInWindow, from: nil)
                guard self.bounds.contains(p), let h = self.handler else { return e }
                let x = self.isFlipped ? p.x : p.x
                return h(e, x) ? nil : e
            }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> V {
        let v = V()
        v.handler = handler
        return v
    }

    func updateNSView(_ v: V, context: Context) { v.handler = handler }
}
