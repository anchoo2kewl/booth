import AVFoundation
import Foundation

/// What a Stage recording captures.
struct StageConfig {
    var target: CaptureTarget
    var fps = 60
    /// Record Booth's own windows too (the teleprompter and floating controls are never recorded either way).
    var includeBooth = false
    var mic: InputDevice?
    var micChannel = 0
    /// An open camera (its preview session is reused, so recording doesn't reopen the device).
    var camera: CameraCapture?
    var systemAudio = false
}

/// What a finished recording produced, for the UI and the headless test.
struct StageResult {
    var bundle: URL
    var manifest: RecordingManifest
    var events: EventLog
    var inputSource: EventRecorder.InputSource
    var screenFrames: Int
    var screenDropped: Int
    var cameraFrames: Int
    var systemBuffers: Int
}

/// One recording session: every stream on the host clock, with pauses cut from all of them and from the events,
/// written to a `.boothrec` folder (docs/RECORDING_FORMAT.md).
@MainActor
final class StageRecorder {
    let id: String
    let bundle: URL
    let created = Date()
    let pauses: PauseLedger
    let config: StageConfig
    private let screen: ScreenCapture
    private let events: EventRecorder
    private var mic: MicrophoneCapture?
    private var system: SystemAudioCapture?
    private var markers: [(host: UInt64, label: String)] = []
    private var wallPauses: [(start: Date, end: Date?)] = []

    private init(id: String, bundle: URL, config: StageConfig, screen: ScreenCapture, pauses: PauseLedger) {
        self.id = id
        self.pauses = pauses
        self.bundle = bundle
        self.config = config
        self.screen = screen
        var geo = CaptureGeometry(rect: screen.rect, scale: screen.scale)
        geo.scale = Double(screen.pixelSize.width) / screen.rect.width
        events = EventRecorder(geometry: geo, windowID: screen.windowID, pauses: pauses,
                               cursorsDir: bundle.appendingPathComponent(RecordingFormat.cursorsDir, isDirectory: true))
    }

    /// Start every stream. Call `waitForFirstFrame` next: the first screen frame is time zero.
    static func begin(_ config: StageConfig, in folder: URL, id: String = RecordingFormat.newID()) async throws -> StageRecorder {
        let bundle = folder.appendingPathComponent("\(id).\(RecordingFormat.bundleExtension)", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let pauses = PauseLedger()
        let screen = try await ScreenCapture.make(config.target, fps: config.fps, pauses: pauses, includeBooth: config.includeBooth)
        let r = StageRecorder(id: id, bundle: bundle, config: config, screen: screen, pauses: pauses)
        try r.startStreams()
        return r
    }

    private func startStreams() throws {
        try screen.start(writingTo: file(.screen))
        events.start()
        do {
            if let d = config.mic {
                let m = MicrophoneCapture(recorder: Recorder(device: d, channel: min(config.micChannel, max(0, d.channelCount - 1))))
                try m.start(writingTo: file(.mic))
                mic = m
            }
            if let cam = config.camera {
                // The camera may already be open for its preview; it writes with this session's pauses.
                cam.pauses = pauses
                try cam.start(writingTo: file(.camera))
                camera = cam
            }
            if config.systemAudio {
                let s = SystemAudioCapture(pauses: pauses)
                try s.start(writingTo: file(.system))
                system = s
            }
        } catch {
            events.stop()
            _ = try? screen.stop()
            throw error
        }
    }
    private var camera: CameraCapture?

    func waitForFirstFrame(timeout: Double = 4) async throws {
        await screen.waitForFirstSample(timeout: timeout)
        if screen.firstSampleHostTime == 0 {
            _ = try? await finish()
            throw CaptureError.noData(.screen)
        }
    }

    private func file(_ s: RecordingFormat.Stream) -> URL { bundle.appendingPathComponent(s.file) }

    // MARK: Controls

    var isPaused: Bool { pauses.isPaused }

    func pause() {
        guard !pauses.isPaused else { return }
        pauses.pause()
        wallPauses.append((Date(), nil))
    }

    func resume() {
        guard pauses.isPaused else { return }
        pauses.resume()
        if let i = wallPauses.indices.last { wallPauses[i].end = Date() }
    }

    func mark(_ label: String = "") { markers.append((mach_absolute_time(), label)) }

    /// Seconds recorded so far (pauses excluded).
    var elapsed: Double {
        let zero = screen.firstSampleHostTime
        guard zero > 0 else { return 0 }
        let now = mach_absolute_time()
        return max(0, CaptureClock.seconds(now - pauses.pausedTicks(before: now), minus: zero))
    }

    var micRecorder: Recorder? { mic?.recorder }

    // MARK: Finish

    func finish() async throws -> StageResult {
        let stopHost = mach_absolute_time()
        if pauses.isPaused { resume() }
        events.stop()
        let s = try await screen.finish(stopHost: stopHost)
        let zero = s.firstSampleHostTime
        let cam = try await camera?.finish(keepSession: true)
        let sys = try await system?.finish()
        var micResult = try mic.map { try $0.stop() }
        if var m = micResult { m.duration = try trimPauses(wav: m.url, firstHost: m.firstSampleHostTime, rate: mic!.recorder.sampleRate); micResult = m }

        let log = events.finish(zero: zero)
        try log.write(to: bundle.appendingPathComponent(RecordingFormat.eventsFile))

        func stream(_ r: CaptureResult, _ kind: RecordingFormat.Stream, fps: Double? = nil, device: String? = nil) -> RecordingManifest.Stream {
            RecordingManifest.Stream(file: kind.file, hostTimeStart: CaptureClock.nanoseconds(r.firstSampleHostTime), fps: fps,
                                     device: device, start: CaptureClock.seconds(r.firstSampleHostTime, minus: zero),
                                     duration: r.duration)
        }
        var streams = ["screen": stream(s, .screen, fps: Double(config.fps))]
        if let cam { streams["camera"] = stream(cam, .camera, device: camera?.device.localizedName) }
        if let m = micResult, m.firstSampleHostTime > 0 { streams["mic"] = stream(m, .mic, device: config.mic?.name) }
        if let sys, sys.firstSampleHostTime > 0 { streams["system"] = stream(sys, .system) }

        let r = screen.rect
        let manifest = RecordingManifest(
            id: id, created: created,
            source: .init(kind: config.target.kind, displayID: screen.displayID, windowID: screen.windowID, app: screen.appName,
                          title: screen.windowTitle, rectPoints: [r.minX, r.minY, r.width, r.height], scale: screen.scale,
                          pixelSize: [screen.pixelSize.width, screen.pixelSize.height]),
            clock: .init(hostTimeZero: CaptureClock.nanoseconds(zero)),
            duration: s.duration, streams: streams,
            markers: markers.compactMap { m in
                pauses.isPaused(m.host) ? nil
                    : .init(t: CaptureClock.seconds(m.host - pauses.pausedTicks(before: m.host), minus: zero), label: m.label)
            },
            pauses: wallPauses.map { .init(wallStart: $0.start, wallEnd: $0.end ?? Date()) })
        try RecordingFormat.encoder.encode(manifest).write(to: bundle.appendingPathComponent(RecordingFormat.manifestFile), options: .atomic)
        return StageResult(bundle: bundle, manifest: manifest, events: log, inputSource: events.inputSource,
                           screenFrames: screen.framesWritten, screenDropped: screen.framesDropped,
                           cameraFrames: camera?.framesWritten ?? 0, systemBuffers: system?.buffersWritten ?? 0)
    }

    /// The mic records straight through pauses (it also drives the meter); cut the paused spans out afterwards.
    private func trimPauses(wav: URL, firstHost: UInt64, rate: Double) throws -> Double {
        let spans = pauses.allSpans()
        let buf = try AudioIO.load(wav)
        guard !spans.isEmpty, firstHost > 0 else { return Double(buf.samples.count) / buf.sampleRate }
        let keep = Self.cut(buf.samples, rate: buf.sampleRate, firstHost: firstHost, spans: spans)
        try AudioIO.save(AudioBuffer(samples: keep, sampleRate: buf.sampleRate), to: wav, format: .float32)
        return Double(keep.count) / buf.sampleRate
    }

    /// `samples` (first one at `firstHost`) without the host-time `spans`.
    nonisolated static func cut(_ samples: [Float], rate: Double, firstHost: UInt64, spans: [(start: UInt64, end: UInt64)]) -> [Float] {
        var keep: [Float] = []
        keep.reserveCapacity(samples.count)
        var cursor = 0
        for s in spans {
            let a = max(cursor, min(samples.count, Int((CaptureClock.seconds(s.start, minus: firstHost) * rate).rounded())))
            let b = max(a, min(samples.count, Int((CaptureClock.seconds(s.end, minus: firstHost) * rate).rounded())))
            if a > cursor { keep.append(contentsOf: samples[cursor..<a]) }
            cursor = b
        }
        if cursor < samples.count { keep.append(contentsOf: samples[cursor...]) }
        return keep
    }
}
