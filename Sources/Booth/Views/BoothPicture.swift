import CoreGraphics

extension VoiceOverCompositor {
    /// Booth's compositor for `p`: a Stage project's picture through its look, an edited project (callouts, several
    /// picture tracks, effects or transitions) through the standard compositor, anything else passed straight through.
    /// `preview` renders a Stage look at most 720 high (it scales, so it looks the same, only cheaper).
    static func forProject(_ p: Project, preview: Bool = false) throws -> VoiceOverCompositor {
        if StageProject.isStage(p) {
            let look = StageProject.look(p)
            if preview {
                var small = look
                small.outputHeight = min(look.outputHeight, 720)
                let src = CGSize(width: StageProject.recordingSource(p)?.width ?? 1920,
                                 height: StageProject.recordingSource(p)?.height ?? 1080)
                let comp = try StageCompositor.make(p, look: look, output: small.outputSize(screen: src), blurTaps: 4)
                return VoiceOverCompositor(picture: comp, renderSize: comp.outputSize)
            }
            let comp = try StageCompositor.make(p)
            return VoiceOverCompositor(picture: comp, renderSize: comp.outputSize)
        }
        return VoiceOverCompositor(picture: needsRendering(p) ? StandardCompositor() : nil)
    }

    /// Whether the picture can't be copied as-is: overlays, more than one picture track, or clip effects/transitions.
    static func needsRendering(_ p: Project) -> Bool {
        let tl = p.timeline
        if tl.tracks.contains(where: { $0.kind == .overlay && $0.hidden != true && !$0.clips.isEmpty }) { return true }
        let pictures = tl.tracks(.video).filter { $0.hidden != true && !$0.clips.isEmpty }
        if pictures.count > 1 { return true }
        return pictures.contains { t in
            !(t.effects ?? []).isEmpty || t.clips.contains { !($0.effects ?? []).isEmpty || Transition(clip: $0) != nil }
        }
    }
}
