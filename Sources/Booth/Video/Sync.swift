import Accelerate
import AVFoundation

enum VideoError: LocalizedError {
    case noAudioTrack, noVideoTrack, readFailed(String), writeFailed(String)
    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "The video has no audio track to sync against."
        case .noVideoTrack: return "The file has no video track."
        case let .readFailed(m): return "Couldn't read the video: \(m)"
        case let .writeFailed(m): return "Export failed: \(m)"
        }
    }
}

struct SyncResult: Codable, Equatable {
    /// Seconds into the video at which the take starts. Negative = take starts before the video.
    var offset: Double
    /// Peak height in standard deviations above the mean; > ~8 is a confident match.
    var confidence: Double
    var confident: Bool { confidence >= 8 }
}

enum VideoAudio {
    /// Decode a movie's first audio track to interleaved Float32 at `rate`, capped at `maxSeconds`.
    static func decode(_ url: URL, rate: Double, channels: Int = 1, maxSeconds: Double = 1800) async throws -> AudioBuffer {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw VideoError.noAudioTrack }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxSeconds, preferredTimescale: 600))
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw VideoError.readFailed(reader.error?.localizedDescription ?? "unknown") }
        var samples: [Float] = []
        samples.reserveCapacity(Int(rate * 600))
        while let sb = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var len = 0
            var ptr: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len,
                                              dataPointerOut: &ptr) == noErr, let ptr else { continue }
            ptr.withMemoryRebound(to: Float.self, capacity: len / 4) {
                samples.append(contentsOf: UnsafeBufferPointer(start: $0, count: len / 4))
            }
        }
        if reader.status == .failed { throw VideoError.readFailed(reader.error?.localizedDescription ?? "unknown") }
        return AudioBuffer(samples: samples, sampleRate: rate)
    }
}

enum Sync {
    static let rate = 8000.0

    /// GCC-PHAT cross-correlation of the take against the video's own audio.
    static func align(take: AudioBuffer, video: AudioBuffer) -> SyncResult {
        let a = take.sampleRate == rate ? take.samples : AudioIO.resample(take, to: rate).samples
        let b = video.sampleRate == rate ? video.samples : AudioIO.resample(video, to: rate).samples
        guard !a.isEmpty, !b.isEmpty else { return SyncResult(offset: 0, confidence: 0) }
        var n = 1
        while n < a.count + b.count { n <<= 1 }
        let fft = RealFFT(n: n)
        let h = n / 2
        var pa = [Float](repeating: 0, count: n), pb = pa
        pa.replaceSubrange(0..<a.count, with: a)
        pb.replaceSubrange(0..<b.count, with: b)
        var ar = [Float](repeating: 0, count: h), ai = ar, br = ar, bi = ar
        fft.forward(pa, &ar, &ai)
        fft.forward(pb, &br, &bi)
        // Cross spectrum B · conj(A), whitened (PHAT). vDSP packs DC/Nyquist into re[0]/im[0].
        var cr = [Float](repeating: 0, count: h), ci = cr
        for k in 0..<h {
            if k == 0 {
                cr[0] = br[0] * ar[0] >= 0 ? 1 : -1
                ci[0] = bi[0] * ai[0] >= 0 ? 1 : -1
                continue
            }
            let re = br[k] * ar[k] + bi[k] * ai[k]
            let im = bi[k] * ar[k] - br[k] * ai[k]
            let mag = max(sqrtf(re * re + im * im), 1e-12)
            cr[k] = re / mag; ci[k] = im / mag
        }
        var corr = [Float](repeating: 0, count: n)
        fft.inverse(&cr, &ci, &corr)

        var peak: Float = 0
        var idx: vDSP_Length = 0
        vDSP_maxvi(corr, 1, &peak, &idx, vDSP_Length(n))
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(corr, 1, nil, 1, &mean, &sd, vDSP_Length(n))
        let i = Int(idx)
        // Parabolic interpolation around the peak for sub-sample precision.
        let y0 = corr[(i - 1 + n) % n], y1 = corr[i], y2 = corr[(i + 1) % n]
        let denom = y0 - 2 * y1 + y2
        let frac = abs(denom) > 1e-12 ? Double(0.5 * (y0 - y2) / denom) : 0
        var lag = Double(i) + frac
        if lag > Double(h) { lag -= Double(n) }
        return SyncResult(offset: lag / rate, confidence: sd > 0 ? Double((peak - mean) / sd) : 0)
    }

    static func align(takeURL: URL, videoURL: URL) async throws -> SyncResult {
        let take = try AudioIO.load(takeURL)
        let video = try await VideoAudio.decode(videoURL, rate: rate)
        return align(take: take, video: video)
    }
}
