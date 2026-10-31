import Foundation

// Long work the app is doing (motion picture renders, exports), in one place so the toolbar can show it: what's
// running, how far along, how long is left, and what finished or failed. Picture renders are queued here and run
// one at a time inside the app, whoever asked (the Board editor, the CLI, the MCP server over the control
// socket), so rendering never needs a second Booth process (which would stop the app from opening).
@MainActor
final class Jobs: ObservableObject {
    static let shared = Jobs()

    enum Status: String { case queued, running, done, failed, cancelled }

    final class Job: ObservableObject, Identifiable {
        let id: String
        let kind: String          // "Picture", "Export"
        let title: String         // the project's name
        let detail: String
        @Published var status: Status = .queued
        @Published var progress: Double = 0
        @Published var error: String?
        var started: Date?
        var finished: Date?
        var output: URL?
        fileprivate var cancelAction: (() -> Void)?
        fileprivate var waiters: [CheckedContinuation<Void, Never>] = []

        init(kind: String, title: String, detail: String) {
            id = String(UUID().uuidString.prefix(8)).lowercased()
            self.kind = kind
            self.title = title
            self.detail = detail
        }

        var active: Bool { status == .queued || status == .running }

        /// Seconds left, from the pace so far (nil until there's enough to go on).
        var remaining: Double? {
            guard status == .running, let s = started, progress > 0.02 else { return nil }
            let spent = Date().timeIntervalSince(s)
            return spent / progress * (1 - progress)
        }

        func cancel() { cancelAction?() }

        var summary: [String: Any] {
            var o: [String: Any] = ["id": id, "kind": kind, "title": title, "status": status.rawValue,
                                    "progress": (progress * 1000).rounded() / 1000]
            if !detail.isEmpty { o["detail"] = detail }
            if let r = remaining { o["remaining"] = Int(r.rounded()) }
            if let e = error { o["error"] = e }
            if let u = output { o["output"] = u.path }
            return o
        }
    }

    @Published private(set) var list: [Job] = []
    /// Set by the app so a finished render shows up in the open project.
    weak var state: AppState?
    private var queue: [(Job, String)] = []
    private var runner: Task<Void, Never>?

    var active: [Job] { list.filter(\.active) }
    /// The running job's progress, for the toolbar.
    var current: Job? { list.first { $0.status == .running } ?? list.first { $0.status == .queued } }

    func job(_ id: String) -> Job? { list.first { $0.id == id } }

    func clearFinished() { list.removeAll { !$0.active } }

    // MARK: Tracking work that runs elsewhere (exports)

    /// Register work already running; update `progress` and call `finish` on the job when it ends.
    func track(kind: String, title: String, detail: String = "", cancel: (() -> Void)? = nil) -> Job {
        let j = Job(kind: kind, title: title, detail: detail)
        j.status = .running
        j.started = Date()
        j.cancelAction = cancel
        list.insert(j, at: 0)
        return j
    }

    func finish(_ j: Job, error: Error? = nil, output: URL? = nil) {
        j.finished = Date()
        j.output = output
        if let error {
            let cancelled = error is CancellationError || (error as? ExportError).map { if case .cancelled = $0 { true } else { false } } == true
            j.status = cancelled ? .cancelled : .failed
            j.error = cancelled ? nil : error.localizedDescription
        } else {
            j.status = .done
            j.progress = 1
        }
        let w = j.waiters
        j.waiters = []
        w.forEach { $0.resume() }
        objectWillChange.send()
    }

    /// Wait until a job ends.
    func wait(_ j: Job) async {
        guard j.active else { return }
        await withCheckedContinuation { j.waiters.append($0) }
    }

    // MARK: Picture renders (queued, one at a time)

    /// Queue a render of a Board project's picture (skipped when it's up to date). Asking again for a project that's
    /// already queued or rendering returns that job.
    @discardableResult
    func renderPicture(_ projectID: String) -> Job {
        if let j = list.first(where: { $0.kind == "Picture" && $0.active && $0.title == projectID }) { return j }
        let j = Job(kind: "Picture", title: projectID, detail: "motion render")
        j.cancelAction = { [weak self, weak j] in
            guard let self, let j else { return }
            if j.status == .queued { self.queue.removeAll { $0.0 === j }; self.finish(j, error: CancellationError()) } else { self.runner?.cancel() }
        }
        list.insert(j, at: 0)
        queue.append((j, projectID))
        pump()
        return j
    }

    private func pump() {
        guard runner == nil, !queue.isEmpty else { return }
        let (j, id) = queue.removeFirst()
        runner = Task { [weak self] in
            await self?.run(j, id)
            self?.runner = nil
            self?.pump()
        }
    }

    private func run(_ j: Job, _ id: String) async {
        j.status = .running
        j.started = Date()
        do {
            var p = try ProjectStore.find(id)
            if BoardProject.isStale(p) {
                try await BoardProject.renderIfNeeded(&p) { [weak j] f in j?.progress = f }
                p = try ProjectStore.save(p)
            }
            if let s = state, s.project?.id == p.id { s.show(p) }
            state?.refreshProjects()
            finish(j, output: BoardProject.renderURL(p))
        } catch {
            finish(j, error: error)
        }
    }

}
