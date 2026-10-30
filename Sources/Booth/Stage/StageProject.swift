import Foundation

/// Stage's tracks, and how a recording lands on a project's timeline.
///
/// A recording is one `.recording` MediaSource (the `.boothrec` folder) plus a source per stream file. Every clip made
/// from it carries `params.recording` = that folder source's id and `params.stream` = screen/camera/mic/system, so the
/// compositor can find the events (cursor, clicks) for a screen clip. Streams are placed by their `start` on the
/// recording clock, so camera, mic and system audio line up with the screen.
enum StageTrack {
    static let screen = "stage.screen"
    static let camera = "stage.camera"
    static let mic = "stage.mic"
    static let system = "stage.system"
}

extension Project {
    /// Recordings this project holds, newest first.
    var recordings: [(source: MediaSource, manifest: RecordingManifest?)] {
        timeline.sources.filter { $0.kind == .recording }
            .map { ($0, try? RecordingFormat.readManifest($0.url(in: dir))) }
            .sorted { ($0.manifest?.created ?? .distantPast) > ($1.manifest?.created ?? .distantPast) }
    }

    /// Put a recording (already inside this project's folder) on the timeline at `at`. With `asPicture`, its screen
    /// becomes the project's picture (what Booth voices); otherwise it goes on Stage's screen track.
    mutating func addRecording(_ bundle: URL, manifest m: RecordingManifest, at: TimelineTime = 0, asPicture: Bool) {
        let rel = bundle.path.hasPrefix(dir.path + "/") ? String(bundle.path.dropFirst(dir.path.count + 1)) : bundle.path
        let isRelative = rel != bundle.path
        let recID = "rec-\(m.id)"
        timeline.upsert(MediaSource(id: recID, kind: .recording, path: rel, relative: isRelative ? true : nil, duration: m.duration,
                                    hasVideo: true, hasAudio: m.streams["mic"] != nil || m.streams["system"] != nil,
                                    width: m.source.pixelSize.first, height: m.source.pixelSize.last,
                                    metadata: ["source": .string(m.source.kind), "scale": .number(m.source.scale)]))

        func place(_ stream: RecordingFormat.Stream, kind: MediaSource.Kind, track role: String, trackKind: Track.Kind, name: String) {
            guard let s = m.stream(stream) else { return }
            let srcID = "\(recID)-\(stream.rawValue)"
            let dur = s.duration ?? m.duration
            var src = MediaSource(id: srcID, kind: kind, path: "\(rel)/\(s.file)", relative: isRelative ? true : nil, duration: dur,
                                  hasVideo: kind == .video, hasAudio: kind == .audio, frameRate: s.fps,
                                  metadata: ["recording": .string(recID), "stream": .string(stream.rawValue)])
            if stream == .screen { src.width = m.source.pixelSize.first; src.height = m.source.pixelSize.last }
            timeline.upsert(src)
            // A stream that began before the first screen frame (camera, mic) skips its lead-in rather than
            // landing at a negative timeline time.
            let offset = s.start ?? 0, skip = max(0, -offset)
            let start = at + max(0, offset)
            let clip = Clip(id: srcID, source: srcID, sourceIn: skip, start: start, end: min(at + m.duration, start + max(0.01, dur - skip)), label: m.id, role: stream.rawValue,
                            created: m.created,
                            params: ["recording": .string(recID), "stream": .string(stream.rawValue)], link: recID)
            timeline.withTrack(role: role, kind: trackKind, name: name) { t in
                t.clips.removeAll { $0.id == clip.id }
                t.clips.append(clip)
                t.clips.sort { $0.start < $1.start }
            }
        }

        if asPicture, let s = m.stream(.screen) {
            videoDuration = max(s.duration ?? m.duration, 0.1)
            videoPath = bundle.appendingPathComponent(s.file).path
            if let i = timeline.tracks.firstIndex(where: { $0.role == TrackRole.picture }), !timeline.tracks[i].clips.isEmpty {
                timeline.tracks[i].clips[0].params = ["recording": .string(recID), "stream": .string("screen")]
                timeline.tracks[i].clips[0].label = m.id
                timeline.tracks[i].clips[0].link = recID
            }
        } else {
            place(.screen, kind: .video, track: StageTrack.screen, trackKind: .video, name: "Screen")
        }
        place(.camera, kind: .video, track: StageTrack.camera, trackKind: .video, name: "Camera")
        place(.mic, kind: .audio, track: StageTrack.mic, trackKind: .audio, name: "Mic")
        place(.system, kind: .audio, track: StageTrack.system, trackKind: .audio, name: "System audio")
        timeline.duration = max(timeline.duration, at + m.duration)
    }
}

extension ProjectStore {
    /// A new project from a finished recording: the `.boothrec` folder moves into the project, and its screen becomes
    /// the picture, so Booth can voice it straight away and Cutting Room can edit it.
    static func create(recording bundle: URL, title: String? = nil) throws -> Project {
        let m = try RecordingFormat.readManifest(bundle)
        let base = title ?? "Recording \(m.id)"
        let id = uniqueID(slug(base))
        let dir = root.appendingPathComponent(id, isDirectory: true)
        let recDir = dir.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        let dest = recDir.appendingPathComponent(bundle.lastPathComponent, isDirectory: true)
        if bundle.standardizedFileURL != dest.standardizedFileURL { try FileManager.default.moveItem(at: bundle, to: dest) }
        var p = Project(id: id, title: base, scriptPath: nil, videoPath: dest.appendingPathComponent(RecordingFormat.Stream.screen.file).path,
                        referencePath: nil, videoDuration: max(m.duration, 0.1), lines: [])
        p.addRecording(dest, manifest: m, asPicture: true)
        try save(p)
        return p
    }

    /// Where a recording for `project` should be written while it's made.
    static func recordingsFolder(for project: Project?) -> URL {
        let dir = project.map { $0.dir.appendingPathComponent("recordings", isDirectory: true) } ?? MediaLibrary.recordings
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
