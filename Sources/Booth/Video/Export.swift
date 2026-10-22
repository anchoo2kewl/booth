import AVFoundation

struct ExportOptions: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable { case replace, mix }
    var mode = Mode.replace
    /// Seconds into the video where the take starts (from `Sync`, plus any nudge).
    var offset = 0.0
    var takeGainDb = 0.0
    var videoGainDb = -12.0
}

enum Export {
    static let rate = 48000.0

    /// Render the final stereo soundtrack for the whole video length.
    static func soundtrack(take: AudioBuffer, videoURL: URL, duration: Double, options o: ExportOptions) async throws -> [Float] {
        let frames = Int(duration * rate)
        var out = [Float](repeating: 0, count: frames * 2)
        let t = take.sampleRate == rate ? take.samples : AudioIO.resample(take, to: rate).samples
        let tg = DSP.dbToGain(o.takeGainDb)
        let start = Int((o.offset * rate).rounded())
        for i in 0..<t.count {
            let j = start + i
            if j < 0 { continue }
            if j >= frames { break }
            let v = t[i] * tg
            out[2 * j] = v; out[2 * j + 1] = v
        }
        if o.mode == .mix, let v = try? await VideoAudio.decode(videoURL, rate: rate, channels: 2, maxSeconds: duration + 1) {
            let vg = DSP.dbToGain(o.videoGainDb)
            let n = min(v.samples.count, out.count)
            for i in 0..<n { out[i] += v.samples[i] * vg }
        }
        let p = DSP.peak(out)
        if p > 0.98 { DSP.applyGain(&out, db: DSP.gainToDb(0.98) - DSP.gainToDb(p)) }
        return out
    }

    /// Video passthrough (no re-encode) + new soundtrack. `.mov` gets 24-bit PCM, anything else AAC 256k.
    static func run(videoURL: URL, takeURL: URL, to outURL: URL, options: ExportOptions,
                    progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let asset = AVURLAsset(url: videoURL)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else { throw VideoError.noVideoTrack }
        let duration = try await asset.load(.duration).seconds
        let transform = try await vTrack.load(.preferredTransform)
        let formats = try await vTrack.load(.formatDescriptions)

        // 1. Soundtrack to a temp WAV.
        let take = try AudioIO.load(takeURL)
        let mixed = try await soundtrack(take: take, videoURL: videoURL, duration: duration, options: options)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("booth-mix-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let w = try WavWriter(url: tmp, sampleRate: Int(rate), channels: 2, format: .float32)
        try w.write(mixed)
        try w.close()
        progress?(0.1)

        // 2. Mux.
        try? FileManager.default.removeItem(at: outURL)
        let isMov = outURL.pathExtension.lowercased() == "mov"
        let writer = try AVAssetWriter(outputURL: outURL, fileType: isMov ? .mov : .mp4)

        let vReader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
        vOut.alwaysCopiesSampleData = false
        vReader.add(vOut)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formats.first)
        vIn.transform = transform
        vIn.expectsMediaDataInRealTime = false
        writer.add(vIn)

        let aAsset = AVURLAsset(url: tmp)
        guard let aTrack = try await aAsset.loadTracks(withMediaType: .audio).first else { throw VideoError.noAudioTrack }
        let aReader = try AVAssetReader(asset: aAsset)
        let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        aReader.add(aOut)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        let aSettings: [String: Any] = isMov
            ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
               AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
               AVLinearPCMIsNonInterleaved: false, AVChannelLayoutKey: layoutData]
            : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
               AVEncoderBitRateKey: 256_000, AVChannelLayoutKey: layoutData]
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        aIn.expectsMediaDataInRealTime = false
        writer.add(aIn)

        guard vReader.startReading(), aReader.startReading() else {
            throw VideoError.readFailed((vReader.error ?? aReader.error)?.localizedDescription ?? "unknown")
        }
        guard writer.startWriting() else { throw VideoError.writeFailed(writer.error?.localizedDescription ?? "unknown") }
        writer.startSession(atSourceTime: .zero)

        let box = PumpBox(writer: writer, vIn: vIn, vOut: vOut, aIn: aIn, aOut: aOut, duration: duration, progress: progress)
        await box.pump()
        if writer.status == .failed { throw VideoError.writeFailed(writer.error?.localizedDescription ?? "unknown") }
        if vReader.status == .failed || aReader.status == .failed {
            writer.cancelWriting()
            throw VideoError.readFailed((vReader.error ?? aReader.error)?.localizedDescription ?? "unknown")
        }
        await writer.finishWriting()
        if writer.status != .completed { throw VideoError.writeFailed(writer.error?.localizedDescription ?? "unknown") }
        progress?(1)
    }

    /// Lightweight preview: video + take (and optionally original audio) at the chosen offset, no rendering.
    static func previewItem(videoURL: URL, takeURL: URL, options o: ExportOptions) async throws -> AVPlayerItem {
        let video = AVURLAsset(url: videoURL), take = AVURLAsset(url: takeURL)
        let comp = AVMutableComposition()
        let vDur = try await video.load(.duration)
        let full = CMTimeRange(start: .zero, duration: vDur)
        var params: [AVMutableAudioMixInputParameters] = []
        if let vt = try await video.loadTracks(withMediaType: .video).first,
           let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try ct.insertTimeRange(full, of: vt, at: .zero)
            ct.preferredTransform = try await vt.load(.preferredTransform)
        }
        if o.mode == .mix, let at = try await video.loadTracks(withMediaType: .audio).first,
           let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try ct.insertTimeRange(full, of: at, at: .zero)
            let p = AVMutableAudioMixInputParameters(track: ct)
            p.setVolume(min(DSP.dbToGain(o.videoGainDb), 1), at: .zero)
            params.append(p)
        }
        if let tt = try await take.loadTracks(withMediaType: .audio).first,
           let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let tDur = try await take.load(.duration)
            let skip = max(0, -o.offset)
            let at = max(0, o.offset)
            let len = min(tDur.seconds - skip, vDur.seconds - at)
            if len > 0 {
                let range = CMTimeRange(start: CMTime(seconds: skip, preferredTimescale: 48000),
                                        duration: CMTime(seconds: len, preferredTimescale: 48000))
                try ct.insertTimeRange(range, of: tt, at: CMTime(seconds: at, preferredTimescale: 48000))
            }
            let p = AVMutableAudioMixInputParameters(track: ct)
            p.setVolume(min(DSP.dbToGain(o.takeGainDb), 1), at: .zero)
            params.append(p)
        }
        let item = AVPlayerItem(asset: comp)
        let mix = AVMutableAudioMix()
        mix.inputParameters = params
        item.audioMix = mix
        return item
    }
}

/// Drives both writer inputs on their own queues until each source is drained.
private final class PumpBox: @unchecked Sendable {
    let writer: AVAssetWriter
    let vIn: AVAssetWriterInput, vOut: AVAssetReaderTrackOutput
    let aIn: AVAssetWriterInput, aOut: AVAssetReaderTrackOutput
    let duration: Double
    let progress: (@Sendable (Double) -> Void)?

    init(writer: AVAssetWriter, vIn: AVAssetWriterInput, vOut: AVAssetReaderTrackOutput,
         aIn: AVAssetWriterInput, aOut: AVAssetReaderTrackOutput, duration: Double,
         progress: (@Sendable (Double) -> Void)?) {
        self.writer = writer; self.vIn = vIn; self.vOut = vOut; self.aIn = aIn; self.aOut = aOut
        self.duration = duration; self.progress = progress
    }

    func pump() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            group.enter(); group.enter()
            pumpOne(vIn, vOut, DispatchQueue(label: "booth.export.video"), report: true) { group.leave() }
            pumpOne(aIn, aOut, DispatchQueue(label: "booth.export.audio"), report: false) { group.leave() }
            group.notify(queue: .global()) { cont.resume() }
        }
    }

    private func pumpOne(_ input: AVAssetWriterInput, _ output: AVAssetReaderTrackOutput, _ q: DispatchQueue,
                         report: Bool, done: @escaping () -> Void) {
        var finished = false
        input.requestMediaDataWhenReady(on: q) { [self] in
            while input.isReadyForMoreMediaData && !finished {
                guard writer.status == .writing, let sb = output.copyNextSampleBuffer() else {
                    finished = true
                    input.markAsFinished()
                    done()
                    return
                }
                if report, duration > 0 {
                    let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                    if t.isFinite { progress?(0.1 + 0.9 * min(t / duration, 1)) }
                }
                if !input.append(sb) {
                    finished = true
                    input.markAsFinished()
                    done()
                    return
                }
            }
        }
    }
}
