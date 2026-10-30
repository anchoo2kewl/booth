import Foundation

// Services every mode shares: transcription, undo, media folders.

/// Speech to words (whisper.cpp, word timings tightened against the audio), and words to lines or captions.
enum TranscriptionService {
    static var isAvailable: Bool { Transcriber.cliURL != nil && Transcriber.modelURL != nil }

    static func words(_ audio: AudioBuffer) throws -> [TimedWord] { try Transcriber.words(audio) }

    /// Words spoken in a media file's first audio track.
    static func words(ofMedia url: URL) async throws -> [TimedWord] {
        try Transcriber.words(try await VideoAudio.decode(url, rate: 16000))
    }

    /// Words grouped into readable lines: a break at each pause, at sentence ends, and before a line gets long.
    static func lines(_ words: [TimedWord], duration: Double) -> [ScriptLine] {
        LineImport.fromWords(words, duration: duration)
    }

    /// A captions track made from words.
    static func captionTrack(_ words: [TimedWord], duration: Double) -> Track {
        let clips = lines(words, duration: duration).map {
            Clip(id: UUID().uuidString, start: $0.start, end: $0.finish, text: TextBody(text: $0.text, number: $0.n))
        }
        return Track(id: TrackRole.captions, kind: .text, name: "Captions", role: TrackRole.captions, clips: clips)
    }
}

/// Undo and redo over snapshots of a value (Booth snapshots the project's timeline).
final class UndoStack<State> {
    private var undos: [(State, String)] = []
    private var redos: [(State, String)] = []
    let limit: Int

    init(limit: Int = 200) { self.limit = limit }

    var canUndo: Bool { !undos.isEmpty }
    var canRedo: Bool { !redos.isEmpty }
    var undoName: String? { undos.last?.1 }
    var redoName: String? { redos.last?.1 }

    /// Remember `state` (the value before an edit) under `name`.
    func push(_ state: State, _ name: String) {
        undos.append((state, name))
        if undos.count > limit { undos.removeFirst(undos.count - limit) }
        redos.removeAll()
    }

    /// Step back: returns the state to restore, given the current one (kept for redo).
    func undo(current: State) -> State? {
        guard let (s, name) = undos.popLast() else { return nil }
        redos.append((current, name))
        return s
    }

    func redo(current: State) -> State? {
        guard let (s, name) = redos.popLast() else { return nil }
        undos.append((current, name))
        return s
    }

    func clear() { undos.removeAll(); redos.removeAll() }
}

/// Folders for media the modes make: Stage's recordings, Cutting Room's exports.
enum MediaLibrary {
    static var root: URL { folder("") }
    static var recordings: URL { folder("Recordings") }
    static var exports: URL { folder("Exports") }

    private static func folder(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Booth", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
