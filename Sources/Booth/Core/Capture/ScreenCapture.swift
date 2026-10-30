import AppKit
import AVFoundation
import ScreenCaptureKit

/// What to record on screen. Region rects are in global screen points (origin top-left of the main display).
enum CaptureTarget: Equatable {
    case display(CGDirectDisplayID)
    case window(CGWindowID)
    case region(CGDirectDisplayID, CGRect)

    var kind: String {
        switch self {
        case .display: return "display"
        case .window: return "window"
        case .region: return "region"
        }
    }
}

enum ScreenCaptureError: LocalizedError {
    case notFound(String), writer(String), stream(String)
    var errorDescription: String? {
        switch self {
        case let .notFound(w): return "Couldn't find \(w) to record"
        case let .writer(m): return "Couldn't write the screen recording: \(m)"
        case let .stream(m): return "Screen capture failed: \(m)"
        }
    }
}

/// Points-to-pixels scale of a display.
enum DisplayInfo {
    static func scale(_ id: CGDirectDisplayID) -> Double {
        if let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 { return Double(mode.pixelWidth) / Double(mode.width) }
        return 2
    }

    /// The display containing most of `rect` (global points), else the main display.
    static func display(containing rect: CGRect) -> CGDirectDisplayID {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        var best = CGMainDisplayID(), area: CGFloat = 0
        for id in ids.prefix(Int(n)) {
            let i = CGDisplayBounds(id).intersection(rect)
            if !i.isNull, i.width * i.height > area { area = i.width * i.height; best = id }
        }
        return best
    }

    static func even(_ v: Double) -> Int { max(2, Int(v.rounded()) & ~1) }
}

/// The screen, through ScreenCaptureKit, with the cursor left out (it's recorded as events and drawn again later).
/// Frames are HEVC in a fragmented QuickTime movie, so a crash keeps everything up to the last fragment.
final class ScreenCapture: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let target: CaptureTarget
    let fps: Int
    let pauses: PauseLedger
    /// The captured area at the start, in global points, and its scale.
    let rect: CGRect
    let scale: Double
    let pixelSize: (width: Int, height: Int)
    let displayID: CGDirectDisplayID
    let windowID: CGWindowID?
    let appName: String?
    let windowTitle: String?

    private let filter: SCContentFilter
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let queue = DispatchQueue(label: "booth.capture.screen", qos: .userInteractive)
    private let lock = NSLock()
    private var firstHost: UInt64 = 0
    private var lastBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var url: URL?
    private var streamError: Error?
    private(set) var framesWritten = 0
    private(set) var framesDropped = 0

    var kind: CaptureKind { .screen }
    var displayName: String {
        switch target {
        case .display: return "Display \(displayID)"
        case .window: return [appName, windowTitle].compactMap { $0 }.joined(separator: " — ")
        case .region: return "Region of display \(displayID)"
        }
    }
    var firstSampleHostTime: UInt64 { lock.lock(); defer { lock.unlock() }; return firstHost }

    private init(target: CaptureTarget, fps: Int, pauses: PauseLedger, filter: SCContentFilter, rect: CGRect,
                 scale: Double, displayID: CGDirectDisplayID, windowID: CGWindowID?, app: String?, title: String?) {
        self.target = target; self.fps = fps; self.pauses = pauses; self.filter = filter
        self.rect = rect; self.scale = scale; self.displayID = displayID; self.windowID = windowID
        self.appName = app; self.windowTitle = title
        pixelSize = (DisplayInfo.even(rect.width * scale), DisplayInfo.even(rect.height * scale))
    }

    /// A capture with no live stream, fed frames by hand (`ingest`), for checking the writer without permissions.
    static func offline(rect: CGRect, scale: Double, fps: Int, pauses: PauseLedger) -> ScreenCapture {
        ScreenCapture(target: .display(CGMainDisplayID()), fps: fps, pauses: pauses, filter: SCContentFilter(), rect: rect,
                      scale: scale, displayID: CGMainDisplayID(), windowID: nil, app: nil, title: nil)
    }

    func ingestForTest(_ pb: CVPixelBuffer, host: UInt64) { queue.sync { ingest(pb, host: host, patience: 2000) } }

    /// Resolve the target against what's on screen now. Booth's own windows are left out unless `includeBooth`.
    static func make(_ target: CaptureTarget, fps: Int = 60, pauses: PauseLedger, includeBooth: Bool = false) async throws -> ScreenCapture {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let mine = includeBooth ? [] : content.applications.filter { $0.processID == getpid() }
        func display(_ id: CGDirectDisplayID) throws -> SCDisplay {
            guard let d = content.displays.first(where: { $0.displayID == id }) else { throw ScreenCaptureError.notFound("display \(id)") }
            return d
        }
        switch target {
        case let .display(id):
            let d = try display(id)
            let f = SCContentFilter(display: d, excludingApplications: mine, exceptingWindows: [])
            return ScreenCapture(target: target, fps: fps, pauses: pauses, filter: f, rect: CGDisplayBounds(id),
                                 scale: DisplayInfo.scale(id), displayID: id, windowID: nil, app: nil, title: nil)
        case let .region(id, r):
            let d = try display(id)
            let f = SCContentFilter(display: d, excludingApplications: mine, exceptingWindows: [])
            let clipped = r.intersection(CGDisplayBounds(id)).integral
            guard !clipped.isNull, clipped.width >= 16, clipped.height >= 16 else { throw ScreenCaptureError.notFound("that region") }
            return ScreenCapture(target: target, fps: fps, pauses: pauses, filter: f, rect: clipped,
                                 scale: DisplayInfo.scale(id), displayID: id, windowID: nil, app: nil, title: nil)
        case let .window(wid):
            guard let w = content.windows.first(where: { $0.windowID == wid }) else { throw ScreenCaptureError.notFound("window \(wid)") }
            let f = SCContentFilter(desktopIndependentWindow: w)
            let did = DisplayInfo.display(containing: w.frame)
            return ScreenCapture(target: target, fps: fps, pauses: pauses, filter: f, rect: w.frame,
                                 scale: DisplayInfo.scale(did), displayID: did, windowID: wid,
                                 app: w.owningApplication?.applicationName, title: w.title)
        }
    }

    var configuration: SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = pixelSize.width
        c.height = pixelSize.height
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        c.queueDepth = 6
        c.showsCursor = false
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.colorSpaceName = CGColorSpace.sRGB
        if case .region = target {
            let b = CGDisplayBounds(displayID)
            c.sourceRect = CGRect(x: rect.minX - b.minX, y: rect.minY - b.minY, width: rect.width, height: rect.height)
        }
        return c
    }

    /// Open the movie file (`start(writingTo:)` does this, then starts the stream).
    func startWriter(_ url: URL) throws {
        self.url = url
        try? FileManager.default.removeItem(at: url)
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        w.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        let pixels = Double(pixelSize.width * pixelSize.height)
        let bitrate = min(60_000_000, max(8_000_000, pixels * Double(fps) * 0.06))
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: pixelSize.width,
            AVVideoHeightKey: pixelSize.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ],
        ]
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        i.expectsMediaDataInRealTime = true
        guard w.canAdd(i) else { throw ScreenCaptureError.writer("can't add the video input") }
        w.add(i)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: nil)
        guard w.startWriting() else { throw ScreenCaptureError.writer(w.error?.localizedDescription ?? "unknown") }
        writer = w; input = i
    }

    func start(writingTo url: URL) throws {
        try startWriter(url)
        let s = SCStream(filter: filter, configuration: configuration, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        stream = s
        s.startCapture { [weak self] err in
            if let err { self?.lock.withLock { self?.streamError = err } }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        ingest(pb, host: CMClockConvertHostTimeToSystemUnits(CMSampleBufferGetPresentationTimeStamp(sb)))
    }

    /// One captured frame at a host time: dropped inside a pause, else written with the paused time taken out.
    /// Call on the capture queue (the stream does); `ingestForTest` is the same path for synthetic frames.
    /// `patience`: milliseconds to wait for the encoder before dropping the frame (the stream's queue holds a few).
    func ingest(_ pb: CVPixelBuffer, host: UInt64, patience: Int = 8) {
        if pauses.isPaused(host) { return }
        let pts = pauses.adjusted(host)
        guard let writer, let input, let adaptor, writer.status == .writing else { return }
        lock.lock()
        let first = firstHost == 0
        if first { firstHost = host }
        lock.unlock()
        if first { writer.startSession(atSourceTime: pts) }
        if lastPTS.isValid, pts <= lastPTS { return }
        var waited = 0
        while !input.isReadyForMoreMediaData && waited < patience { usleep(1000); waited += 1 }
        if input.isReadyForMoreMediaData, adaptor.append(pb, withPresentationTime: pts) {
            framesWritten += 1
            lastBuffer = pb
            lastPTS = pts
        } else {
            framesDropped += 1
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { streamError = error }
    }

    /// Stop capturing and finish the file at the stop time. The screen only sends frames when something changes, so
    /// the last frame is repeated one frame before the stop: a still screen at the end lasts until you stopped.
    func finish(stopHost: UInt64 = mach_absolute_time()) async throws -> CaptureResult {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        let end = pauses.adjusted(stopHost)
        let frame = CMTime(value: 1, timescale: CMTimeScale(fps))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                let tail = CMTimeSubtract(end, frame)
                if let pb = lastBuffer, lastPTS.isValid, tail > lastPTS, let input, let adaptor, writer?.status == .writing {
                    while !input.isReadyForMoreMediaData { usleep(1000) }
                    if adaptor.append(pb, withPresentationTime: tail) { framesWritten += 1 }
                }
                if lastPTS.isValid, end > lastPTS { lastPTS = end }
                lastBuffer = nil
                c.resume()
            }
        }
        guard let writer, let input else { throw ScreenCaptureError.writer("not started") }
        let (first, err) = lock.withLock { (firstHost, streamError) }
        if first == 0 {
            writer.cancelWriting()
            throw err.map { ScreenCaptureError.stream($0.localizedDescription) } ?? CaptureError.noData(.screen)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: lastPTS)
        await writer.finishWriting()
        if writer.status != .completed { throw ScreenCaptureError.writer(writer.error?.localizedDescription ?? "unknown") }
        let start = pauses.adjusted(first)
        return CaptureResult(kind: .screen, url: url!, duration: CMTimeGetSeconds(CMTimeSubtract(lastPTS, start)),
                             firstSampleHostTime: first)
    }

    func stop() throws -> CaptureResult { try blocking { try await self.finish() } }
}

/// System audio (everything you hear, minus Booth itself) through ScreenCaptureKit, as stereo AAC.
final class SystemAudioCapture: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let pauses: PauseLedger
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private let queue = DispatchQueue(label: "booth.capture.system-audio", qos: .userInitiated)
    private let lock = NSLock()
    private var firstHost: UInt64 = 0
    private var lastEnd = CMTime.invalid
    private var url: URL?
    private(set) var buffersWritten = 0

    init(pauses: PauseLedger) { self.pauses = pauses }

    var kind: CaptureKind { .systemAudio }
    var displayName: String { "System audio" }
    var firstSampleHostTime: UInt64 { lock.lock(); defer { lock.unlock() }; return firstHost }

    func start(writingTo url: URL) throws {
        self.url = url
        try? FileManager.default.removeItem(at: url)
        // Audio needs a stream with some content filter; a tiny, slow picture of the main display costs nothing.
        let sem = DispatchSemaphore(value: 0)
        var content: SCShareableContent?, fail: Error?
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { c, e in content = c; fail = e; sem.signal() }
        sem.wait()
        guard let d = content?.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content?.displays.first else {
            throw fail ?? ScreenCaptureError.notFound("a display")
        }
        let c = SCStreamConfiguration()
        c.width = 2; c.height = 2
        c.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        c.capturesAudio = true
        c.sampleRate = 48000
        c.channelCount = 2
        c.excludesCurrentProcessAudio = true
        let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        stream = s
        s.startCapture { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, let fmt = CMSampleBufferGetFormatDescription(sb) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let host = CMClockConvertHostTimeToSystemUnits(pts)
        if pauses.isPaused(host) { return }
        if writer == nil {
            guard let url, let w = try? AVAssetWriter(outputURL: url, fileType: .m4a) else { return }
            w.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ], sourceFormatHint: fmt)
            i.expectsMediaDataInRealTime = true
            guard w.canAdd(i) else { return }
            w.add(i)
            guard w.startWriting() else { return }
            w.startSession(atSourceTime: pauses.adjusted(host))
            writer = w; input = i
            lock.withLock { firstHost = host }
        }
        guard let input, input.isReadyForMoreMediaData, let out = sb.retimed(to: pauses.adjusted(host)) else { return }
        if input.append(out) {
            buffersWritten += 1
            lastEnd = CMTimeAdd(pauses.adjusted(host), CMSampleBufferGetDuration(sb))
        }
    }

    func finish() async throws -> CaptureResult? {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        // Let the handler queue drain before closing the file.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
        guard let writer, let input, let url else { return nil }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw ScreenCaptureError.writer(writer.error?.localizedDescription ?? "system audio") }
        let first = lock.withLock { firstHost }
        let dur = lastEnd.isValid ? CMTimeGetSeconds(CMTimeSubtract(lastEnd, pauses.adjusted(first))) : 0
        return CaptureResult(kind: .systemAudio, url: url, duration: dur, firstSampleHostTime: first)
    }

    func stop() throws -> CaptureResult {
        guard let r = try blocking({ try await self.finish() }) else { throw CaptureError.noData(.systemAudio) }
        return r
    }
}

extension CMSampleBuffer {
    /// The same samples presented at `pts` (durations kept).
    func retimed(to pts: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(self, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(count, 1))
        CMSampleBufferGetSampleTimingInfoArray(self, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        let shift = CMTimeSubtract(pts, CMSampleBufferGetPresentationTimeStamp(self))
        for k in timing.indices {
            timing[k].presentationTimeStamp = CMTimeAdd(timing[k].presentationTimeStamp, shift)
            if timing[k].decodeTimeStamp.isValid { timing[k].decodeTimeStamp = CMTimeAdd(timing[k].decodeTimeStamp, shift) }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: self, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        return out
    }
}

/// Run async work from synchronous code (the CaptureSource contract's `stop()`), off the caller's thread.
func blocking<T>(_ work: @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    var result: Result<T, Error>!
    Task.detached { do { result = .success(try await work()) } catch { result = .failure(error) }; sem.signal() }
    sem.wait()
    return try result.get()
}
