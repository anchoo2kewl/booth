import AVFoundation
import Foundation

// Capture: anything that records a stream to a file. Every source reports the host-clock time of its first sample,
// which is how streams recorded together (mic + screen + camera), or a stream recorded against playback (a Booth
// take over the video), line up exactly afterwards.

enum CaptureKind: String, Codable {
    case microphone, systemAudio, screen, camera
}

enum CaptureError: LocalizedError {
    case notImplemented(CaptureKind), noData(CaptureKind)
    var errorDescription: String? {
        switch self {
        case let .notImplemented(k): return "Capturing \(k.rawValue) isn't built yet"
        case let .noData(k): return "No \(k.rawValue) data arrived"
        }
    }
}

/// What a finished capture produced.
struct CaptureResult {
    var kind: CaptureKind
    var url: URL
    var duration: Double
    /// Host time (mach absolute units) of the first sample or frame written.
    var firstSampleHostTime: UInt64
}

/// A stream that can be recorded. The contract:
/// - `start(writingTo:)` begins writing; it may return before the first sample arrives.
/// - `firstSampleHostTime` is 0 until the first sample lands, then the host time of that sample.
/// - `stop()` finishes the file and reports what was written.
protocol CaptureSource: AnyObject {
    var kind: CaptureKind { get }
    var displayName: String { get }
    var firstSampleHostTime: UInt64 { get }
    func start(writingTo url: URL) throws
    func stop() throws -> CaptureResult
}

extension CaptureSource {
    /// Wait (up to `timeout`) for the first sample, polling.
    func waitForFirstSample(timeout: Double = 1) async {
        let deadline = Date().addingTimeInterval(timeout)
        while firstSampleHostTime == 0 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// Conversions between the host clock and timeline seconds.
enum CaptureClock {
    static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    static func time(hostTime: UInt64) -> CMTime { CMClockMakeHostTimeFromSystemUnits(hostTime) }

    /// Where a capture's first sample lands on a timeline that started playing from `playFrom` at host time `startAt`.
    /// (Booth starts the video on a host-clock instant just ahead, then records against it.)
    static func timelinePosition(firstSampleHostTime: UInt64, playbackStartedAt startAt: CMTime, from playFrom: TimelineTime) -> TimelineTime {
        playFrom + CMTimeGetSeconds(CMTimeSubtract(time(hostTime: firstSampleHostTime), startAt))
    }

    /// Offset of one capture against another recorded at the same time (e.g. camera vs. screen), in seconds.
    static func offset(_ a: UInt64, from b: UInt64) -> Double {
        CMTimeGetSeconds(CMTimeSubtract(time(hostTime: a), time(hostTime: b)))
    }
}

/// The microphone, through Booth's CoreAudio recorder (which also drives the level meter while not recording).
final class MicrophoneCapture: CaptureSource {
    let recorder: Recorder
    private var url: URL?

    init(recorder: Recorder) { self.recorder = recorder }

    var kind: CaptureKind { .microphone }
    var displayName: String { recorder.device.name }
    var firstSampleHostTime: UInt64 { recorder.firstSampleHostTime }

    func start(writingTo url: URL) throws {
        self.url = url
        try recorder.startRecording(to: url)
    }

    func stop() throws -> CaptureResult {
        let secs = try recorder.stopRecording()
        return CaptureResult(kind: .microphone, url: url ?? URL(fileURLWithPath: "/dev/null"), duration: secs,
                             firstSampleHostTime: recorder.firstSampleHostTime)
    }
}

/// Pauses during a capture session, on the host clock. Every stream asks it whether a sample falls in a pause
/// (dropped) and how much paused time came before it (subtracted), so pausing cuts the same span from every stream
/// and from the event log.
final class PauseLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var spans: [(start: UInt64, end: UInt64?)] = []

    func pause(at host: UInt64 = mach_absolute_time()) {
        lock.lock(); defer { lock.unlock() }
        if spans.last.map({ $0.end != nil }) ?? true { spans.append((host, nil)) }
    }

    func resume(at host: UInt64 = mach_absolute_time()) {
        lock.lock(); defer { lock.unlock() }
        if let last = spans.indices.last, spans[last].end == nil { spans[last].end = max(host, spans[last].start) }
    }

    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return spans.last.map { $0.end == nil } ?? false }

    func isPaused(_ host: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return spans.contains { host >= $0.start && host < ($0.end ?? .max) }
    }

    /// Host ticks spent paused before `host`.
    func pausedTicks(before host: UInt64) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        var total: UInt64 = 0
        for s in spans where s.start < host { total += min(s.end ?? host, host) - s.start }
        return total
    }

    /// Closed spans (an open one ends at `now`).
    func allSpans(now: UInt64 = mach_absolute_time()) -> [(start: UInt64, end: UInt64)] {
        lock.lock(); defer { lock.unlock() }
        return spans.map { ($0.start, $0.end ?? now) }
    }

    /// A sample's time with the paused spans before it taken out, as a host-clock CMTime.
    func adjusted(_ host: UInt64) -> CMTime { CaptureClock.time(hostTime: host - pausedTicks(before: host)) }
}

extension CaptureClock {
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    /// Host ticks (mach absolute units) to nanoseconds, and back.
    static func nanoseconds(_ ticks: UInt64) -> UInt64 { ticks / UInt64(timebase.denom) * UInt64(timebase.numer) + ticks % UInt64(timebase.denom) * UInt64(timebase.numer) / UInt64(timebase.denom) }
    static func ticks(nanoseconds ns: UInt64) -> UInt64 { ns / UInt64(timebase.numer) * UInt64(timebase.denom) + ns % UInt64(timebase.numer) * UInt64(timebase.denom) / UInt64(timebase.numer) }
    /// Signed seconds between two host times (`a − b`).
    static func seconds(_ a: UInt64, minus b: UInt64) -> Double {
        a >= b ? Double(nanoseconds(a - b)) / 1e9 : -Double(nanoseconds(b - a)) / 1e9
    }
    static func ticks(seconds s: Double) -> UInt64 { ticks(nanoseconds: UInt64(max(0, s) * 1e9)) }
}
