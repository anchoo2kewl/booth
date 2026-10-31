import Foundation

// Editing a timeline: split, trim, delete (with or without ripple), close gaps, move, speed, freeze frames, markers.
// Every operation is a pure function of the timeline, so AppState.updateTimeline makes each one a single undo step,
// and the same operations run headless (MCP, tests).
//
// Rules shared by every edit:
// - Clips with the same `link` (a recording's screen, camera, mic and system audio) are edited together.
// - Locked tracks are never touched.
// - Tracks on the source clock (Stage's zoom and layout segments) are never shifted or cut: their times are
//   recording seconds, so they follow the content through `TimeMap` whatever happens to the picture.
// - A ripple edit shifts what comes after it on the edited tracks, on tracks linked to them, and on every text,
//   overlay and timeline-clock effect track, so captions and callouts stay on the content they belong to.

extension Clip {
    /// A frame held still: the clip plays one source frame for its whole length.
    static let freezeSpeed = 1e-6
    var isFreeze: Bool { speed < 0.001 }
    /// Seconds of source the clip plays.
    var sourceLength: Double { isFreeze ? 0 : duration * speed }
}

/// Where each moment of a recording appears on the timeline, from the main picture track's clips.
struct TimeMap {
    struct Piece: Hashable {
        var start: TimelineTime
        var end: TimelineTime
        var sourceIn: Double
        var speed: Double
        var sourceOut: Double { sourceIn + (end - start) * speed }
    }

    var pieces: [Piece]

    init(track: Track?) {
        pieces = (track?.clips ?? []).filter(\.enabled).sorted { $0.start < $1.start }
            .map { Piece(start: $0.start, end: $0.end, sourceIn: $0.sourceIn, speed: $0.speed) }
    }

    /// The map for a project's picture: the picture track (or Stage's screen track).
    init(_ timeline: Timeline) {
        self.init(track: timeline.track(role: TrackRole.picture) ?? timeline.track(role: "stage.screen"))
    }

    /// One piece, timeline = source (a recording that hasn't been edited).
    var isIdentity: Bool {
        pieces.count == 1 && abs(pieces[0].start) < 1e-9 && abs(pieces[0].sourceIn) < 1e-9 && abs(pieces[0].speed - 1) < 1e-9
    }

    /// The source time showing at timeline time `t`, if any.
    func source(at t: TimelineTime) -> Double? {
        guard let p = pieces.last(where: { $0.start <= t && t < $0.end }) else { return nil }
        return p.sourceIn + (t - p.start) * p.speed
    }

    /// Like `source(at:)`, but a time in a gap snaps to the nearest piece edge.
    func nearestSource(at t: TimelineTime) -> Double {
        if let s = source(at: t) { return s }
        var best: (d: Double, s: Double)?
        for p in pieces {
            for (edge, s) in [(p.start, p.sourceIn), (p.end, p.sourceOut)] {
                let d = abs(edge - t)
                if best == nil || d < best!.d { best = (d, s) }
            }
        }
        return best?.s ?? t
    }

    /// Every timeline time at which source time `s` plays (none if it was cut, several if it's used twice).
    func timeline(_ s: Double) -> [TimelineTime] {
        pieces.compactMap { p in
            guard p.speed > 0.001, s >= p.sourceIn, s < p.sourceOut else { return nil }
            return p.start + (s - p.sourceIn) / p.speed
        }
    }

    /// Where the source span `a…b` shows on the timeline: one range per piece that plays some of it.
    func ranges(source a: Double, _ b: Double) -> [ClosedRange<TimelineTime>] {
        pieces.compactMap { p in
            guard p.speed > 0.001 else { return nil }
            let lo = max(a, p.sourceIn), hi = min(b, p.sourceOut)
            guard hi > lo else { return nil }
            return (p.start + (lo - p.sourceIn) / p.speed)...(p.start + (hi - p.sourceIn) / p.speed)
        }
    }
}

enum TimelineEdit {
    static let minimumLength = 1.0 / 60

    enum Edge { case start, end }

    struct Ref: Hashable { var track: Int; var clip: Int }

    // MARK: Finding clips

    static func find(_ tl: Timeline, _ clipID: String) -> Ref? {
        for (i, t) in tl.tracks.enumerated() {
            if let j = t.clips.firstIndex(where: { $0.id == clipID }) { return Ref(track: i, clip: j) }
        }
        return nil
    }

    /// The clip and every clip linked to it, on unlocked tracks.
    static func group(_ tl: Timeline, _ clipID: String) -> [Ref] {
        guard let r = find(tl, clipID) else { return [] }
        let c = tl.tracks[r.track].clips[r.clip]
        guard !tl.tracks[r.track].isLocked else { return [] }
        guard let link = c.link else { return [r] }
        var out: [Ref] = []
        for (i, t) in tl.tracks.enumerated() where !t.isLocked {
            for (j, k) in t.clips.enumerated() where k.link == link { out.append(Ref(track: i, clip: j)) }
        }
        return out
    }

    /// Ids of the clip and its linked clips.
    static func groupIDs(_ tl: Timeline, _ clipIDs: [String]) -> Set<String> {
        Set(clipIDs.flatMap { id in group(tl, id).map { tl.tracks[$0.track].clips[$0.clip].id } })
    }

    /// Tracks a ripple edit on `trackIndices` moves: those tracks, plus every text, overlay and timeline-clock effect
    /// track (captions and callouts follow the content), minus locked and source-clock tracks.
    static func rippleTracks(_ tl: Timeline, _ trackIndices: Set<Int>) -> Set<Int> {
        var out = trackIndices
        for (i, t) in tl.tracks.enumerated() where [.text, .overlay, .effect].contains(t.kind) { out.insert(i) }
        return out.filter { !tl.tracks[$0].isLocked && !tl.tracks[$0].onSourceClock }
    }

    // MARK: Split

    /// Split at `t` every clip in `only` (and its linked clips) that spans it, or, with `only` nil, every clip on
    /// every unlocked timeline-clock track. Returns the ids of the new right-hand pieces.
    @discardableResult
    static func split(_ tl: inout Timeline, at t: TimelineTime, only: [String]? = nil) -> [String] {
        let targets = only.map { groupIDs(tl, $0) }
        var created: [String] = []
        for i in tl.tracks.indices where !tl.tracks[i].isLocked && !tl.tracks[i].onSourceClock {
            var out: [Clip] = []
            for c in tl.tracks[i].clips {
                guard c.start + minimumLength / 2 < t, t < c.end - minimumLength / 2,
                      targets == nil || targets!.contains(c.id) else { out.append(c); continue }
                let (l, r) = cut(c, at: t)
                out.append(l); out.append(r)
                created.append(r.id)
            }
            tl.tracks[i].clips = out
        }
        return created
    }

    /// One clip as two at `t`. The right piece gets a derived id and link (so linked pieces stay linked to each
    /// other), and its keyframes move to its own clock.
    static func cut(_ c: Clip, at t: TimelineTime) -> (Clip, Clip) {
        var l = c, r = c
        l.end = t
        r.start = t
        r.sourceIn = c.isFreeze ? c.sourceIn : c.sourceTime(t)
        let tag = String(format: "%.4f", t)
        r.id = "\(c.id)@\(tag)"
        r.link = c.link.map { "\($0)@\(tag)" }
        r.effects = c.effects.map { shiftKeyframes($0, by: -(t - c.start)) }
        return (l, r)
    }

    /// Keyframes (clip-relative) inside `lo…hi` go; later ones move back by the gap.
    static func dropKeyframes(_ effects: [EffectInstance], from lo: Double, to hi: Double) -> [EffectInstance] {
        effects.map { e in
            var e = e
            for (k, p) in e.params {
                let kept = p.keyframes.compactMap { f -> Keyframe<Double>? in
                    if f.t < lo { return f }
                    if f.t <= hi { return nil }
                    var g = f; g.t -= hi - lo; return g
                }
                e.params[k] = Param(keyframes: kept.isEmpty ? Array(p.keyframes.filter { $0.t < lo }.suffix(1)) : kept)
            }
            return e
        }
    }

    static func shiftKeyframes(_ effects: [EffectInstance], by dt: Double) -> [EffectInstance] {
        effects.map { e in
            var e = e
            for (k, p) in e.params { e.params[k] = Param(keyframes: p.keyframes.map { var f = $0; f.t += dt; return f }) }
            return e
        }
    }

    // MARK: Remove a range

    /// Take `a…b` out of the given tracks. Clips inside it go, clips across its edges are trimmed (or split in two),
    /// and with `ripple` everything after `b` moves left to close the hole (markers too).
    static func removeRange(_ tl: inout Timeline, _ a: TimelineTime, _ b: TimelineTime, tracks: Set<Int>, ripple: Bool) {
        guard b > a else { return }
        let d = b - a
        for i in tracks.sorted() where tl.tracks.indices.contains(i) {
            var out: [Clip] = []
            // A callout, line or effect segment that spans the whole cut stays one clip, shorter: two pieces would
            // show the same line twice, or play out and in animations back to back at the cut. Media and captions
            // split instead: their content is on their own clock, so each piece keeps its part.
            let shortensAcross = ripple && [.overlay, .effect, .text].contains(tl.tracks[i].kind)
                && tl.tracks[i].role != TrackRole.captions
            for c in tl.tracks[i].clips {
                if c.end <= a + 1e-9 { out.append(c); continue }
                if c.start >= b - 1e-9 {
                    out.append(ripple ? shifted(c, by: -d) : c); continue
                }
                if shortensAcross, c.source == nil, c.start < a - 1e-9, c.end > b + 1e-9 {
                    var x = c
                    x.end -= d
                    x.effects = c.effects.map { dropKeyframes($0, from: a - c.start, to: b - c.start) }
                    out.append(x); continue
                }
                if c.start < a - 1e-9 {
                    var l = c; l.end = a
                    if l.duration >= minimumLength / 2 { out.append(l) }
                }
                if c.end > b + 1e-9 {
                    var r = cut(c, at: b).1
                    if ripple { r = shifted(r, by: -d) }
                    if r.duration >= minimumLength / 2 { out.append(r) }
                }
            }
            tl.tracks[i].clips = out.sorted { $0.start < $1.start }
        }
        if ripple, var m = tl.markers {
            m.removeAll { $0.t >= a && $0.t < b }
            for k in m.indices where m[k].t >= b { m[k].t -= d }
            tl.markers = m
        }
        finish(&tl)
    }

    static func shifted(_ c: Clip, by d: Double) -> Clip {
        var c = c
        c.start += d; c.end += d
        return c
    }

    /// Move everything starting at or after `t` on `tracks` by `d` (markers too when `markers`).
    static func shift(_ tl: inout Timeline, after t: TimelineTime, by d: Double, tracks: Set<Int>, markers: Bool = true) {
        for i in tracks where tl.tracks.indices.contains(i) {
            for j in tl.tracks[i].clips.indices where tl.tracks[i].clips[j].start >= t - 1e-9 {
                tl.tracks[i].clips[j] = shifted(tl.tracks[i].clips[j], by: d)
            }
        }
        if markers, var m = tl.markers {
            for k in m.indices where m[k].t >= t - 1e-9 { m[k].t += d }
            tl.markers = m
        }
    }

    // MARK: Delete

    /// Delete clips (with their linked clips). With `ripple`, the time they took is removed from the timeline.
    static func delete(_ tl: inout Timeline, _ clipIDs: [String], ripple: Bool) {
        let ids = groupIDs(tl, clipIDs)
        guard !ids.isEmpty else { return }
        if ripple {
            // Remove each contiguous span the deleted clips covered, latest first so earlier times stay valid.
            var spans: [(Double, Double)] = []
            var trackSet = Set<Int>()
            for (i, t) in tl.tracks.enumerated() {
                for c in t.clips where ids.contains(c.id) { spans.append((c.start, c.end)); trackSet.insert(i) }
            }
            let tracks = rippleTracks(tl, trackSet)
            for (a, b) in merge(spans).reversed() {
                // Remove the deleted clips themselves outright (they may not cover the whole span on their track).
                removeRange(&tl, a, b, tracks: tracks, ripple: true)
            }
        } else {
            for i in tl.tracks.indices where !tl.tracks[i].isLocked { tl.tracks[i].clips.removeAll { ids.contains($0.id) } }
            finish(&tl)
        }
    }

    static func merge(_ spans: [(Double, Double)]) -> [(Double, Double)] {
        var out: [(Double, Double)] = []
        for s in spans.sorted(by: { $0.0 < $1.0 }) {
            if let last = out.last, s.0 <= last.1 + 1e-6 { out[out.count - 1].1 = max(last.1, s.1) } else { out.append(s) }
        }
        return out
    }

    // MARK: Close gaps

    /// Pack a track's clips from 0 with no gaps; linked clips on other tracks move with their partners.
    static func closeGaps(_ tl: inout Timeline, track i: Int) {
        guard tl.tracks.indices.contains(i), !tl.tracks[i].isLocked else { return }
        var cursor = 0.0
        var moves: [(link: String?, id: String, d: Double)] = []
        for c in tl.tracks[i].clips.sorted(by: { $0.start < $1.start }) {
            let d = cursor - c.start
            if abs(d) > 1e-9 { moves.append((c.link, c.id, d)) }
            cursor += c.duration
        }
        for m in moves {
            for (ti, t) in tl.tracks.enumerated() where !t.isLocked && !t.onSourceClock {
                for (cj, c) in t.clips.enumerated() where c.id == m.id || (m.link != nil && c.link == m.link) {
                    tl.tracks[ti].clips[cj] = shifted(c, by: m.d)
                }
            }
        }
        for ti in tl.tracks.indices { tl.tracks[ti].clips.sort { $0.start < $1.start } }
        finish(&tl, magnetic: false)
    }

    // MARK: Trim

    /// Move a clip's edge (and its linked clips' same edge) to `t`. The source bounds and a minimum length hold.
    /// With `ripple`, what follows moves by the change, so nothing opens or overlaps.
    static func trim(_ tl: inout Timeline, _ clipID: String, edge: Edge, to t: TimelineTime, ripple: Bool) {
        guard let r = find(tl, clipID) else { return }
        let c = tl.tracks[r.track].clips[r.clip]
        var d = edge == .start ? t - c.start : t - c.end
        // Clamp the change so every clip in the group stays valid.
        let refs = group(tl, clipID)
        for g in refs {
            let k = tl.tracks[g.track].clips[g.clip]
            let srcDur = tl.source(k.source)?.duration
            if edge == .start {
                d = min(d, k.duration - minimumLength)
                if !k.isFreeze, k.source != nil { d = max(d, -k.sourceIn / k.speed) }
                if !ripple { d = max(d, -k.start) }
            } else {
                d = max(d, -(k.duration - minimumLength))
                if !k.isFreeze, k.source != nil, let srcDur { d = min(d, (srcDur - k.sourceOut) / k.speed) }
            }
        }
        guard abs(d) > 1e-9 else { return }
        let oldEnd = refs.map { tl.tracks[$0.track].clips[$0.clip].end }.max() ?? c.end
        for g in refs {
            var k = tl.tracks[g.track].clips[g.clip]
            if edge == .start {
                if !k.isFreeze { k.sourceIn += d * k.speed }
                k.effects = k.effects.map { shiftKeyframes($0, by: -d) }
                if ripple { k.end -= d } else { k.start += d }
            } else {
                k.end += d
            }
            tl.tracks[g.track].clips[g.clip] = k
        }
        if ripple {
            let tracks = rippleTracks(tl, Set(refs.map(\.track)))
            let ids = Set(refs.map { tl.tracks[$0.track].clips[$0.clip].id })
            let delta = edge == .start ? -d : d
            for i in tracks {
                for j in tl.tracks[i].clips.indices where !ids.contains(tl.tracks[i].clips[j].id) && tl.tracks[i].clips[j].start >= oldEnd - 1e-9 {
                    tl.tracks[i].clips[j] = shifted(tl.tracks[i].clips[j], by: delta)
                }
            }
            if var m = tl.markers {
                for k in m.indices where m[k].t >= oldEnd - 1e-9 { m[k].t += delta }
                tl.markers = m
            }
        }
        finish(&tl)
    }

    // MARK: Move

    /// Move clips (with their linked clips) by `d`, never before 0. A single unlinked clip can change track
    /// (to one of the same kind) with `toTrack`.
    static func move(_ tl: inout Timeline, _ clipIDs: [String], by d: Double, toTrack: String? = nil) {
        let ids = groupIDs(tl, clipIDs)
        var d = d
        for t in tl.tracks where !t.isLocked { for c in t.clips where ids.contains(c.id) { d = max(d, -c.start) } }
        for i in tl.tracks.indices where !tl.tracks[i].isLocked {
            for j in tl.tracks[i].clips.indices where ids.contains(tl.tracks[i].clips[j].id) {
                tl.tracks[i].clips[j] = shifted(tl.tracks[i].clips[j], by: d)
            }
        }
        if let toTrack, clipIDs.count == 1, ids.count == 1, let r = find(tl, clipIDs[0]),
           let dest = tl.tracks.firstIndex(where: { $0.id == toTrack }), dest != r.track,
           tl.tracks[dest].kind == tl.tracks[r.track].kind, !tl.tracks[dest].isLocked {
            let c = tl.tracks[r.track].clips.remove(at: r.clip)
            tl.tracks[dest].clips.append(c)
        }
        for i in tl.tracks.indices { tl.tracks[i].clips.sort { $0.start < $1.start } }
        finish(&tl)
    }

    /// The nearest snap target within `tolerance` of `t` (clip edges, markers, the playhead), else `t`.
    static func snap(_ t: Double, targets: [Double], tolerance: Double) -> Double {
        guard let best = targets.min(by: { abs($0 - t) < abs($1 - t) }), abs(best - t) <= tolerance else { return t }
        return best
    }

    /// Clip edges (excluding `excluding`), markers and 0, for snapping.
    static func snapTargets(_ tl: Timeline, excluding: Set<String> = [], playhead: Double? = nil) -> [Double] {
        var out: [Double] = [0]
        for t in tl.tracks where !t.onSourceClock { for c in t.clips where !excluding.contains(c.id) { out.append(c.start); out.append(c.end) } }
        out += (tl.markers ?? []).map(\.t)
        if let playhead { out.append(playhead) }
        return out
    }

    // MARK: Speed

    static let speedRange = 0.25...4.0

    /// Play a clip (and its linked clips) at `speed` source seconds per timeline second. The clip keeps its start
    /// and source range; its length changes, and what follows moves by the change.
    static func setSpeed(_ tl: inout Timeline, _ clipID: String, _ speed: Double) {
        let s = min(max(speed, speedRange.lowerBound), speedRange.upperBound)
        let refs = group(tl, clipID)
        guard let first = refs.first else { return }
        let c0 = tl.tracks[first.track].clips[first.clip]
        guard !c0.isFreeze else { return }
        let oldEnd = refs.map { tl.tracks[$0.track].clips[$0.clip].end }.max() ?? c0.end
        var newEnd = oldEnd
        for g in refs {
            var k = tl.tracks[g.track].clips[g.clip]
            let len = k.sourceLength
            k.speed = s
            k.end = k.start + len / s
            newEnd = max(newEnd == oldEnd ? k.end : newEnd, k.end)
            tl.tracks[g.track].clips[g.clip] = k
        }
        newEnd = refs.map { tl.tracks[$0.track].clips[$0.clip].end }.max() ?? newEnd
        let ids = Set(refs.map { tl.tracks[$0.track].clips[$0.clip].id })
        let d = newEnd - oldEnd
        for i in rippleTracks(tl, Set(refs.map(\.track))) {
            for j in tl.tracks[i].clips.indices where !ids.contains(tl.tracks[i].clips[j].id) && tl.tracks[i].clips[j].start >= oldEnd - 1e-9 {
                tl.tracks[i].clips[j] = shifted(tl.tracks[i].clips[j], by: d)
            }
        }
        if var m = tl.markers {
            for k in m.indices where m[k].t >= oldEnd - 1e-9 { m[k].t += d }
            tl.markers = m
        }
        finish(&tl)
    }

    // MARK: Freeze and extend

    /// Hold the frame at `t` of a video clip for `duration`: the clip (and its links) splits at `t`, everything after
    /// moves right by `duration`, and a still of that frame fills the space. Linked sound is silent meanwhile.
    @discardableResult
    static func freeze(_ tl: inout Timeline, _ clipID: String, at t: TimelineTime, duration: Double) -> String? {
        guard let r = find(tl, clipID), tl.tracks[r.track].kind == .video else { return nil }
        let c = tl.tracks[r.track].clips[r.clip]
        guard t >= c.start, t <= c.end, duration > 0 else { return nil }
        let src = c.isFreeze ? c.sourceIn : min(c.sourceTime(t), c.sourceOut - 1.0 / 60)
        let refs = group(tl, clipID)
        let tracks = rippleTracks(tl, Set(refs.map(\.track)))
        if t > c.start + minimumLength / 2, t < c.end - minimumLength / 2 { split(&tl, at: t, only: [clipID]) }
        shift(&tl, after: t, by: duration, tracks: tracks)
        var still = c
        still.id = "\(c.id)-freeze-\(String(format: "%.4f", t))"
        still.start = t
        still.end = t + duration
        still.sourceIn = max(0, src)
        still.speed = Clip.freezeSpeed
        still.link = nil
        still.role = "freeze"
        still.effects = nil
        if let i = tl.tracks.firstIndex(where: { $0.id == tl.tracks[r.track].id }) {
            tl.tracks[i].clips.append(still)
            tl.tracks[i].clips.sort { $0.start < $1.start }
        }
        finish(&tl)
        return still.id
    }

    /// Hold a video clip's last frame for `duration` more.
    @discardableResult
    static func extendFrame(_ tl: inout Timeline, _ clipID: String, by duration: Double) -> String? {
        guard let r = find(tl, clipID) else { return nil }
        let c = tl.tracks[r.track].clips[r.clip]
        return freeze(&tl, clipID, at: c.end, duration: duration)
    }

    // MARK: Small edits

    static func setEnabled(_ tl: inout Timeline, _ clipIDs: [String], _ on: Bool) {
        let ids = groupIDs(tl, clipIDs)
        for i in tl.tracks.indices where !tl.tracks[i].isLocked {
            for j in tl.tracks[i].clips.indices where ids.contains(tl.tracks[i].clips[j].id) { tl.tracks[i].clips[j].enabled = on }
        }
    }

    /// Unlink a clip's sound from its picture, so they can be edited apart.
    static func separateAudio(_ tl: inout Timeline, _ clipID: String) {
        for g in group(tl, clipID) {
            var c = tl.tracks[g.track].clips[g.clip]
            c.link = tl.tracks[g.track].kind == .audio ? "\(c.id)-sound" : c.link.map { "\($0)-picture" }
            tl.tracks[g.track].clips[g.clip] = c
        }
    }

    @discardableResult
    static func addMarker(_ tl: inout Timeline, at t: TimelineTime, label: String = "") -> String {
        let m = Marker(id: "marker-\(String(format: "%.3f", t))-\(UUID().uuidString.prefix(4))", t: t, label: label)
        tl.markers = ((tl.markers ?? []) + [m]).sorted { $0.t < $1.t }
        return m.id
    }

    static func removeMarker(_ tl: inout Timeline, _ id: String) {
        tl.markers?.removeAll { $0.id == id }
        if tl.markers?.isEmpty == true { tl.markers = nil }
    }

    // MARK: After every edit

    /// Keep the magnetic main track packed and the timeline's length equal to its content.
    static func finish(_ tl: inout Timeline, magnetic: Bool = true) {
        if magnetic, tl.magnetic == true, let i = tl.tracks.firstIndex(where: { $0.role == TrackRole.picture }) {
            closeGaps(&tl, track: i)
            return
        }
        // The media sets the length. Callouts, lines and captions moved past the end don't stretch the video; a
        // timeline with no media at all takes its length from whatever it has.
        // Background music is looped and trimmed to the edit by AudioFinishing, so it follows the length rather than
        // setting it (otherwise a cut after adding music would leave the timeline as long as before).
        let live = tl.tracks.filter { !$0.onSourceClock && $0.kind != .effect && $0.role != TrackRoles.music }
        let media = live.filter { [.video, .audio].contains($0.kind) }.flatMap { $0.clips.map(\.end) }
        let ends = media.isEmpty ? live.flatMap { $0.clips.map(\.end) } : media
        if let m = ends.max(), m > 0 { tl.duration = m }
        if let i = tl.tracks.firstIndex(where: { $0.role == TrackRoles.music }) {
            for j in tl.tracks[i].clips.indices { tl.tracks[i].clips[j].start = 0; tl.tracks[i].clips[j].end = tl.duration }
        }
    }
}
