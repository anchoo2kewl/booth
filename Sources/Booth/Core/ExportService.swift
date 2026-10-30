import AVFoundation
import Foundation

/// What to export as.
enum ExportPreset: String, CaseIterable, Codable, Identifiable {
    /// The source picture copied as-is (no re-encode) with the new soundtrack: AAC in .mp4, 24-bit PCM in .mov.
    /// Only for compositors that leave the picture untouched (Booth).
    case passthrough
    case h264
    case hevc
    case prores
    case audioM4A
    case audioWAV

    var id: String { rawValue }

    var title: String {
        switch self {
        case .passthrough: "Original picture + new audio"
        case .h264: "MP4 (H.264)"
        case .hevc: "MP4 (HEVC)"
        case .prores: "MOV (ProRes 422)"
        case .audioM4A: "Audio only (M4A)"
        case .audioWAV: "Audio only (WAV)"
        }
    }

    var fileExtension: String {
        switch self {
        case .passthrough, .h264, .hevc: "mp4"
        case .prores: "mov"
        case .audioM4A: "m4a"
        case .audioWAV: "wav"
        }
    }

    var isAudioOnly: Bool { self == .audioM4A || self == .audioWAV }
}

enum ExportService {
    static let rate = 48000.0

    /// Export a project. `audio` is a finished soundtrack to use (Booth passes its processed take); without one,
    /// the compositor renders the mix.
    /// `renderSize` and `fps` set the picture for rendered presets (default: the source's).
    static func export(_ p: Project, compositor: any Compositor, audio: URL?, preset: ExportPreset, to url: URL,
                       renderSize: CGSize? = nil, fps: Double? = nil,
                       progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try? FileManager.default.removeItem(at: url)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("booth-export-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        func soundtrack() throws -> URL {
            if let audio { return audio }
            try AudioIO.save(try compositor.renderAudio(p, rate: rate), to: tmp, format: .float32)
            return tmp
        }

        switch preset {
        case .passthrough:
            guard compositor.passthroughVideo else { throw VideoError.writeFailed("This project's picture is rendered; pick an encoding preset") }
            let take = try soundtrack()
            try await Export.run(videoURL: p.videoURL, takeURL: take, to: url, options: ExportOptions(), progress: progress)

        case .audioWAV:
            let take = try soundtrack()
            try AudioIO.save(try AudioIO.load(take), to: url, format: .pcm24)
            progress?(1)

        case .audioM4A:
            let comp = AVMutableComposition()
            try await CompositionBuilder.addAudio(try soundtrack(), to: comp, limit: p.timeline.duration)
            try await run(comp, videoComposition: nil, preset: AVAssetExportPresetAppleM4A, type: .m4a, to: url, progress: progress)

        case .h264, .hevc, .prores:
            let built = try await CompositionBuilder.build(p, compositor: compositor, renderSize: renderSize, fps: fps)
            try await CompositionBuilder.addAudio(try soundtrack(), to: built.composition, limit: p.timeline.duration)
            let avPreset = preset == .h264 ? AVAssetExportPresetHighestQuality
                : preset == .hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetAppleProRes422LPCM
            try await run(built.composition, videoComposition: built.videoComposition, preset: avPreset,
                          type: preset == .prores ? .mov : .mp4, to: url, progress: progress)
        }
    }

    private static func run(_ asset: AVAsset, videoComposition: AVVideoComposition?, preset: String, type: AVFileType,
                            to url: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw VideoError.writeFailed("Export preset \(preset) isn't available here")
        }
        session.videoComposition = videoComposition
        let watcher = Task {
            for await state in session.states(updateInterval: 0.2) {
                if case let .exporting(p) = state { progress?(p.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }
        try await session.export(to: url, as: type)
        progress?(1)
    }
}
