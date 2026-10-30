import AVKit
import SwiftUI

/// Cutting Room's window: the preview (exactly what export renders) beside an inspector for the selection, and the
/// timeline underneath.
struct CuttingRoomView: View {
    @ObservedObject var state: AppState
    @StateObject private var model: CuttingRoomModel

    init(state: AppState) {
        self.state = state
        _model = StateObject(wrappedValue: CuttingRoomModel(state: state))
    }

    var body: some View {
        if state.project == nil {
            ContentUnavailableView {
                Label("Open a project to edit", systemImage: "scissors")
            } description: {
                Text("Cut, speed up, annotate and add transitions on a timeline. Projects from Stage keep their zooms and cursor in step with every cut.")
            } actions: {
                ProjectMenu(state: state)
                Button("New Project…") { state.showNewProject = true }
            }
        } else {
            VSplitView {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack {
                            ProjectMenu(state: state)
                            Spacer()
                            if let f = model.exporting {
                                ProgressView(value: f).frame(width: 120)
                            }
                            Menu {
                                ForEach(ExportPreset.allCases.filter { $0 != .passthrough }) { p in Button(p.title) { model.export(p) } }
                            } label: { Label("Export", systemImage: "square.and.arrow.up") }
                                .fixedSize().disabled(model.exporting != nil)
                            Button { model.sendToBooth() } label: { Label("Voice in Booth", systemImage: "mic") }
                                .disabled(model.exporting != nil)
                                .help("Export the edit and open it in Booth to record a voice-over")
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        PreviewPane(model: model)
                    }
                    Divider()
                    CuttingInspector(model: model).frame(width: 300)
                }
                .frame(minHeight: 260)
                CuttingTimeline(model: model).frame(minHeight: 200, idealHeight: 300)
            }
        }
    }
}

/// Pick which project to edit.
struct ProjectMenu: View {
    @ObservedObject var state: AppState

    var body: some View {
        Menu {
            ForEach(state.projects) { p in Button(p.title) { state.openProject(p.id) } }
        } label: {
            Label(state.project?.title ?? "Projects", systemImage: "folder")
        }
        .fixedSize()
        .onAppear { if state.projects.isEmpty { state.refreshProjects() } }
    }
}

/// The player, with a click-to-place layer while a point is being picked.
private struct PreviewPane: View {
    @ObservedObject var model: CuttingRoomModel

    var body: some View {
        GeometryReader { g in
            let video = fitted(model.renderSize, in: g.size)
            ZStack(alignment: .topLeading) {
                Color.black
                VideoView(player: model.player)
                if model.pickingPoint != nil {
                    Rectangle().fill(Color.accentColor.opacity(0.08))
                        .frame(width: video.width, height: video.height).offset(x: video.minX, y: video.minY)
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { p in
                            model.pickedPoint(CGPoint(x: min(max(p.x / video.width, 0), 1), y: min(max(p.y / video.height, 0), 1)))
                        }
                        .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
                    Text("Click on the picture").font(.callout.weight(.medium)).padding(8)
                        .background(.regularMaterial, in: Capsule()).padding(10)
                }
            }
        }
        .frame(minWidth: 400, minHeight: 220)
    }

    private func fitted(_ s: CGSize, in box: CGSize) -> CGRect {
        guard s.width > 0, s.height > 0 else { return CGRect(origin: .zero, size: box) }
        let k = min(box.width / s.width, box.height / s.height)
        let w = s.width * k, h = s.height * k
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }
}
