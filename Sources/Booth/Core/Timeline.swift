import Foundation

// The shared document model: a timeline of tracks holding clips that point into media sources.
// Every mode reads and edits the same timeline. Booth keeps its video on a picture track, its takes on a voice
// track and its lines on a script track; Stage and Cutting Room add their own tracks next to those.

/// Seconds on the timeline (the project's clock), as opposed to seconds into a source file.
typealias TimelineTime = Double

struct Timeline: Codable, Hashable {
    var sources: [MediaSource] = []
    /// Bottom to top: later video tracks draw over earlier ones; on an audio track, later clips win where they overlap.
    var tracks: [Track] = []
    /// The timeline's length. Booth sets it to the video's duration.
    var duration: TimelineTime = 0
    /// Named points on the timeline (in timeline time).
    var markers: [Marker]?
    /// Cutting Room's magnetic main track: the picture track stays packed from 0 with no gaps after every edit.
    var magnetic: Bool?

    func source(_ id: String?) -> MediaSource? { id.flatMap { id in sources.first { $0.id == id } } }
    func track(role: String) -> Track? { tracks.first { $0.role == role } }
    func tracks(_ kind: Track.Kind) -> [Track] { tracks.filter { $0.kind == kind } }

    /// Edit the track with `role`, creating it (appended on top) if it doesn't exist yet.
    mutating func withTrack<R>(role: String, kind: Track.Kind, name: String, _ edit: (inout Track) throws -> R) rethrows -> R {
        if let i = tracks.firstIndex(where: { $0.role == role }) { return try edit(&tracks[i]) }
        var t = Track(id: role, kind: kind, name: name, role: role, clips: [])
        let r = try edit(&t)
        tracks.append(t)
        return r
    }

    mutating func upsert(_ source: MediaSource) {
        if let i = sources.firstIndex(where: { $0.id == source.id }) { sources[i] = source } else { sources.append(source) }
    }

    /// Drop sources no clip refers to (keeping any in `keep`).
    mutating func pruneSources(keep: Set<String> = []) {
        let used = Set(tracks.flatMap { $0.clips.compactMap(\.source) }).union(keep)
        sources.removeAll { !used.contains($0.id) }
    }

    /// Every clip on every track whose time range contains `t`.
    func clips(at t: TimelineTime) -> [(track: Track, clip: Clip)] {
        tracks.flatMap { tr in tr.clips.filter { $0.enabled && $0.contains(t) }.map { (tr, $0) } }
    }
}

struct Track: Codable, Hashable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        /// Picture: screen, camera, imported video, images.
        case video
        /// Sound: voice takes, system audio, music.
        case audio
        /// Timed text: Booth's lines, captions.
        case text
        /// Things drawn over the picture: callouts, arrows, keystroke labels.
        case overlay
        /// Segments that change how other tracks render: zoom regions, camera layouts, cursor settings.
        case effect
    }

    var id: String
    var kind: Kind
    var name: String
    /// What the track is for, so a mode can find it again: "picture", "voice", "script", "zoom", …
    var role: String?
    var clips: [Clip]
    var muted: Bool?
    var hidden: Bool?
    /// Effects applied to everything on the track, in order.
    var effects: [EffectInstance]?
    /// Edits leave a locked track alone.
    var locked: Bool?
    /// The clock the track's clip times are on. nil = timeline time. `Track.sourceClock` = seconds of the recording
    /// the picture plays (Stage's zoom and layout segments): such clips are tied to the content, so cutting or
    /// speeding the picture moves them with it, and they're shown on the timeline through `TimeMap`.
    var clock: String?

    static let sourceClock = "source"

    var isMuted: Bool { muted ?? false }
    var isLocked: Bool { locked ?? false }
    var onSourceClock: Bool { clock == Self.sourceClock }
}

/// A named point on the timeline.
struct Marker: Codable, Hashable, Identifiable {
    var id: String
    var t: TimelineTime
    var label: String = ""
}

/// A piece of a source placed on the timeline, or (for text/effect tracks) a timed span with its own content.
struct Clip: Codable, Hashable, Identifiable {
    var id: String
    /// The MediaSource this clip plays, if any.
    var source: String?
    /// Seconds into the source where the clip begins.
    var sourceIn: Double = 0
    /// Where the clip sits on the timeline. Stored as start and end (not a duration) so edges never drift.
    var start: TimelineTime
    var end: TimelineTime
    /// Source seconds per timeline second (2 = twice as fast).
    var speed: Double = 1
    var enabled: Bool = true
    var label: String?
    /// Mode-specific meaning, e.g. a Booth take's "full" / "line" / "words".
    var role: String?
    var created: Date?
    /// Text and caption clips.
    var text: TextBody?
    /// Effect-segment settings (zoom scale, layout, …) and anything else a mode keeps per clip.
    var params: [String: JSONValue]?
    var effects: [EffectInstance]?
    /// Clips with the same link move, split, cut and change speed together (a recording's screen, camera, mic and
    /// system audio). nil = not linked.
    var link: String?

    var duration: Double { end - start }
    var sourceOut: Double { sourceIn + duration * speed }
    func contains(_ t: TimelineTime) -> Bool { t >= start && t < end }
    /// The source time playing at timeline time `t`.
    func sourceTime(_ t: TimelineTime) -> Double { sourceIn + (t - start) * speed }
}

/// The content of a text clip. Booth's lines carry their number, the text as the .md last had it, and an
/// on-screen note.
struct TextBody: Codable, Hashable {
    var text: String
    var original: String?
    var note: String?
    var number: Int?
}

/// Well-known track roles.
enum TrackRole {
    /// The picture being voiced or edited (Booth: the silent video).
    static let picture = "picture"
    /// Booth's recorded takes. Later clips cover earlier ones.
    static let voice = "voice"
    /// Booth's timed lines.
    static let script = "script"
    /// Captions made from speech.
    static let captions = "captions"
}
