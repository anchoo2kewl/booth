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

/// Placeholders for Stage: same contract, not built yet.
final class ScreenCapture: CaptureSource {
    var kind: CaptureKind { .screen }
    var displayName: String { "Screen" }
    var firstSampleHostTime: UInt64 { 0 }
    func start(writingTo url: URL) throws { throw CaptureError.notImplemented(.screen) }
    func stop() throws -> CaptureResult { throw CaptureError.notImplemented(.screen) }
}

final class CameraCapture: CaptureSource {
    var kind: CaptureKind { .camera }
    var displayName: String { "Camera" }
    var firstSampleHostTime: UInt64 { 0 }
    func start(writingTo url: URL) throws { throw CaptureError.notImplemented(.camera) }
    func stop() throws -> CaptureResult { throw CaptureError.notImplemented(.camera) }
}

final class SystemAudioCapture: CaptureSource {
    var kind: CaptureKind { .systemAudio }
    var displayName: String { "System audio" }
    var firstSampleHostTime: UInt64 { 0 }
    func start(writingTo url: URL) throws { throw CaptureError.notImplemented(.systemAudio) }
    func stop() throws -> CaptureResult { throw CaptureError.notImplemented(.systemAudio) }
}
