import AVFoundation

/// A camera, through AVCaptureSession, to its own HEVC movie. The session can run before recording (for a preview);
/// writing starts with the first frame after `start(writingTo:)`.
final class CameraCapture: NSObject, CaptureSource, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let device: AVCaptureDevice
    var pauses: PauseLedger
    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "booth.capture.camera", qos: .userInitiated)
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var url: URL?
    private var armed = false
    private var firstHost: UInt64 = 0
    private var lastPTS = CMTime.invalid
    private var configured = false
    private(set) var framesWritten = 0

    /// Cameras the Mac can see, built-in first.
    static func devices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) { types.append(.continuityCamera) }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    init(device: AVCaptureDevice, pauses: PauseLedger) {
        self.device = device
        self.pauses = pauses
    }

    var kind: CaptureKind { .camera }
    var displayName: String { device.localizedName }
    var firstSampleHostTime: UInt64 { lock.lock(); defer { lock.unlock() }; return firstHost }

    /// Open the camera (best format up to 1080p) and start frames flowing.
    func startSession() throws {
        if !configured {
            session.beginConfiguration()
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { session.commitConfiguration(); throw CaptureError.noData(.camera) }
            session.addInput(input)
            if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            else if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            configured = true
        }
        if !session.isRunning { session.startRunning() }
    }

    func stopSession() { if session.isRunning { session.stopRunning() } }

    func start(writingTo url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try startSession()
        lock.withLock { self.url = url; armed = true }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let on = lock.withLock { armed }
        guard on, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let clock = session.synchronizationClock ?? CMClockGetHostTimeClock()
        let hostPTS = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sb), from: clock, to: CMClockGetHostTimeClock())
        let host = CMClockConvertHostTimeToSystemUnits(hostPTS)
        if pauses.isPaused(host) { return }
        let pts = pauses.adjusted(host)
        if writer == nil {
            guard let url, let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            w.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            let width = CVPixelBufferGetWidth(pb), height = CVPixelBufferGetHeight(pb)
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(4_000_000, width * height * 4),
                    AVVideoAllowFrameReorderingKey: false,
                ],
            ])
            i.expectsMediaDataInRealTime = true
            guard w.canAdd(i) else { return }
            w.add(i)
            guard w.startWriting() else { return }
            w.startSession(atSourceTime: pts)
            writer = w; input = i
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: nil)
            lock.withLock { firstHost = host }
        }
        if lastPTS.isValid, pts <= lastPTS { return }
        if let input, input.isReadyForMoreMediaData, adaptor?.append(pb, withPresentationTime: pts) == true {
            framesWritten += 1
            lastPTS = pts
        }
    }

    func finish(keepSession: Bool = false) async throws -> CaptureResult? {
        lock.withLock { armed = false }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
        if !keepSession { stopSession() }
        guard let writer, let input, let url else { return nil }
        input.markAsFinished()
        // The last frame shows for one frame interval (the session's end would otherwise cut it to nothing).
        lastPTS = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 30))
        writer.endSession(atSourceTime: lastPTS)
        await writer.finishWriting()
        guard writer.status == .completed else { throw ScreenCaptureError.writer(writer.error?.localizedDescription ?? "camera") }
        let first = lock.withLock { firstHost }
        self.writer = nil; self.input = nil; self.adaptor = nil
        return CaptureResult(kind: .camera, url: url, duration: CMTimeGetSeconds(CMTimeSubtract(lastPTS, pauses.adjusted(first))),
                             firstSampleHostTime: first)
    }

    func stop() throws -> CaptureResult {
        guard let r = try blocking({ try await self.finish() }) else { throw CaptureError.noData(.camera) }
        return r
    }
}
