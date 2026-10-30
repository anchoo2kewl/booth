import SwiftUI

/// Cutting Room: edit on a multi-track timeline (cuts, speed, freeze frames, transitions, callouts, redaction,
/// cursor effects), then export or send the result to Booth to voice it.
struct CuttingRoomMode: BoothMode {
    let id = "cuttingRoom"
    let title = "Cutting Room"
    let systemImage = "scissors"

    func makeView(_ state: AppState) -> AnyView { AnyView(CuttingRoomView(state: state)) }

    /// A Stage recording's segments are on the recording clock and its streams are linked (older projects are
    /// brought up to date).
    func prepare(_ project: inout Project) {
        if StageProject.isStage(project) { StageProject.migrate(&project) }
    }

    // Single keys (S, J/K/L, I/O, M, ⌫) work while the timeline has focus; these are the menu versions.
    var commands: [ModeCommand] {
        [
            ModeCommand(title: "Split at Playhead", key: "b", modifiers: .command) { _ in CuttingRoomCommands.run { $0.splitAtPlayhead() } },
            ModeCommand(title: "Ripple Delete", key: .delete, modifiers: [.command, .shift]) { _ in CuttingRoomCommands.run { $0.deleteSelection(ripple: true) } },
            ModeCommand(title: "Add Marker") { _ in CuttingRoomCommands.run { $0.addMarker() } },
            ModeCommand(title: "Freeze Frame at Playhead") { _ in CuttingRoomCommands.run { $0.freezeAtPlayhead() } },
            ModeCommand(title: "Close Gaps") { _ in CuttingRoomCommands.run { $0.closeGaps() } },
            ModeCommand(title: "Add Text") { _ in CuttingRoomCommands.run { $0.addAnnotation(.text) } },
            ModeCommand(title: "Add Arrow") { _ in CuttingRoomCommands.run { $0.addAnnotation(.arrow) } },
            ModeCommand(title: "Add Blur Box") { _ in CuttingRoomCommands.run { $0.addAnnotation(.blur) } },
        ]
    }
}

/// The Cutting Room model currently on screen, for menu commands.
@MainActor
enum CuttingRoomCommands {
    weak static var current: CuttingRoomModel?
    static func run(_ f: (CuttingRoomModel) -> Void) { if let m = current { f(m) } }
}
