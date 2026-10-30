import SwiftUI

/// Stage: record the screen, camera and microphone, with the cursor and clicks captured separately so the
/// recording can be polished afterwards (smooth cursor, zoom on clicks, a framed background).
struct StageMode: BoothMode {
    let id = "stage"
    let title = "Stage"
    let systemImage = "record.circle"

    func makeView(_ state: AppState) -> AnyView {
        AnyView(ComingNextView(title: "Stage", systemImage: systemImage,
                               summary: "Record your screen, camera and mic, then polish it: smooth cursor, zoom on clicks, a framed background. Coming next."))
    }
}
