import Foundation

// A project's transcript for editing by text and for captions. Stage transcribes a recording's own audio, so its
// words are on the recording clock and survive cuts; they reach the timeline through the picture track's clips.

struct Transcript: Codable, Hashable {
    static let documentKey = "transcript"

    /// Words with times on `clock`.
    var words: [TimedWord]
    /// "recording" (a Stage recording's clock: map through the picture track) or "timeline".
    var clock = "recording"
    var made = Date()

    static func of(_ p: Project) -> Transcript? { p.document(documentKey, as: Transcript.self) }
    static func save(_ t: Transcript, to p: inout Project) { try? p.setDocument(documentKey, t) }

    /// The words on the timeline: recording-clock words mapped through the picture track (words in cut stretches
    /// are dropped), timeline words as they are.
    func timelineWords(_ timeline: Timeline) -> [TimedWord] {
        guard clock == "recording" else { return words }
        let map = TimeMap(track: timeline.track(role: TrackRole.picture) ?? timeline.tracks(.video).first)
        guard !map.pieces.isEmpty else { return words }
        return words.compactMap { w in
            guard let s = map.timeline(w.s).first,
                  let piece = map.pieces.first(where: { $0.start <= s + 1e-9 && s < $0.end }) else { return nil }
            var x = w
            x.s = s
            x.e = min(piece.end, piece.start + (w.e - piece.sourceIn) / piece.speed)
            return x
        }
    }

    /// The file the picture plays (its first clip's source), for transcribing a project that isn't a recording.
    static func pictureSourceURL(_ p: Project) -> URL? {
        let track = p.timeline.track(role: TrackRole.picture) ?? p.timeline.tracks(.video).first
        guard let id = track?.clips.first?.source, let src = p.timeline.source(id) else { return nil }
        return src.url(in: p.dir)
    }

    /// Transcribe a media file's own sound onto its own clock (the picture's source clock).
    static func transcribe(media url: URL) async throws -> [TimedWord] {
        let audio = try await VideoAudio.decode(url, rate: 16000)
        let words = try TranscriptionService.words(audio)
        guard !words.isEmpty else { throw LineImport.ImportError.noSpeech }
        return words
    }

    /// Transcribe a recording's voice (the mic, else system audio) onto the recording clock.
    static func transcribe(recording url: URL) async throws -> [TimedWord] {
        let doc = try RecordingDocument.load(url)
        for stream in ["mic", "system"] {
            guard let f = doc.file(stream) else { continue }
            let start = doc.manifest.streams[stream]?.start ?? 0
            let audio = f.pathExtension.lowercased() == "wav" ? try AudioIO.load(f) : try await VideoAudio.decode(f, rate: 16000)
            let words = try TranscriptionService.words(audio)
            return words.map { var w = $0; w.s += start; w.e += start; return w }
        }
        throw LineImport.ImportError.noSpeech
    }
}

/// Handing a finished video from one mode to Booth for voicing.
enum Handoff {
    /// Lines for re-voicing: the project's transcript on the timeline if it has one, else a transcription of the
    /// mode's mix (empty when there's no speech or no whisper).
    static func lines(for job: ExportJob) async -> [ScriptLine] {
        let p = job.project
        var words = Transcript.of(p)?.timelineWords(p.timeline) ?? []
        if words.isEmpty, TranscriptionService.isAvailable, let mix = try? job.compositor.renderAudio(p, rate: 16000) {
            words = (try? TranscriptionService.words(mix)) ?? []
        }
        return words.isEmpty ? [] : TranscriptionService.lines(words, duration: p.timeline.duration)
    }

    /// Render `job` as an H.264 MP4 into the exports folder and open it in Booth as a new project, with lines
    /// drafted from what was said. Stage calls this for "Voice it in Booth"; Cutting Room can do the same.
    @MainActor
    static func sendToBooth(_ job: ExportJob, state: AppState, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let p = job.project
        let url = MediaLibrary.exports.appendingPathComponent("\(p.id)-for-voiceover.mp4")
        var s = FinishSettings.of(p).export
        s.format = .h264
        s.burnCaptions = false
        s.captionsSidecar = .none
        try await ExportService.export(job, settings: s, to: url, progress: progress)
        let lines = await lines(for: job)
        try await state.newProject(video: url, title: "\(p.title) (voice-over)", lines: lines)
    }
}
