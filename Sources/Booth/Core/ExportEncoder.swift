import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Export with control over the result: format, size, frame rate, quality, GIF, audio only, and captions as files
// beside the video or burned into it. Every mode exports the same way: it hands over an ExportJob (its project,
// its compositor, optionally a finished soundtrack) and the user's ExportSettings.

struct ExportSettings: Codable, Hashable {
    enum Format: String, Codable, CaseIterable, Identifiable {
        /// Booth only: the source picture copied without re-encoding, with the new soundtrack.
        case passthrough
        case h264, hevc, prores422, prores422HQ, gif, m4a, wav, mp3
        var id: String { rawValue }

        var title: String {
            switch self {
            case .passthrough: "Original picture + new audio"
            case .h264: "MP4 (H.264)"
            case .hevc: "MP4 (HEVC)"
            case .prores422: "MOV (ProRes 422)"
            case .prores422HQ: "MOV (ProRes 422 HQ)"
            case .gif: "GIF"
            case .m4a: "Audio (M4A)"
            case .wav: "Audio (WAV)"
            case .mp3: "Audio (MP3)"
            }
        }

        var fileExtension: String {
            switch self {
            case .passthrough, .h264, .hevc: "mp4"
            case .prores422, .prores422HQ: "mov"
            case .gif: "gif"
            case .m4a: "m4a"
            case .wav: "wav"
            case .mp3: "mp3"
            }
        }

        var isAudioOnly: Bool { [.m4a, .wav, .mp3].contains(self) }
        var hasPicture: Bool { !isAudioOnly }
        var contentType: UTType {
            switch self {
            case .passthrough, .h264, .hevc: .mpeg4Movie
            case .prores422, .prores422HQ: .quickTimeMovie
            case .gif: .gif
            case .m4a: .mpeg4Audio
            case .wav: .wav
            case .mp3: .mp3
            }
        }
    }

    enum Quality: String, Codable, CaseIterable, Identifiable {
        case low, medium, high, max
        var id: String { rawValue }
        /// H.264 bits per pixel per frame.
        var bitsPerPixel: Double { switch self { case .low: 0.04; case .medium: 0.07; case .high: 0.11; case .max: 0.2 } }
        /// HEVC encoder quality, 0…1.
        var hevcQuality: Double { switch self { case .low: 0.45; case .medium: 0.6; case .high: 0.72; case .max: 0.88 } }
    }

    struct GIF: Codable, Hashable {
        var fps = 15.0
        var maxWidth = 960.0
        var loop = true
    }

    enum Sidecar: String, Codable, CaseIterable, Identifiable {
        case none, srt, vtt, both
        var id: String { rawValue }
    }

    var format = Format.h264
    /// Output height (short side for vertical), or nil for the project's own size.
    var height: Int?
    /// Frame rate, or nil for the project's own.
    var fps: Double?
    var quality = Quality.high
    var gif = GIF()
    var captionsSidecar = Sidecar.none
    var burnCaptions = false
    /// `{project}`, `{title}`, `{date}`, `{time}`, `{format}`, `{height}`.
    var filenameTemplate = "{project}"

    func filename(for p: Project, date: Date = Date()) -> String {
        let d = DateFormatter()
        d.dateFormat = "yyyy-MM-dd"
        let t = DateFormatter()
        t.dateFormat = "HHmm"
        var s = filenameTemplate
        for (k, v) in [("{project}", p.id), ("{title}", p.title), ("{date}", d.string(from: date)), ("{time}", t.string(from: date)),
                       ("{format}", format.rawValue), ("{height}", height.map { "\($0)p" } ?? "")] {
            s = s.replacingOccurrences(of: k, with: v)
        }
        s = s.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        return (s.isEmpty ? p.id : s) + "." + format.fileExtension
    }

    /// The output size for a project whose natural size is `natural`: scaled so its short side is `height`, both
    /// sides even. GIFs are further capped at `gif.maxWidth`.
    func size(natural: CGSize) -> CGSize {
        var w = natural.width, h = natural.height
        if let height, min(w, h) > 0 {
            let k = Double(height) / min(w, h)
            w *= k; h *= k
        }
        if format == .gif, w > gif.maxWidth { h *= gif.maxWidth / w; w = gif.maxWidth }
        return CGSize(width: max(2, (w / 2).rounded() * 2), height: max(2, (h / 2).rounded() * 2))
    }
}

/// What a mode hands the exporter.
struct ExportJob {
    var project: Project
    var compositor: any Compositor
    /// A finished soundtrack to use (Booth's processed take). Without one, the compositor mixes the project.
    var soundtrack: URL?
    /// The picture's natural size (Stage: the look's output size). nil = the source video's.
    var naturalSize: CGSize?
    var naturalFPS: Double?
    var captions: [Caption] = []
    var captionStyle = CaptionStyle()
    /// Apply the project's finishing (leveler, music, fades).
    var finishAudio = true
}

enum ExportError: LocalizedError {
    case noPicture, cancelled, failed(String)
    var errorDescription: String? {
        switch self {
        case .noPicture: "This project has no picture to export"
        case .cancelled: "Export cancelled"
        case let .failed(m): "Export failed: \(m)"
        }
    }
}

extension ExportService {
    /// Export `job` to `url`; returns every file written (the export plus any caption files).
    @discardableResult
    static func export(_ job: ExportJob, settings s: ExportSettings, to url: URL,
                       progress: (@Sendable (Double) -> Void)? = nil) async throws -> [URL] {
        let p = job.project
        try? FileManager.default.removeItem(at: url)
        var written: [URL] = []

        // 1. The soundtrack, finished, as a stereo float WAV.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("booth-export-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        if s.format != .gif {
            let audio = try job.soundtrack.map { AudioIO.resample(try AudioIO.load($0), to: rate) }
                ?? job.compositor.renderAudio(p, rate: rate)
            // Finishing is stereo: the voice in the centre, music with its own width.
            var mix = job.finishAudio ? try AudioFinishing.finishStereo(audio, project: p) : StereoBuffer(mono: audio)
            let n = max(Int(p.timeline.duration * rate), 1)
            if mix.count < n {
                mix.left += [Float](repeating: 0, count: n - mix.count)
                mix.right += [Float](repeating: 0, count: n - mix.right.count)
            }
            mix = StereoBuffer(left: Array(mix.left.prefix(n)), right: Array(mix.right.prefix(n)), sampleRate: rate)
            try MusicIO.saveWAV(mix, to: tmp, format: .float32)
        }
        try Task.checkCancellation()
        progress?(0.05)

        // 2. The file.
        switch s.format {
        case .wav:
            try AudioIO.save(AudioIO.resample(try AudioIO.load(tmp), to: rate), to: url, format: .pcm24)
        case .m4a:
            try await MediaEncoder.audioOnly(tmp, to: url, duration: p.timeline.duration, progress: progress)
        case .mp3:
            try MediaEncoder.mp3(tmp, to: url)
        case .passthrough:
            guard job.compositor.passthroughVideo, !s.burnCaptions else {
                throw ExportError.failed("The picture is rendered here (or has captions burned in); pick MP4 or ProRes")
            }
            try await Export.run(videoURL: p.videoURL, takeURL: tmp, to: url, options: ExportOptions(), progress: progress)
        case .h264, .hevc, .prores422, .prores422HQ, .gif:
            var comp: any Compositor = job.compositor
            if s.burnCaptions && !job.captions.isEmpty {
                comp = CaptionedCompositor(base: comp, captions: job.captions, style: job.captionStyle)
            } else if comp.passthroughVideo {
                // Re-encoding Booth's picture: render it (fitted to the output size) instead of copying it.
                comp = CaptionedCompositor(base: comp, captions: [], style: job.captionStyle)
            }
            var natural = job.naturalSize ?? .zero
            if job.naturalSize == nil { natural = try await MediaEncoder.naturalSize(p) }
            let size = s.size(natural: natural)
            let fps = s.format == .gif ? min(s.gif.fps, job.naturalFPS ?? s.fps ?? 30) : (s.fps ?? job.naturalFPS ?? 30)
            let built = try await CompositionBuilder.build(p, compositor: comp, renderSize: size, fps: fps)
            guard let vc = built.videoComposition, !built.composition.tracks(withMediaType: .video).isEmpty else { throw ExportError.noPicture }
            if s.format == .gif {
                try await MediaEncoder.gif(built.composition, videoComposition: vc, duration: p.timeline.duration, fps: fps,
                                      loop: s.gif.loop, to: url, progress: progress)
            } else {
                try await MediaEncoder.video(built.composition, videoComposition: vc, soundtrack: tmp, duration: p.timeline.duration,
                                        size: size, fps: fps, settings: s, to: url, progress: progress)
            }
        }
        written.append(url)

        // 3. Captions beside it.
        if !job.captions.isEmpty {
            let maxChars = job.captionStyle.rules.maxCharsPerLine
            if s.captionsSidecar == .srt || s.captionsSidecar == .both {
                let u = url.deletingPathExtension().appendingPathExtension("srt")
                try Captions.srt(job.captions, maxChars: maxChars).write(to: u, atomically: true, encoding: .utf8)
                written.append(u)
            }
            if s.captionsSidecar == .vtt || s.captionsSidecar == .both {
                let u = url.deletingPathExtension().appendingPathExtension("vtt")
                try Captions.vtt(job.captions, maxChars: maxChars).write(to: u, atomically: true, encoding: .utf8)
                written.append(u)
            }
        }
        // 4. Credits (music under CC BY, say) beside it.
        if job.finishAudio, let credits = MusicMix.creditsText(p) {
            let u = url.deletingPathExtension().appendingPathExtension("credits.txt")
            try credits.write(to: u, atomically: true, encoding: .utf8)
            written.append(u)
        }
        progress?(1)
        return written
    }
}

/// AVAssetWriter-based encoding (so bitrate and quality are ours to set), GIF through ImageIO, MP3 through lame.
enum MediaEncoder {
    static func naturalSize(_ p: Project) async throws -> CGSize {
        for t in p.timeline.tracks(.video) where t.hidden != true {
            for c in t.clips where c.enabled {
                if let src = p.timeline.source(c.source), let w = src.width, let h = src.height { return CGSize(width: w, height: h) }
            }
        }
        if let vt = try await AVURLAsset(url: p.videoURL).loadTracks(withMediaType: .video).first {
            let s = try await vt.load(.naturalSize).applying(try await vt.load(.preferredTransform))
            return CGSize(width: abs(s.width), height: abs(s.height))
        }
        return CGSize(width: 1920, height: 1080)
    }

    static func videoSettings(_ s: ExportSettings, size: CGSize, fps: Double) -> [String: Any] {
        var out: [String: Any] = [AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)]
        out[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                          AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                          AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        switch s.format {
        case .hevc:
            out[AVVideoCodecKey] = AVVideoCodecType.hevc
            out[AVVideoCompressionPropertiesKey] = [AVVideoQualityKey: s.quality.hevcQuality,
                                                    AVVideoExpectedSourceFrameRateKey: fps,
                                                    AVVideoMaxKeyFrameIntervalKey: Int(fps * 2)]
        case .prores422:
            out[AVVideoCodecKey] = AVVideoCodecType.proRes422
        case .prores422HQ:
            out[AVVideoCodecKey] = AVVideoCodecType.proRes422HQ
        default:
            let bitrate = min(80_000_000, s.quality.bitsPerPixel * Double(size.width * size.height) * fps)
            out[AVVideoCodecKey] = AVVideoCodecType.h264
            out[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: Int(bitrate),
                                                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                                    AVVideoExpectedSourceFrameRateKey: fps,
                                                    AVVideoMaxKeyFrameIntervalKey: Int(fps * 2)]
        }
        return out
    }

    static func audioSettings(pcm: Bool) -> [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        return pcm
            ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: ExportService.rate, AVNumberOfChannelsKey: 2,
               AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
               AVLinearPCMIsNonInterleaved: false, AVChannelLayoutKey: layoutData]
            : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: ExportService.rate, AVNumberOfChannelsKey: 2,
               AVEncoderBitRateKey: 256_000, AVChannelLayoutKey: layoutData]
    }

    static let pcmRead: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
                                         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false,
                                         AVLinearPCMIsBigEndianKey: false]

    /// Picture through the video composition, sound from `soundtrack`.
    static func video(_ comp: AVComposition, videoComposition vc: AVVideoComposition, soundtrack: URL, duration: Double,
                      size: CGSize, fps: Double, settings s: ExportSettings, to url: URL,
                      progress: (@Sendable (Double) -> Void)?) async throws {
        let isMov = s.format == .prores422 || s.format == .prores422HQ
        let reader = try AVAssetReader(asset: comp)
        reader.timeRange = CMTimeRange(start: .zero, duration: CompositionBuilder.cm(duration))
        let vOut = AVAssetReaderVideoCompositionOutput(videoTracks: comp.tracks(withMediaType: .video),
                                                       videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vOut.videoComposition = vc
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)

        let aAsset = AVURLAsset(url: soundtrack)
        guard let aTrack = try await aAsset.loadTracks(withMediaType: .audio).first else { throw VideoError.noAudioTrack }
        let aReader = try AVAssetReader(asset: aAsset)
        aReader.timeRange = reader.timeRange
        let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: pcmRead)
        aReader.add(aOut)

        let writer = try AVAssetWriter(outputURL: url, fileType: isMov ? .mov : .mp4)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings(s, size: size, fps: fps))
        vIn.expectsMediaDataInRealTime = false
        writer.add(vIn)
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings(pcm: isMov))
        aIn.expectsMediaDataInRealTime = false
        writer.add(aIn)

        guard reader.startReading(), aReader.startReading() else {
            throw VideoError.readFailed((reader.error ?? aReader.error)?.localizedDescription ?? "unknown")
        }
        guard writer.startWriting() else { throw VideoError.writeFailed(writer.error?.localizedDescription ?? "unknown") }
        writer.startSession(atSourceTime: .zero)
        let pump = Pump(writer: writer, duration: duration, progress: progress)
        await pump.run([(vIn, vOut, true), (aIn, aOut, false)])
        if pump.cancelled || Task.isCancelled {
            writer.cancelWriting(); reader.cancelReading(); aReader.cancelReading()
            try? FileManager.default.removeItem(at: url)
            throw ExportError.cancelled
        }
        if writer.status == .failed || reader.status == .failed || aReader.status == .failed {
            writer.cancelWriting()
            throw ExportError.failed((writer.error ?? reader.error ?? aReader.error)?.localizedDescription ?? "unknown")
        }
        await writer.finishWriting()
        if writer.status != .completed { throw ExportError.failed(writer.error?.localizedDescription ?? "unknown") }
    }

    static func audioOnly(_ wav: URL, to url: URL, duration: Double, progress: (@Sendable (Double) -> Void)?) async throws {
        let asset = AVURLAsset(url: wav)
        guard let t = try await asset.loadTracks(withMediaType: .audio).first else { throw VideoError.noAudioTrack }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: t, outputSettings: pcmRead)
        reader.add(out)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings(pcm: false))
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else { throw ExportError.failed("couldn't start the audio export") }
        writer.startSession(atSourceTime: .zero)
        let pump = Pump(writer: writer, duration: duration, progress: progress)
        await pump.run([(input, out, true)])
        if pump.cancelled || Task.isCancelled { writer.cancelWriting(); try? FileManager.default.removeItem(at: url); throw ExportError.cancelled }
        await writer.finishWriting()
        if writer.status != .completed { throw ExportError.failed(writer.error?.localizedDescription ?? "unknown") }
    }

    static var lameURL: URL? {
        ["/opt/homebrew/bin/lame", "/usr/local/bin/lame"].map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// MP3 through LAME (`brew install lame`), 192 kb/s.
    static func mp3(_ wav: URL, to url: URL) throws {
        guard let lame = lameURL else { throw ExportError.failed("MP3 needs LAME (brew install lame); export M4A instead") }
        // LAME reads 16/24-bit PCM, not float.
        let pcm = FileManager.default.temporaryDirectory.appendingPathComponent("booth-mp3-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: pcm) }
        try AudioIO.save(try AudioIO.load(wav), to: pcm, format: .pcm24)
        let p = Process()
        p.executableURL = lame
        p.arguments = ["--quiet", "-b", "192", pcm.path, url.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ExportError.failed("lame exited \(p.terminationStatus)") }
    }

    /// Frames through the video composition into an animated GIF (ImageIO builds a palette per frame).
    static func gif(_ comp: AVComposition, videoComposition vc: AVVideoComposition, duration: Double, fps: Double,
                    loop: Bool, to url: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        let reader = try AVAssetReader(asset: comp)
        reader.timeRange = CMTimeRange(start: .zero, duration: CompositionBuilder.cm(duration))
        let out = AVAssetReaderVideoCompositionOutput(videoTracks: comp.tracks(withMediaType: .video),
                                                      videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.videoComposition = vc
        reader.add(out)
        guard reader.startReading() else { throw VideoError.readFailed(reader.error?.localizedDescription ?? "unknown") }
        let expected = max(1, Int((duration * fps).rounded()))
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, expected, nil) else {
            throw ExportError.failed("couldn't create the GIF")
        }
        var fileProps: [String: Any] = [:]
        if loop { fileProps[kCGImagePropertyGIFDictionary as String] = [kCGImagePropertyGIFLoopCount as String: 0] }
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFDelayTime as String: 1 / fps,
                                                                     kCGImagePropertyGIFUnclampedDelayTime as String: 1 / fps]] as CFDictionary
        let ctx = CIContext(options: [.cacheIntermediates: false])
        var n = 0
        while let sb = out.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); try? FileManager.default.removeItem(at: url); throw ExportError.cancelled }
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let img = CIImage(cvPixelBuffer: pb)
            guard let cg = ctx.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { continue }
            CGImageDestinationAddImage(dest, cg, frameProps)
            n += 1
            progress?(0.05 + 0.9 * min(1, Double(n) / Double(expected)))
        }
        if reader.status == .failed { throw VideoError.readFailed(reader.error?.localizedDescription ?? "unknown") }
        guard n > 0, CGImageDestinationFinalize(dest) else { throw ExportError.failed("no GIF frames") }
    }
}

/// Feeds writer inputs from reader outputs on their own queues until each is drained (or the task is cancelled).
final class Pump: @unchecked Sendable {
    let writer: AVAssetWriter
    let duration: Double
    let progress: (@Sendable (Double) -> Void)?
    private(set) var cancelled = false
    private let lock = NSLock()

    init(writer: AVAssetWriter, duration: Double, progress: (@Sendable (Double) -> Void)?) {
        self.writer = writer; self.duration = duration; self.progress = progress
    }

    func run(_ pairs: [(AVAssetWriterInput, AVAssetReaderOutput, Bool)]) async {
        let isCancelled: @Sendable () -> Bool = { Task.isCancelled }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let group = DispatchGroup()
                for (i, (input, output, report)) in pairs.enumerated() {
                    group.enter()
                    nonisolated(unsafe) let input = input, output = output
                    var finished = false
                    input.requestMediaDataWhenReady(on: DispatchQueue(label: "booth.export.\(i)")) { [self] in
                        while input.isReadyForMoreMediaData && !finished {
                            if self.isCancelledNow || isCancelled() {
                                finished = true; input.markAsFinished(); group.leave(); return
                            }
                            guard writer.status == .writing, let sb = output.copyNextSampleBuffer() else {
                                finished = true; input.markAsFinished(); group.leave(); return
                            }
                            if report, duration > 0 {
                                let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                                if t.isFinite { progress?(0.05 + 0.93 * min(t / duration, 1)) }
                            }
                            if !input.append(sb) { finished = true; input.markAsFinished(); group.leave(); return }
                        }
                    }
                }
                group.notify(queue: .global()) { cont.resume() }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private var isCancelledNow: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
