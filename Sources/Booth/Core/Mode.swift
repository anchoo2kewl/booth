import SwiftUI

/// A way of working on a project. Booth (voice-over with a teleprompter), Stage (record the screen) and
/// Cutting Room (edit) are the three built in; each contributes its own main view, optional inspector panel and
/// menu commands, and all of them work on the same project.
@MainActor
protocol BoothMode {
    var id: String { get }
    var title: String { get }
    var systemImage: String { get }
    /// The mode's main view. It gets the shared app state: projects, the open project, playback, services.
    func makeView(_ state: AppState) -> AnyView
    /// Extra inspector panel shown for the open project, if the mode has one.
    func inspector(_ state: AppState) -> AnyView?
    /// Commands for the Mode menu while this mode is active.
    var commands: [ModeCommand] { get }
    /// Give a project the tracks this mode works with, when it's opened (a no-op when they're already there).
    func prepare(_ project: inout Project)
}

extension BoothMode {
    func inspector(_ state: AppState) -> AnyView? { nil }
    var commands: [ModeCommand] { [] }
    func prepare(_ project: inout Project) {}
}

struct ModeCommand: Identifiable {
    var id: String { title }
    var title: String
    var key: KeyEquivalent?
    var modifiers: EventModifiers = .command
    var action: @MainActor (AppState) -> Void
}

/// Every mode the app knows, in switcher order. Add a mode by implementing `BoothMode` and listing it here.
@MainActor
enum Modes {
    static let all: [any BoothMode] = [VoiceOverMode(), StageMode(), CuttingRoomMode(), BoardMode()]
    static func mode(_ id: String) -> any BoothMode { all.first { $0.id == id } ?? all[0] }
}

/// The toolbar's mode switcher.
struct ModePicker: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Picker("Mode", selection: Binding(get: { state.modeID }, set: { state.switchMode($0) })) {
            ForEach(Modes.all, id: \.id) { m in
                Label(m.title, systemImage: m.systemImage).tag(m.id)
            }
        }
        .pickerStyle(.segmented)
        .labelStyle(.titleAndIcon)
        .fixedSize()
        .disabled(state.recording != nil)
        .help("Booth voices a video, Stage records your screen, Cutting Room edits, Board makes a motion video")
    }
}

/// Placeholder for a mode that isn't built yet.
struct ComingNextView: View {
    let title: String
    let systemImage: String
    let summary: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(summary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
