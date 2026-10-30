import AppKit
import AVFoundation
import Foundation

/// Small pictures of media for timelines: filmstrip frames for video sources and peak envelopes for audio, made in the
/// background and cached by source file.
@MainActor
final class MediaPreviews: ObservableObject {
    static let shared = MediaPreviews()

    /// Thumbnails per source path, keyed by the second they show (rounded to `thumbStep`).
    @Published private(set) var thumbs: [String: [Int: CGImage]] = [:]
    /// Peak envelope per source path: one value (0…1) per `peakRate`th of a second.
    @Published private(set) var peaks: [String: [Float]] = [:]

    nonisolated static let thumbStep = 1.0
    nonisolated static let peakRate = 50.0

    private var thumbJobs: Set<String> = []
    private var peakJobs: Set<String> = []

    /// The thumbnail nearest `t` seconds into `url`, starting the strip's generation if needed.
    func thumbnail(_ url: URL, at t: Double, duration: Double) -> CGImage? {
        let key = url.path
        if thumbs[key] == nil, !thumbJobs.contains(key) { makeThumbs(url, duration: duration) }
        guard let strip = thumbs[key], !strip.isEmpty else { return nil }
        let k = Int((t / Self.thumbStep).rounded(.down))
        if let img = strip[k] { return img }
        return strip.min { abs($0.key - k) < abs($1.key - k) }?.value
    }

    func envelope(_ url: URL) -> [Float]? {
        let key = url.path
        if peaks[key] == nil, !peakJobs.contains(key) { makePeaks(url) }
        return peaks[key]
    }

    private func makeThumbs(_ url: URL, duration: Double) {
        let key = url.path
        thumbJobs.insert(key)
        let n = max(1, min(600, Int(duration / Self.thumbStep) + 1))
        Task.detached(priority: .utility) {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 160, height: 100)
            g.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            g.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            var out: [Int: CGImage] = [:]
            for k in 0..<n {
                if let img = try? await g.image(at: CMTime(seconds: Double(k) * Self.thumbStep, preferredTimescale: 600)).image { out[k] = img }
                // Publish early so the strip fills in as it's made.
                if k == 0 || k % 10 == 9 || k == n - 1 {
                    let snapshot = out
                    await MainActor.run { MediaPreviews.shared.thumbs[key] = snapshot }
                }
            }
        }
    }

    private func makePeaks(_ url: URL) {
        let key = url.path
        peakJobs.insert(key)
        Task.detached(priority: .utility) {
            let rate = 8000.0
            let samples: [Float]
            if ["wav", "aif", "aiff", "caf"].contains(url.pathExtension.lowercased()), let b = try? AudioIO.load(url) {
                samples = AudioIO.resample(b, to: rate).samples
            } else if let b = try? await VideoAudio.decode(url, rate: rate) {
                samples = b.samples
            } else {
                samples = []
            }
            let hop = Int(rate / Self.peakRate)
            var env: [Float] = []
            env.reserveCapacity(samples.count / max(hop, 1) + 1)
            var i = 0
            while i < samples.count {
                var m: Float = 0
                for j in i..<min(samples.count, i + hop) { m = max(m, abs(samples[j])) }
                env.append(m)
                i += hop
            }
            // Normalise to the loudest part so quiet recordings still read.
            let peak = max(env.max() ?? 0, 1e-4)
            let norm = env.map { min(1, sqrt($0 / peak)) }
            await MainActor.run { MediaPreviews.shared.peaks[key] = norm }
        }
    }
}
