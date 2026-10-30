import SwiftUI

/// Settings for what's selected: a clip (speed, freeze, transition), an annotation (text, style, place, animation,
/// keyframes), a zoom or layout segment, or with nothing selected the timeline itself.
struct CuttingInspector: View {
    @ObservedObject var model: CuttingRoomModel

    var body: some View {
        ScrollView { CuttingInspectorContent(model: model) }
    }
}

struct CuttingInspectorContent: View {
    @ObservedObject var model: CuttingRoomModel

    var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                if let s = model.selectedClip {
                    if let a = Annotation(clip: s.clip) {
                        AnnotationEditor(model: model, clip: s.clip, annotation: a)
                    } else if s.track.role == ZoomSegment.trackRole {
                        ZoomSegmentEditor(model: model, clip: s.clip)
                    } else if s.track.role == LayoutSegment.trackRole {
                        LayoutSegmentEditor(model: model, clip: s.clip)
                    } else {
                        ClipEditor(model: model, track: s.track, clip: s.clip)
                    }
                } else if model.selection.count > 1 {
                    Text("\(model.selection.count) selected").font(.headline)
                    Button("Ripple Delete") { model.deleteSelection(ripple: true) }
                    Button("Delete") { model.deleteSelection(ripple: false) }
                    Button("Enable / Disable") { model.toggleEnabled() }
                } else {
                    TimelineSettings(model: model)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Nothing selected

private struct TimelineSettings: View {
    @ObservedObject var model: CuttingRoomModel

    var body: some View {
        Text("Timeline").font(.headline)
        Toggle("Magnetic main track", isOn: Binding(get: { model.timeline?.magnetic == true }, set: { _ in model.toggleMagnetic() }))
            .help("The picture stays packed from the start, with no gaps, after every edit")
        Toggle("Ripple when trimming", isOn: $model.rippleTrim).help("⌥ while dragging an edge does the opposite")
        Button("Close Gaps in the Picture") { model.closeGaps() }
        FinishingPanels(model: model)
        if let i = model.inPoint, let o = model.outPoint, o > i {
            InspectorGroup("In \(CutFormat.time(i)) – Out \(CutFormat.time(o))") {
                HStack {
                    Button("Ripple Delete Range") { model.deleteInOut(ripple: true) }
                    Button("Lift") { model.deleteInOut(ripple: false) }
                }
            }
        }
        if let markers = model.timeline?.markers, !markers.isEmpty {
            Text("Markers").font(.subheadline.weight(.semibold))
            ForEach(markers) { m in
                HStack {
                    Button(CutFormat.time(m.t)) { model.seek(m.t) }.buttonStyle(.link)
                    TextField("Label", text: Binding(get: { m.label }, set: { v in
                        model.edit("Marker Label", coalescing: true) { tl in
                            if let k = tl.markers?.firstIndex(where: { $0.id == m.id }) { tl.markers?[k].label = v }
                        }
                    }))
                    Button { model.edit("Remove Marker") { TimelineEdit.removeMarker(&$0, m.id) } } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                }
            }
        }
        Divider()
        Text("Keys (click the timeline first)").font(.subheadline.weight(.semibold))
        Text("""
        S split · ⌫ delete · ⇧⌫ ripple delete
        Space play · J K L shuttle · ← → frame
        I / O in and out · X clear · M marker
        = / − zoom the timeline · ⌘Z undo
        """)
        .font(.caption).foregroundStyle(.secondary)
    }
}

// MARK: - A media clip

private struct ClipEditor: View {
    @ObservedObject var model: CuttingRoomModel
    let track: Track
    let clip: Clip
    @StateObject private var speed = LocalState(1.0)

    var body: some View {
        Text(clip.label ?? track.name).font(.headline).lineLimit(2)
        Text("\(track.name) · \(CutFormat.time(clip.start))–\(CutFormat.time(clip.end)) (\(String(format: "%.2f", clip.duration)) s)")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        if clip.source != nil, !clip.isFreeze {
            Text("Source \(CutFormat.time(clip.sourceIn))–\(CutFormat.time(clip.sourceOut))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        Toggle("Enabled", isOn: Binding(get: { clip.enabled }, set: { _ in model.toggleEnabled() }))
        if (track.kind == .video || track.kind == .audio), !clip.isFreeze {
            InspectorGroup("Speed") {
                VStack(alignment: .leading) {
                    HStack {
                        Slider(value: $speed.value, in: log2(0.25)...log2(4)) { editing in if !editing { model.setSpeed(pow(2, speed.value)) } }
                        Text(String(format: "%.2f×", pow(2, speed.value))).font(.caption.monospacedDigit()).frame(width: 48)
                    }
                    HStack {
                        ForEach([0.5, 1, 1.5, 2, 4], id: \.self) { s in
                            Button(String(format: "%g×", s)) { speed.value = log2(s); model.setSpeed(s) }
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    Text("Sound keeps its pitch. Linked clips change with it.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .onAppear { speed.value = log2(clip.speed) }
            .onChange(of: clip.speed) { _, s in speed.value = log2(s) }
        }
        if track.kind == .video {
            HStack {
                Button("Freeze at Playhead") { model.freezeAtPlayhead() }
                Button("Extend Last Frame") { model.extendFrame() }
            }
            TransitionEditor(model: model, track: track, clip: clip)
        }
        if clip.link != nil {
            Button("Separate Audio and Video") { model.separateAudio() }
                .help("Unlink this recording's sound from its picture so they can be edited apart")
        }
        HStack {
            Button("Ripple Delete") { model.deleteSelection(ripple: true) }
            Button("Delete") { model.deleteSelection(ripple: false) }
        }
    }
}

private struct TransitionEditor: View {
    @ObservedObject var model: CuttingRoomModel
    let track: Track
    let clip: Clip

    var body: some View {
        let hasBefore = track.clips.contains { abs($0.end - clip.start) < 1.0 / 30 && $0.id != clip.id }
        InspectorGroup("Transition in") {
            if hasBefore {
                let t = Transition(clip: clip)
                VStack(alignment: .leading) {
                    Picker("Kind", selection: Binding(get: { t?.kind }, set: { k in
                        model.setTransition(k.map { Transition(kind: $0, duration: t?.duration ?? 0.5) }, on: clip.id)
                    })) {
                        Text("None").tag(Transition.Kind?.none)
                        ForEach(Transition.Kind.allCases) { Text($0.title).tag(Transition.Kind?.some($0)) }
                    }
                    if let t {
                        LabeledSlider("Length", value: Binding(get: { t.duration }, set: { d in
                            var n = t; n.duration = d
                            model.edit("Transition Length", coalescing: true) { tl in
                                if let r = TimelineEdit.find(tl, clip.id) { Transition.set(n, on: &tl.tracks[r.track].clips[r.clip]) }
                            }
                        }), range: 0.1...2, format: "%.1f s")
                    }
                }
            } else {
                Text("Put this clip right after another on the same track to add a transition.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Annotations

private struct AnnotationEditor: View {
    @ObservedObject var model: CuttingRoomModel
    let clip: Clip
    let annotation: Annotation

    private func set(_ name: String, _ f: @escaping (inout Annotation) -> Void) {
        model.updateClip(clip.id, name, coalescing: true) { c in
            guard var a = Annotation(clip: c) else { return }
            f(&a)
            Annotation.set(a, on: &c)
        }
    }

    private func bind<T>(_ kp: WritableKeyPath<Annotation, T>, _ name: String) -> Binding<T> {
        Binding(get: { annotation[keyPath: kp] }, set: { v in set(name) { $0[keyPath: kp] = v } })
    }

    /// The frame at the playhead (or its constant value), editable; with keyframes, edits set a keyframe here.
    private var local: Double { max(0, min(clip.duration, model.time - clip.start)) }
    private func frameBinding(_ kp: WritableKeyPath<Rect, Double>) -> Binding<Double> {
        Binding(get: { annotation.frame.value(at: local)[keyPath: kp] }, set: { v in
            let t = local
            set("Annotation Position") { a in
                var f = a.frame.value(at: t)
                f[keyPath: kp] = v
                if a.frame.isAnimated { a.frame.set(f, at: t) } else { a.frame = Param(f) }
            }
        })
    }

    var body: some View {
        let a = annotation
        Label(a.kind.title, systemImage: a.kind.systemImage).font(.headline)
        Text("\(CutFormat.time(clip.start))–\(CutFormat.time(clip.end))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        if a.kind == .text {
            TextField("Text", text: Binding(get: { a.text ?? "" }, set: { v in set("Annotation Text") { $0.text = v } }), axis: .vertical)
                .lineLimit(1...4)
        }
        if [.text, .keystrokes].contains(a.kind) {
            LabeledSlider("Size", value: bind(\.fontSize, "Text Size"), range: 0.015...0.15, format: "%.0f%%", scale: 100)
            Toggle("Bold", isOn: bind(\.bold, "Bold"))
            Toggle("Background", isOn: Binding(get: { a.background != nil }, set: { on in set("Background") { $0.background = on ? "#000000B3" : nil } }))
        }
        if [.text, .keystrokes, .arrow, .box].contains(a.kind) {
            ColorPicker("Colour", selection: Binding(get: { Color(cgColor: .hex(a.color)) }, set: { c in set("Colour") { $0.color = StageColor.hex(c) } }))
        }
        if [.arrow, .box].contains(a.kind) {
            LabeledSlider("Line", value: bind(\.stroke, "Line Width"), range: 0.002...0.02, format: "%.1f", scale: 1000)
        }
        if [.box, .highlight, .blur].contains(a.kind) {
            LabeledSlider("Corners", value: bind(\.corner, "Corners"), range: 0...0.5, format: "%.0f%%", scale: 100)
        }
        switch a.kind {
        case .highlight: LabeledSlider("Dim", value: bind(\.amount, "Dim"), range: 0.1...0.9, format: "%.0f%%", scale: 100)
        case .blur: LabeledSlider("Blur", value: bind(\.amount, "Blur"), range: 0.1...1, format: "%.0f%%", scale: 100)
        case .pixelate: LabeledSlider("Blocks", value: bind(\.amount, "Blocks"), range: 0.1...1, format: "%.0f%%", scale: 100)
        case .spotlight:
            LabeledSlider("Radius", value: bind(\.radius, "Radius"), range: 0.04...0.4, format: "%.0f%%", scale: 100)
            LabeledSlider("Dim", value: bind(\.amount, "Dim"), range: 0.1...0.9, format: "%.0f%%", scale: 100)
        case .magnifier:
            LabeledSlider("Radius", value: bind(\.radius, "Radius"), range: 0.04...0.3, format: "%.0f%%", scale: 100)
            LabeledSlider("Zoom", value: bind(\.amount, "Zoom"), range: 1.2...4, format: "%.1f×")
        case .keystrokes:
            Toggle("Shortcuts only", isOn: bind(\.onlyShortcuts, "Shortcuts Only")).help("Off: show typing too")
        default: EmptyView()
        }
        if !a.kind.followsCursor {
            InspectorGroup("Place") {
                VStack(alignment: .leading) {
                    LabeledSlider(a.kind == .arrow ? "From x" : "x", value: frameBinding(\.x), range: 0...1, format: "%.0f%%", scale: 100)
                    LabeledSlider(a.kind == .arrow ? "From y" : "y", value: frameBinding(\.y), range: 0...1, format: "%.0f%%", scale: 100)
                    if a.kind != .keystrokes {
                        LabeledSlider(a.kind == .arrow ? "Across" : "Width", value: frameBinding(\.w), range: a.kind == .arrow ? -1...1 : 0...1, format: "%.0f%%", scale: 100)
                        LabeledSlider(a.kind == .arrow ? "Down" : "Height", value: frameBinding(\.h), range: a.kind == .arrow ? -1...1 : 0...1, format: "%.0f%%", scale: 100)
                    }
                    HStack {
                        Button(a.kind == .arrow ? "Point on Picture" : "Place on Picture") { model.pickingPoint = .annotation(clip.id) }
                        Spacer()
                    }
                    HStack {
                        Button("Keyframe Here") {
                            let t = local
                            set("Add Keyframe") { a in a.frame.set(a.frame.value(at: t), at: t) }
                        }
                        .help("Animate the position: add keyframes at different times and move it between them")
                        if a.frame.isAnimated {
                            Text("\(a.frame.keyframes.count) keyframes").font(.caption).foregroundStyle(.secondary)
                            Button("Clear") { set("Clear Keyframes") { $0.frame = Param($0.frame.value(at: 0)) } }
                        }
                    }
                }
            }
        }
        LabeledSlider("Opacity", value: Binding(get: { a.opacity.value(at: local) }, set: { v in
            let t = local
            set("Opacity") { if $0.opacity.isAnimated { $0.opacity.set(v, at: t) } else { $0.opacity = Param(v) } }
        }), range: 0...1, format: "%.0f%%", scale: 100)
        InspectorGroup("Animation") {
            VStack(alignment: .leading) {
                Picker("In", selection: bind(\.animateIn, "Animate In")) { ForEach(Annotation.Motion.allCases) { Text($0.rawValue.capitalized).tag($0) } }
                Picker("Out", selection: bind(\.animateOut, "Animate Out")) { ForEach(Annotation.Motion.allCases) { Text($0.rawValue.capitalized).tag($0) } }
                LabeledSlider("Length", value: bind(\.animationDuration, "Animation Length"), range: 0.05...1.5, format: "%.2f s")
            }
        }
        HStack {
            Button("Delete") { model.deleteSelection(ripple: false) }
            Button(clip.enabled ? "Disable" : "Enable") { model.toggleEnabled() }
        }
    }
}

// MARK: - Stage segments

private struct ZoomSegmentEditor: View {
    @ObservedObject var model: CuttingRoomModel
    let clip: Clip

    private func edit(_ name: String, _ f: @escaping (inout ZoomSegment) -> Void) {
        model.updateClip(clip.id, name, coalescing: true) { c in
            var z = ZoomSegment(clip: c)
            f(&z)
            c = z.clip
        }
    }

    var body: some View {
        let z = ZoomSegment(clip: clip)
        Label("Zoom", systemImage: "plus.magnifyingglass").font(.headline)
        Text("Recording \(CutFormat.time(z.start))–\(CutFormat.time(z.end)). It moves with the recording when you cut it.")
            .font(.caption).foregroundStyle(.secondary)
        LabeledSlider("Level", value: Binding(get: { z.level }, set: { v in edit("Zoom Level") { $0.level = v } }), range: 1...4, format: "%.1f×")
        Picker("Aim", selection: Binding(get: { z.mode }, set: { m in edit("Zoom Aim") { $0.mode = m } })) {
            Text("Follow the action").tag(ZoomSegment.Mode.auto)
            Text("Fixed point").tag(ZoomSegment.Mode.manual)
        }
        if z.mode == .manual {
            Text(String(format: "Target %.0f%%, %.0f%%", z.target.x * 100, z.target.y * 100)).font(.caption.monospacedDigit())
        }
        Button("Set Target on Picture") { model.pickingPoint = .zoomTarget(clip.id) }
        Toggle("Cut in instantly", isOn: Binding(get: { z.instant }, set: { v in edit("Zoom Instant") { $0.instant = v } }))
        Toggle("Enabled", isOn: Binding(get: { z.enabled }, set: { v in edit("Zoom Enabled") { $0.enabled = v } }))
        Button("Delete Zoom") { model.deleteSelection(ripple: false) }
    }
}

private struct LayoutSegmentEditor: View {
    @ObservedObject var model: CuttingRoomModel
    let clip: Clip

    var body: some View {
        let l = LayoutSegment(clip: clip)
        Label("Camera layout", systemImage: "rectangle.split.2x1").font(.headline)
        Picker("Layout", selection: Binding(get: { l.layout }, set: { v in
            model.updateClip(clip.id, "Layout") { c in var s = LayoutSegment(clip: c); s.layout = v; c = s.clip }
        })) {
            ForEach(LayoutSegment.Layout.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        Text("Recording \(CutFormat.time(l.start))–\(CutFormat.time(l.end))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        Button("Delete Layout") { model.deleteSelection(ripple: false) }
    }
}

/// A titled group of inspector settings (plain SwiftUI, so it also draws in headless snapshots).
struct InspectorGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }
}


// MARK: - Finishing (shared with Booth and Stage)

/// Edit by transcript, captions, and music & levels, from Core's finishing layer.
private struct FinishingPanels: View {
    @ObservedObject var model: CuttingRoomModel
    @EnvironmentObject var state: AppState

    var body: some View {
        InspectorGroup("Transcript") {
            HStack {
                Button(model.transcript == nil ? "Transcribe" : "Transcribe Again") { model.transcribe() }
                    .disabled(model.transcribing)
                if model.transcribing { ProgressView().controlSize(.small) }
            }
            if model.transcript != nil {
                TranscriptEditor(words: model.editableWords, model: model.transcriptEdit,
                                 seek: { model.seek(model.timelineTime(source: $0)) },
                                 apply: { model.applyTranscriptCuts($0) })
                    .frame(minHeight: 160)
            }
        }
        InspectorGroup("Captions") {
            CaptionsSection(transcriptWords: { model.timelineWords },
                            hasScript: !(state.project?.lines.isEmpty ?? true))
        }
        InspectorGroup("Music & levels") {
            FinishAudioSection()
        }
    }
}
