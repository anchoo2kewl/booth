import AVFoundation
import Foundation

// Making files from a project over MCP: a quick low-res preview (rendered while you wait), full exports as background
// jobs (poll with `job`), and the hand-off to Booth. Jobs live in this MCP process; each also writes its status to
// the project's .mcp/jobs folder so it can be read after a restart.

enum Produce {
    /// The compositor that finishes this project: Stage's look for recordings, Booth's voice-over (takes over the
    /// picture) when it has takes, the standard mix of every track otherwise.
    static func job(_ p: Project) throws -> ExportJob {
        let s = FinishSettings.of(p)
        let caps = Captions.read(p.timeline)
        if StageProject.isStage(p) {
            let comp = try StageCompositor.make(p)
            return ExportJob(project: p, compositor: comp, naturalSize: comp.outputSize, naturalFPS: StageProject.look(p).fps,
                             captions: caps, captionStyle: s.captionStyle)
        }
        if !p.passes.isEmpty {
            let vo = try VoiceOverCompositor.forProject(p)
            return ExportJob(project: p, compositor: vo, soundtrack: p.processedIsCurrent ? p.processedURL : nil,
                             naturalSize: vo.renderSize, captions: caps, captionStyle: s.captionStyle)
        }
        return ExportJob(project: p, compositor: StandardCompositor(), captions: caps, captionStyle: s.captionStyle)
    }

    /// The project cut down to `from…to` (not saved), for previews.
    static func range(_ p: Project, from: Double?, to: Double?) -> Project {
        var q = p
        let d = q.timeline.duration
        let a = max(0, from ?? 0), b = min(d, to ?? d)
        let tracks = Set(q.timeline.tracks.indices.filter { !q.timeline.tracks[$0].onSourceClock })
        if b < d - 0.01 { TimelineEdit.removeRange(&q.timeline, b, d, tracks: tracks, ripple: true) }
        if a > 0.01 { q.timeline.rippleDelete([0...a]) }
        q.videoDuration = q.timeline.duration
        return q
    }

    static func settings(_ a: [String: Any], base: ExportSettings) throws -> ExportSettings {
        var s = base
        if let f = a["format"] as? String {
            guard let fmt = ExportSettings.Format(rawValue: f) else {
                throw MCPError("format: \(ExportSettings.Format.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            s.format = fmt
        }
        if let h = a["height"] as? Int { s.height = h }
        if let v = MCPArgs.num(a["fps"]) { s.fps = v }
        if let q = a["quality"] as? String, let qq = ExportSettings.Quality(rawValue: q) { s.quality = qq }
        if let c = a["captions"] as? String, let sc = ExportSettings.Sidecar(rawValue: c) { s.captionsSidecar = sc }
        if let b = a["burn_captions"] as? Bool { s.burnCaptions = b }
        if let w = MCPArgs.num(a["gif_width"]) { s.gif.maxWidth = w }
        if let v = MCPArgs.num(a["gif_fps"]) { s.gif.fps = v }
        return s
    }

    // MARK: Jobs

    final class Job: @unchecked Sendable {
        let id: String
        let project: String
        let kind: String
        var progress = 0.0
        var state = "running"
        var output: [String] = []
        var detail: String?
        var error: String?
        let started = Date()
        var finished: Date?
        init(id: String, project: String, kind: String) { self.id = id; self.project = project; self.kind = kind }

        var summary: [String: Any] {
            var o: [String: Any] = ["id": id, "project": project, "kind": kind, "state": state, "progress": Produce.dec(progress, 2)]
            if !output.isEmpty { o["output"] = output }
            if let detail { o["detail"] = detail }
            if let error { o["error"] = error }
            o["seconds"] = Produce.dec((finished ?? Date()).timeIntervalSince(started), 1)
            return o
        }
    }

    /// A number that prints as written in JSON (no 11.199999999999999).
    static func dec(_ v: Double, _ places: Int) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.\(places)f", v)) }

    nonisolated(unsafe) static var jobs: [String: Job] = [:]
    static let lock = NSLock()

    static func start(_ p: Project, kind: String, _ work: @escaping @Sendable (Job) async throws -> Void) -> Job {
        let job = Job(id: "\(kind)-\(UUID().uuidString.prefix(6).lowercased())", project: p.id, kind: kind)
        lock.lock(); jobs[job.id] = job; lock.unlock()
        let statusDir = MCPCache.dir(p).appendingPathComponent("jobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: statusDir, withIntermediateDirectories: true)
        let statusURL = statusDir.appendingPathComponent("\(job.id).json")
        Task.detached {
            do {
                try await work(job)
                job.state = "done"
                job.progress = 1
            } catch {
                job.state = "failed"
                job.error = error.localizedDescription
            }
            job.finished = Date()
            if let d = try? JSONSerialization.data(withJSONObject: job.summary) { try? d.write(to: statusURL) }
        }
        return job
    }

    static func find(_ id: String) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        if let j = jobs[id] { return j.summary }
        // A job from an earlier MCP process: its last written status.
        for p in ProjectStore.list() {
            let u = p.dir.appendingPathComponent(".mcp/jobs/\(id).json")
            if let d = try? Data(contentsOf: u), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { return o }
        }
        return nil
    }

    static func export(_ p: Project, settings s: ExportSettings, to url: URL) throws -> Job {
        let job = try job(p)
        return start(p, kind: "export") { j in
            let urls = try await ExportService.export(job, settings: s, to: url) { f in j.progress = f }
            j.output = urls.map(\.path)
            j.detail = try? await describe(url)
        }
    }

    /// Render the edit, then make a Booth project from it with lines drafted from what was said.
    static func sendToBooth(_ p: Project) throws -> Job {
        let job = try job(p)
        return start(p, kind: "booth") { j in
            let url = MediaLibrary.exports.appendingPathComponent("\(p.id)-for-voiceover.mp4")
            var s = FinishSettings.of(p).export
            s.format = .h264
            s.burnCaptions = false
            s.captionsSidecar = .none
            _ = try await ExportService.export(job, settings: s, to: url) { f in j.progress = f * 0.9 }
            let lines = await Handoff.lines(for: job)
            let made = try await ProjectStore.create(video: url, title: "\(p.title) (voice-over)", lines: lines)
            j.output = [url.path]
            j.detail = "Booth project \(made.id) with \(lines.count) drafted lines"
        }
    }

    /// "12.50 s · 1920×1080 · 60 fps · h264+aac · 4.2 MB"
    static func describe(_ url: URL) async throws -> String {
        let a = AVURLAsset(url: url)
        let d = try await a.load(.duration).seconds
        var parts = [String(format: "%.2f s", d)]
        if let v = try await a.loadTracks(withMediaType: .video).first {
            let s = try await v.load(.naturalSize)
            let r = try await v.load(.nominalFrameRate)
            parts.append("\(Int(s.width))×\(Int(s.height))")
            parts.append(String(format: "%.0f fps", r))
        }
        let audio = try await a.loadTracks(withMediaType: .audio).count
        parts.append(audio > 0 ? "audio" : "no audio")
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        parts.append(String(format: "%.1f MB", Double(bytes) / 1_048_576))
        return parts.joined(separator: " · ")
    }
}
