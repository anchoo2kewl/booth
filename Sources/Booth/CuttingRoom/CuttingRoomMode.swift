import SwiftUI

/// Cutting Room: edit on a multi-track timeline (cuts, speed, callouts, cursor effects, captions), then send the
/// result to Booth to voice it.
struct CuttingRoomMode: BoothMode {
    let id = "cuttingRoom"
    let title = "Cutting Room"
    let systemImage = "scissors"

    func makeView(_ state: AppState) -> AnyView {
        AnyView(ComingNextView(title: "Cutting Room", systemImage: systemImage,
                               summary: "Cut, speed up, annotate and caption on a timeline, then send it to Booth to voice. Coming next."))
    }
}
