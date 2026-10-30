import SwiftUI

/// Stage: record the screen, camera and microphone, with the cursor and clicks captured separately so the
/// recording can be polished afterwards (smooth cursor, zoom on clicks, a framed background).
struct StageMode: BoothMode {
    let id = "stage"
    let title = "Stage"
    let systemImage = "record.circle"

    func makeView(_ state: AppState) -> AnyView { AnyView(StageView()) }

    var commands: [ModeCommand] {
        [
            ModeCommand(title: "Start or Stop Recording", key: "2", modifiers: [.command, .shift]) { _ in StageController.shared.toggleRecord() },
            ModeCommand(title: "Pause or Resume Recording", key: "p", modifiers: [.command, .shift]) { _ in StageController.shared.togglePause() },
            ModeCommand(title: "Add Marker", key: "m", modifiers: [.command, .shift]) { _ in StageController.shared.mark() },
            ModeCommand(title: "Select Area to Record…") { _ in StageController.shared.selectRegion() },
        ]
    }
}
