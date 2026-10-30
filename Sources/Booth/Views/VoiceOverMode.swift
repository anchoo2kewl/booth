import SwiftUI

/// Booth's own mode: voice a video from its timed lines with the teleprompter, punch in lines and words, polish, export.
struct VoiceOverMode: BoothMode {
    let id = "booth"
    let title = "Booth"
    let systemImage = "mic"

    func makeView(_ state: AppState) -> AnyView { AnyView(MainView()) }

    /// Booth works on three tracks: the picture being voiced, the voice takes, and the timed lines.
    func prepare(_ project: inout Project) {
        project.timeline.withTrack(role: TrackRole.voice, kind: .audio, name: "Voice") { _ in }
        project.timeline.withTrack(role: TrackRole.script, kind: .text, name: "Script") { _ in }
    }

    var commands: [ModeCommand] {
        [
            ModeCommand(title: "Add Line", key: "n", modifiers: [.command, .shift]) { $0.addLine() },
            ModeCommand(title: "Split Line", key: "k", modifiers: [.command, .shift]) { $0.splitLine() },
            ModeCommand(title: "Merge With Next Line", key: "j", modifiers: [.command, .shift]) { $0.mergeLine() },
            ModeCommand(title: "Set Line Start to Playhead", key: "[", modifiers: .command) { $0.markLine(start: true) },
            ModeCommand(title: "Set Line Finish to Playhead", key: "]", modifiers: .command) { $0.markLine(start: false) },
            ModeCommand(title: "Delete Line") { $0.deleteLine() },
            ModeCommand(title: "Import Lines…") { $0.importLinesPanel() },
            ModeCommand(title: "Paste Lines…") { $0.showPasteLines = true },
            ModeCommand(title: "Draft Lines From the Video's Speech") { $0.draftLinesFromSpeech() },
            ModeCommand(title: "Export Lines…") { $0.exportLinesPanel() },
        ]
    }
}
