import AppKit
import SwiftUI

// The toolbar's view of Jobs: a ring and a percentage while something renders or exports; click for every job
// (running, queued, finished or failed) with its progress, time left, cancel and reveal.

struct JobsButton: View {
    @ObservedObject private var jobs = Jobs.shared
    @StateObject private var open = LocalState(false)

    var body: some View {
        if !jobs.list.isEmpty {
            Button { open.value.toggle() } label: {
                HStack(spacing: 6) {
                    if let j = jobs.current { JobRing(job: j) } else { Image(systemName: "checkmark.circle") }
                    Text(label).monospacedDigit()
                }
            }
            .help("Renders and exports")
            .popover(isPresented: $open.value, arrowEdge: .bottom) { JobsList() }
        }
    }

    private var label: String {
        let a = jobs.active
        guard let j = jobs.current else { return "Renders" }
        let more = a.count > 1 ? " +\(a.count - 1)" : ""
        return j.status == .queued ? "Queued\(more)" : "\(j.kind == "Export" ? "Exporting" : "Rendering") \(Int((j.progress * 100).rounded()))%\(more)"
    }
}

/// A small progress ring that follows one job.
struct JobRing: View {
    @ObservedObject var job: Jobs.Job
    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2.5)
            Circle().trim(from: 0, to: max(0.02, job.progress)).stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 14, height: 14)
    }
}

struct JobsList: View {
    @ObservedObject private var jobs = Jobs.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Renders and exports").font(.headline)
                Spacer()
                if jobs.list.contains(where: { !$0.active }) { Button("Clear Finished") { jobs.clearFinished() }.controlSize(.small) }
            }
            if jobs.list.isEmpty { Text("Nothing yet.").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(jobs.list) { j in JobRow(job: j) }
                }
            }
            .frame(maxHeight: 360)
        }
        .padding(14)
        .frame(width: 380)
    }
}

struct JobRow: View {
    @ObservedObject var job: Jobs.Job
    @ObservedObject private var tick = JobTick.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: job.kind == "Export" ? "square.and.arrow.up" : "film")
                Text(job.title).font(.callout.weight(.medium))
                Text(job.kind == "Export" ? job.detail : "picture").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                switch job.status {
                case .queued, .running:
                    Button { job.cancel() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary).help("Cancel")
                case .done:
                    if let u = job.output {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([u]) } label: { Image(systemName: "magnifyingglass.circle") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Show in Finder")
                    }
                default: EmptyView()
                }
            }
            if job.active {
                ProgressView(value: job.progress)
                Text(status).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } else {
                Text(status).font(.caption).foregroundStyle(job.status == .failed ? Color.red : .secondary)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .id(tick.n)
    }

    private var status: String {
        switch job.status {
        case .queued: return "Waiting for the render before it"
        case .running:
            let pct = "\(Int((job.progress * 100).rounded()))%"
            guard let r = job.remaining else { return pct }
            return "\(pct) · about \(Self.duration(r)) left"
        case .done:
            let took = job.started.flatMap { s in job.finished.map { Self.duration($0.timeIntervalSince(s)) } }
            return "Done" + (took.map { " in \($0)" } ?? "")
        case .failed: return job.error ?? "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    static func duration(_ s: Double) -> String {
        let m = Int(s) / 60, sec = Int(s) % 60
        return m > 0 ? "\(m) min \(sec) s" : "\(sec) s"
    }
}

/// Redraws job rows once a second (time left).
@MainActor
final class JobTick: ObservableObject {
    static let shared = JobTick()
    @Published var n = 0
    private var timer: Timer?
    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.n += 1 } }
    }
}
