import AppKit
import SwiftUI

// The multi-track timeline: a ruler with markers and in/out, one lane per track (topmost picture first, sound at
// the bottom), clips with filmstrips, waveforms or labels, and the playhead. Drag a clip to move it (it snaps to
// edges, markers and the playhead), drag an edge to trim (⌥ to ripple), click to select (⇧ to add).

struct CuttingTimeline: View {
    @ObservedObject var model: CuttingRoomModel
    @ObservedObject var previews = MediaPreviews.shared
    @StateObject private var focus = TimelineFocus()

    static let headerWidth: CGFloat = 168
    static let rulerHeight: CGFloat = 26

    var body: some View {
        if let tl = model.timeline {
            let tracks = Self.displayOrder(tl)
            let px = model.pxPerSecond
            let width = max(CGFloat(tl.duration + 8) * CGFloat(px), 600)
            VStack(spacing: 0) {
                TimelineToolbar(model: model)
                Divider()
                ScrollView(.vertical) {
                    HStack(alignment: .top, spacing: 0) {
                        VStack(spacing: 0) {
                            Color.clear.frame(height: Self.rulerHeight)
                            ForEach(tracks) { t in
                                TrackHeader(model: model, track: t).frame(height: Self.height(t))
                                Divider()
                            }
                        }
                        .frame(width: Self.headerWidth)
                        .background(.background.secondary)
                        Divider()
                        ScrollView(.horizontal) {
                            ZStack(alignment: .topLeading) {
                                VStack(spacing: 0) {
                                    Ruler(model: model, width: width)
                                    ForEach(tracks) { t in
                                        Lane(model: model, track: t, width: width).frame(height: Self.height(t))
                                        Divider()
                                    }
                                }
                                Playhead(model: model)
                            }
                            .frame(width: width, alignment: .topLeading)
                            .contentShape(Rectangle())
                            .simultaneousGesture(TapGesture().onEnded { focus.focus() })
                        }
                    }
                }
            }
            .background(KeyCatcher(focus: focus) { model.handleKey($0) })
            .onAppear { focus.focus() }
        } else {
            Color.clear
        }
    }

    /// Effects and overlays on top, then text, then video (topmost first), then audio.
    static func displayOrder(_ tl: Timeline) -> [Track] {
        let rank: (Track) -> Int = {
            switch $0.kind {
            case .overlay: 0
            case .effect: 1
            case .text: 2
            case .video: 3
            case .audio: 4
            }
        }
        return tl.tracks.enumerated().sorted { a, b in
            rank(a.element) != rank(b.element) ? rank(a.element) < rank(b.element)
                : (a.element.kind == .audio ? a.offset < b.offset : a.offset > b.offset)
        }.map(\.element)
    }

    static func height(_ t: Track) -> CGFloat {
        switch t.kind {
        case .video: 58
        case .audio: 46
        default: 30
        }
    }
}

// MARK: - Toolbar over the timeline

private struct TimelineToolbar: View {
    @ObservedObject var model: CuttingRoomModel

    var body: some View {
        HStack(spacing: 10) {
            Button { model.togglePlay() } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill") }
                .help("Play / pause (Space)")
            Text(CutFormat.time(model.time) + " / " + CutFormat.time(model.duration))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Divider().frame(height: 16)
            Button { model.splitAtPlayhead() } label: { Label("Split", systemImage: "scissors") }.help("Split at the playhead (S)")
            Button { model.deleteSelection(ripple: true) } label: { Label("Ripple Delete", systemImage: "delete.left") }
                .help("Delete and close the gap (⇧⌫)").disabled(model.selection.isEmpty && model.outPoint == nil)
            Button { model.addMarker() } label: { Label("Marker", systemImage: "bookmark") }.help("Add a marker (M)")
            Menu {
                ForEach(Annotation.Kind.allCases) { k in
                    Button { model.addAnnotation(k) } label: { Label(k.title, systemImage: k.systemImage) }
                        .disabled(k.needsRecording && !model.isStage)
                }
                if model.isStage {
                    Divider()
                    Button("Zoom at Playhead") { model.addZoomAtPlayhead() }
                    Menu("Camera Layout at Playhead") {
                        ForEach(LayoutSegment.Layout.allCases, id: \.self) { l in Button(l.title) { model.addLayoutAtPlayhead(l) } }
                    }
                }
            } label: { Label("Add", systemImage: "plus") }
                .fixedSize()
            Spacer()
            if let i = model.inPoint, let o = model.outPoint, o > i {
                Text("In \(CutFormat.time(i)) – Out \(CutFormat.time(o))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Toggle(isOn: Binding(get: { model.timeline?.magnetic == true }, set: { _ in model.toggleMagnetic() })) {
                Image(systemName: "magnet")
            }
            .toggleStyle(.button).help("Magnetic main track: the picture stays packed with no gaps")
            Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
            Slider(value: Binding(get: { log(model.pxPerSecond) }, set: { model.pxPerSecond = exp($0) }), in: log(4)...log(800))
                .frame(width: 120).help("Timeline zoom (− and =)")
            Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

// MARK: - Track header

private struct TrackHeader: View {
    @ObservedObject var model: CuttingRoomModel
    let track: Track

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 16)
            Text(track.name).font(.callout).lineLimit(1)
            if track.onSourceClock {
                Image(systemName: "link").font(.caption2).foregroundStyle(.tertiary)
                    .help("Tied to the recording: follows its cuts and speed changes")
            }
            Spacer(minLength: 2)
            if track.kind == .audio {
                toggle("speaker.slash.fill", "speaker.wave.2", on: track.isMuted, help: "Mute") { $0.muted = $0.isMuted ? nil : true }
            } else {
                toggle("eye.slash", "eye", on: track.hidden == true, help: "Hide") { $0.hidden = $0.hidden == true ? nil : true }
            }
            toggle("lock.fill", "lock.open", on: track.isLocked, help: "Lock: edits leave this track alone") { $0.locked = $0.isLocked ? nil : true }
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity)
    }

    private var icon: String {
        switch track.kind {
        case .video: "film"
        case .audio: "waveform"
        case .text: "text.alignleft"
        case .overlay: "square.on.square"
        case .effect: track.role == ZoomSegment.trackRole ? "plus.magnifyingglass" : "rectangle.split.2x1"
        }
    }

    private func toggle(_ onImage: String, _ offImage: String, on: Bool, help: String, _ f: @escaping (inout Track) -> Void) -> some View {
        Button { model.setTrack(track.id, f) } label: {
            Image(systemName: on ? onImage : offImage).foregroundStyle(on ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain).help(help)
    }
}

// MARK: - Ruler and playhead

private struct Ruler: View {
    @ObservedObject var model: CuttingRoomModel
    let width: CGFloat

    var body: some View {
        let px = model.pxPerSecond
        Canvas { ctx, size in
            let step = CutFormat.tickStep(px)
            let minor = step / 5
            var t = 0.0
            while CGFloat(t * px) < size.width {
                let x = CGFloat(t * px)
                let major = abs((t / step).rounded() - t / step) < 1e-6
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x, y: size.height - (major ? 10 : 4)))
                ctx.stroke(path, with: .color(.secondary.opacity(major ? 0.8 : 0.4)), lineWidth: 1)
                if major {
                    ctx.draw(Text(CutFormat.ruler(t)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary),
                             at: CGPoint(x: x + 3, y: 2), anchor: .topLeading)
                }
                t += minor
            }
            if let i = model.inPoint {
                let o = model.outPoint ?? model.duration
                ctx.fill(Path(CGRect(x: CGFloat(i * px), y: 0, width: CGFloat(max(0, o - i) * px), height: size.height)),
                         with: .color(.accentColor.opacity(0.18)))
            }
            for m in model.timeline?.markers ?? [] {
                let x = CGFloat(m.t * px)
                var tri = Path()
                tri.move(to: CGPoint(x: x - 5, y: size.height - 10))
                tri.addLine(to: CGPoint(x: x + 5, y: size.height - 10))
                tri.addLine(to: CGPoint(x: x, y: size.height - 2))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(.orange))
            }
        }
        .frame(width: width, height: CuttingTimeline.rulerHeight)
        .background(.background.secondary)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in model.player.pause(); model.seek(Double(v.location.x) / px) })
        .contextMenu {
            ForEach(model.timeline?.markers ?? []) { m in
                Button("Remove Marker at \(CutFormat.time(m.t))") { model.edit("Remove Marker") { TimelineEdit.removeMarker(&$0, m.id) } }
            }
        }
    }
}

private struct Playhead: View {
    @ObservedObject var model: CuttingRoomModel

    var body: some View {
        GeometryReader { g in
            let x = CGFloat(model.time * model.pxPerSecond)
            ZStack(alignment: .top) {
                Rectangle().fill(Color.red).frame(width: 1.5, height: g.size.height)
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 9)).foregroundStyle(.red).offset(y: 12)
            }
            .offset(x: x - 0.75)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Lanes and clips

private struct Lane: View {
    @ObservedObject var model: CuttingRoomModel
    let track: Track
    let width: CGFloat

    var body: some View {
        let px = model.pxPerSecond
        ZStack(alignment: .topLeading) {
            Rectangle().fill(track.isLocked ? Color.gray.opacity(0.08) : Color.clear)
                .contentShape(Rectangle())
                .onTapGesture(count: 1) { model.selection = [] }
            ForEach(blocks, id: \.key) { b in
                ClipBlock(model: model, track: track, clip: b.clip, range: b.range)
                    .frame(width: max(3, CGFloat((b.range.upperBound - b.range.lowerBound) * px)), height: CuttingTimeline.height(track) - 6)
                    .offset(x: CGFloat(b.range.lowerBound * px), y: 3)
            }
        }
        .frame(width: width, alignment: .topLeading)
        .opacity(track.hidden == true || (track.kind == .audio && track.isMuted) ? 0.45 : 1)
    }

    struct Block { var key: String; var clip: Clip; var range: ClosedRange<Double> }

    /// Clips as drawn: timeline clips where they are; recording-clock segments wherever their recording time shows.
    private var blocks: [Block] {
        if track.onSourceClock {
            let map = model.timeMap
            return track.clips.flatMap { c in
                map.ranges(source: c.start, c.end).enumerated().map { Block(key: "\(c.id)#\($0.offset)", clip: c, range: $0.element) }
            }
        }
        return track.clips.map { Block(key: $0.id, clip: $0, range: $0.start...$0.end) }
    }
}

private struct ClipBlock: View {
    @ObservedObject var model: CuttingRoomModel
    let track: Track
    let clip: Clip
    let range: ClosedRange<Double>
    @StateObject private var drag = LocalState(CGFloat(0))
    @StateObject private var trimDrag = LocalState<(TimelineEdit.Edge, CGFloat)?>(nil)

    private var selected: Bool { model.selection.contains(clip.id) }

    var body: some View {
        let px = CGFloat(model.pxPerSecond)
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 5).fill(color.opacity(clip.enabled ? 0.85 : 0.3))
            content.clipShape(RoundedRectangle(cornerRadius: 5))
            if Transition(clip: clip) != nil {
                Image(systemName: "arrow.left.and.right.square.fill").font(.system(size: 12)).foregroundStyle(.white)
                    .shadow(radius: 1).padding(.leading, 2).frame(maxHeight: .infinity, alignment: .top).padding(.top, 2)
            }
            RoundedRectangle(cornerRadius: 5).strokeBorder(selected ? Color.white : Color.black.opacity(0.25), lineWidth: selected ? 2 : 1)
            // Trim handles.
            HStack {
                handle(.start, px: px)
                Spacer(minLength: 0)
                handle(.end, px: px)
            }
        }
        .offset(x: drag.value + (trimDrag.value?.0 == .start ? trimDrag.value!.1 : 0))
        .frame(width: nil)
        .padding(.trailing, trimDrag.value?.0 == .end ? -trimDrag.value!.1 : 0)
        .help(help)
        .gesture(
            DragGesture(minimumDistance: 3)
                .onChanged { v in if !track.isLocked { drag.value = v.translation.width } }
                .onEnded { v in
                    defer { drag.value = 0 }
                    guard !track.isLocked else { return }
                    let newStart = range.lowerBound + Double(v.translation.width / px)
                    model.moveClip(clip.id, to: track.onSourceClock ? newStart : clip.start + Double(v.translation.width / px),
                                   snapTolerance: Double(8 / px))
                }
        )
        .simultaneousGesture(TapGesture().onEnded {
            model.select(clip.id, extend: NSEvent.modifierFlags.contains(.shift))
        })
        .contextMenu { ClipMenu(model: model, track: track, clip: clip) }
    }

    private func handle(_ edge: TimelineEdit.Edge, px: CGFloat) -> some View {
        Rectangle().fill(Color.white.opacity(selected ? 0.35 : 0.001)).frame(width: 6)
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { v in if !track.isLocked { trimDrag.value = (edge, v.translation.width) } }
                    .onEnded { v in
                        defer { trimDrag.value = nil }
                        guard !track.isLocked else { return }
                        let base = edge == .start ? range.lowerBound : range.upperBound
                        let ripple = model.rippleTrim != NSEvent.modifierFlags.contains(.option)
                        model.trimClip(clip.id, edge: edge, to: base + Double(v.translation.width / px), ripple: ripple, snapTolerance: Double(8 / px))
                    }
            )
    }

    private var color: Color {
        switch track.kind {
        case .video: clip.isFreeze ? .teal : .blue
        case .audio: .green
        case .text: .purple
        case .overlay: .pink
        case .effect: track.role == ZoomSegment.trackRole ? .indigo : .orange
        }
    }

    private var help: String {
        var s = "\(clip.label ?? track.name)  \(CutFormat.time(range.lowerBound))–\(CutFormat.time(range.upperBound))"
        if clip.speed != 1, !clip.isFreeze { s += String(format: "  %g×", clip.speed) }
        if clip.isFreeze { s += "  frozen frame" }
        return s
    }

    @ViewBuilder private var content: some View {
        switch track.kind {
        case .video: Filmstrip(model: model, clip: clip)
        case .audio: Waveform(model: model, clip: clip)
        default:
            HStack(spacing: 4) {
                if let a = Annotation(clip: clip) { Image(systemName: a.kind.systemImage) }
                Text(label).lineLimit(1)
            }
            .font(.caption).foregroundStyle(.white).padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private var label: String {
        if track.role == ZoomSegment.trackRole { let z = ZoomSegment(clip: clip); return String(format: "%.1f×%@", z.level, z.mode == .manual ? " ⌖" : "") }
        if track.role == LayoutSegment.trackRole { return LayoutSegment(clip: clip).layout.title }
        return clip.text?.text ?? clip.label ?? ""
    }
}

/// Thumbnails along a video clip, each showing the source frame under it.
private struct Filmstrip: View {
    @ObservedObject var model: CuttingRoomModel
    @ObservedObject var previews = MediaPreviews.shared
    let clip: Clip

    var body: some View {
        Canvas { ctx, size in
            guard let p = model.project, let src = p.timeline.source(clip.source) else { return }
            let url = src.url(in: p.dir)
            let tileW = max(30, size.height * 16 / 10)
            var x: CGFloat = 0
            while x < size.width {
                let t = clip.start + Double(x + tileW / 2) / model.pxPerSecond
                let st = clip.isFreeze ? clip.sourceIn : clip.sourceTime(min(t, clip.end))
                if let img = previews.thumbnail(url, at: st, duration: src.duration ?? clip.sourceOut) {
                    ctx.draw(Image(decorative: img, scale: 1), in: CGRect(x: x, y: 0, width: tileW, height: size.height))
                }
                x += tileW
            }
            let label = (clip.label ?? "") + (clip.speed != 1 && !clip.isFreeze ? String(format: "  %g×", clip.speed) : "") + (clip.isFreeze ? "  ❄︎" : "")
            if !label.isEmpty {
                ctx.fill(Path(CGRect(x: 0, y: size.height - 15, width: size.width, height: 15)), with: .color(.black.opacity(0.55)))
                ctx.draw(Text(label).font(.caption2.weight(.semibold)).foregroundStyle(.white), at: CGPoint(x: 6, y: size.height - 2), anchor: .bottomLeading)
            }
        }
    }
}

/// The clip's source loudness, drawn per point of timeline.
private struct Waveform: View {
    @ObservedObject var model: CuttingRoomModel
    @ObservedObject var previews = MediaPreviews.shared
    let clip: Clip

    var body: some View {
        Canvas { ctx, size in
            guard let p = model.project, let src = p.timeline.source(clip.source),
                  let env = previews.envelope(src.url(in: p.dir)), !env.isEmpty else { return }
            let mid = size.height / 2
            var path = Path()
            var x: CGFloat = 0
            while x < size.width {
                let st = clip.sourceIn + Double(x) / model.pxPerSecond * clip.speed
                let i = Int(st * MediaPreviews.peakRate)
                let v = i >= 0 && i < env.count ? CGFloat(env[i]) : 0
                path.addRect(CGRect(x: x, y: mid - v * mid * 0.9, width: 1, height: max(0.5, v * mid * 1.8)))
                x += 2
            }
            ctx.fill(path, with: .color(.white.opacity(0.85)))
            if clip.speed != 1 {
                ctx.draw(Text(String(format: "%g×", clip.speed)).font(.caption2.weight(.semibold)).foregroundStyle(.white),
                         at: CGPoint(x: 6, y: 3), anchor: .topLeading)
            }
        }
    }
}

private struct ClipMenu: View {
    @ObservedObject var model: CuttingRoomModel
    let track: Track
    let clip: Clip

    var body: some View {
        Button("Split at Playhead") { model.selection = [clip.id]; model.splitAtPlayhead() }.disabled(track.onSourceClock)
        Button(clip.enabled ? "Disable" : "Enable") { model.selection = [clip.id]; model.toggleEnabled() }
        Button("Delete") { model.selection = [clip.id]; model.deleteSelection(ripple: false) }
        Button("Ripple Delete") { model.selection = [clip.id]; model.deleteSelection(ripple: true) }.disabled(track.onSourceClock)
        if track.kind == .video || track.kind == .audio {
            Divider()
            Menu("Speed") {
                ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4], id: \.self) { s in
                    Button(String(format: "%g×", s)) { model.selection = [clip.id]; model.setSpeed(s) }
                }
            }
            .disabled(clip.isFreeze)
        }
        if track.kind == .video {
            Button("Freeze Frame at Playhead (2 s)") { model.selection = [clip.id]; model.freezeAtPlayhead() }
            Button("Extend Last Frame (2 s)") { model.selection = [clip.id]; model.extendFrame() }
            Menu("Transition In") {
                ForEach(Transition.Kind.allCases) { k in
                    Button(k.title) { model.setTransition(Transition(kind: k), on: clip.id) }
                }
                Divider()
                Button("None") { model.setTransition(nil, on: clip.id) }
            }
        }
        if clip.link != nil, track.kind == .audio || track.kind == .video {
            Button("Separate Audio and Video") { model.selection = [clip.id]; model.separateAudio() }
        }
        if let others = movableTracks, !others.isEmpty {
            Menu("Move to Track") {
                ForEach(others) { t in Button(t.name) { model.moveClip(clip.id, to: clip.start, toTrack: t.id, snapTolerance: 0) } }
            }
        }
    }

    private var movableTracks: [Track]? {
        guard clip.link == nil, !track.onSourceClock, let tl = model.timeline else { return nil }
        return tl.tracks.filter { $0.kind == track.kind && $0.id != track.id && !$0.isLocked && !$0.onSourceClock }
    }
}

// MARK: - Keys and formatting

/// Holds the key-catching view so a click in the timeline can give it keyboard focus.
@MainActor
final class TimelineFocus: ObservableObject {
    weak var view: NSView?
    func focus() { if let v = view { v.window?.makeFirstResponder(v) } }
}

/// An invisible view that takes key presses while the timeline has focus (so S, J/K/L, I/O, M and ⌫ never reach a
/// text field, and typing in one never edits the timeline).
struct KeyCatcher: NSViewRepresentable {
    let focus: TimelineFocus
    let onKey: (NSEvent) -> Bool

    final class V: NSView {
        var onKey: ((NSEvent) -> Bool)?
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with e: NSEvent) { if onKey?(e) != true { super.keyDown(with: e) } }
    }

    func makeNSView(context: Context) -> V {
        let v = V()
        v.onKey = onKey
        focus.view = v
        return v
    }

    func updateNSView(_ v: V, context: Context) {
        v.onKey = onKey
        focus.view = v
    }
}

enum CutFormat {
    static func time(_ t: Double) -> String {
        let s = max(0, t)
        return String(format: "%d:%05.2f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }

    static func ruler(_ t: Double) -> String {
        let s = Int(t.rounded())
        if t < 60, abs(t - t.rounded()) > 1e-6 { return String(format: "%.1fs", t) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Seconds between labelled ticks, so labels are about 80 points apart.
    static func tickStep(_ px: Double) -> Double {
        let steps = [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        return steps.first { $0 * px >= 80 } ?? 600
    }
}

// MARK: - Headless snapshot

/// `Booth render-cutting-room <project.json> <out.png> [selected clip id] [px per second]`: the timeline (and the
/// inspector for a selected clip) drawn without the app, once thumbnails and waveforms are made.
@MainActor
enum CuttingRoomSnapshot {
    static func run(_ a: [String]) {
        guard a.count >= 2 else { print("usage: Booth render-cutting-room <project.json> <out.png> [clip id] [px/s]"); exit(2) }
        do {
            let d = JSONDecoder()
            d.dateDecodingStrategy = .iso8601
            let p = try d.decode(Project.self, from: Data(contentsOf: URL(fileURLWithPath: a[0])))
            let model = CuttingRoomModel(project: p)
            if a.count > 2, !a[2].isEmpty { model.selection = [a[2]] }
            if a.count > 3, let px = Double(a[3]) { model.pxPerSecond = px }
            model.time = p.timeline.duration * 0.42
            let tracks = CuttingTimeline.displayOrder(p.timeline)
            let width = CGFloat(p.timeline.duration + 1) * CGFloat(model.pxPerSecond)
            // Ask for every thumbnail strip and waveform, then give the background work time to finish.
            for t in p.timeline.tracks {
                for c in t.clips {
                    guard let s = p.timeline.source(c.source) else { continue }
                    _ = MediaPreviews.shared.thumbnail(s.url(in: p.dir), at: 0, duration: s.duration ?? 10)
                    _ = MediaPreviews.shared.envelope(s.url(in: p.dir))
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(6))
            let view = HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: CuttingTimeline.rulerHeight)
                    ForEach(tracks) { t in
                        TrackHeader(model: model, track: t).frame(height: CuttingTimeline.height(t))
                        Divider()
                    }
                }
                .frame(width: CuttingTimeline.headerWidth)
                Divider()
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        Ruler(model: model, width: width)
                        ForEach(tracks) { t in
                            Lane(model: model, track: t, width: width).frame(height: CuttingTimeline.height(t))
                            Divider()
                        }
                    }
                    Playhead(model: model)
                }
                .frame(width: width, alignment: .topLeading)
                Divider()
                CuttingInspectorContent(model: model).frame(width: 300)
            }
            .fixedSize(horizontal: true, vertical: true)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, .dark)
            let r = ImageRenderer(content: view)
            r.scale = 2
            guard let img = r.cgImage else { print("error: nothing rendered"); exit(1) }
            let url = URL(fileURLWithPath: a[1])
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { exit(1) }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
            print(url.path)
            exit(0)
        } catch {
            print("error: \(error.localizedDescription)")
            exit(1)
        }
    }
}
