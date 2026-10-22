import AVKit
import SwiftUI

struct BoothApp: App {
    @StateObject private var state = AppState()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        if let url = Bundle.main.url(forResource: "Booth", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            NSApplication.shared.applicationIconImage = icon
        }
        DispatchQueue.main.async { NSApplication.shared.activate(ignoringOtherApps: true) }
    }

    var body: some Scene {
        WindowGroup("Booth") {
            MainView()
                .environmentObject(state)
                .frame(minWidth: 1100, minHeight: 720)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Script…") { state.openScriptPanel() }.keyboardShortcut("o")
            }
            CommandMenu("Take") {
                Button(state.playing ? "Pause" : "Play") { state.togglePlay() }
                    .keyboardShortcut(.return, modifiers: [.command])   // not Space: that would steal typing in line edits
                Button("Record Full Pass") { state.recordFull() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Redub Selected Line") { if let n = state.selectedLine { state.redub(line: n) } }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Redub Selected Words") { state.redubWords() }.keyboardShortcut("w", modifiers: [.command, .shift])
                Button("Stop") { state.stop() }.keyboardShortcut(.escape, modifiers: [])
            }
            CommandGroup(after: .windowArrangement) {
                OpenPrompterButton()
            }
        }

        Window("Teleprompter", id: "prompter") {
            PrompterView(large: true)
                .environmentObject(state)
                .frame(minWidth: 600, minHeight: 300)
                .background(Color.black)
        }
    }
}

/// `@State` is a macro in this SDK and the Command Line Tools don't ship its plugin, so local view state lives here.
final class LocalState<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}

struct OpenPrompterButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Teleprompter Window") { openWindow(id: "prompter") }.keyboardShortcut("t", modifiers: [.command, .shift])
    }
}

struct MainView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            if state.project != nil {
                ProjectView()
            } else {
                ContentUnavailableView("Pick a script", systemImage: "text.alignleft",
                                       description: Text("Scripts come from \(state.scriptsDir.path)"))
            }
        }
        .overlay(alignment: .bottom) { StatusBar() }
    }
}

struct StatusBar: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        if state.busy != nil || state.message != nil {
            HStack(spacing: 8) {
                if let b = state.busy { ProgressView().controlSize(.small); Text(b) }
                else if let m = state.message {
                    Text(m)
                    Button { state.message = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
            }
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 12)
        }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            List(selection: Binding(get: { state.project?.id }, set: { id in
                if let id, let url = state.scripts.first(where: { $0.deletingPathExtension().lastPathComponent == id }) {
                    state.open(url)
                }
            })) {
                Section {
                    ForEach(state.scripts, id: \.self) { url in
                        let id = url.deletingPathExtension().lastPathComponent
                        HStack {
                            Text(id)
                            Spacer()
                            if state.projectIDs.contains(id) {
                                Image(systemName: "waveform").foregroundStyle(.secondary).font(.caption)
                            }
                        }
                        .tag(id)
                    }
                } header: {
                    HStack {
                        Text("Scripts")
                        Spacer()
                        Button { state.chooseScriptsFolder() } label: { Image(systemName: "folder") }
                            .buttonStyle(.plain).help("Choose scripts folder")
                        Button { state.refreshScripts() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.plain).help("Rescan")
                    }
                }
            }
            Divider()
            InputPanel().padding(12)
        }
    }
}

struct InputPanel: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Input", selection: $state.deviceUID) {
                ForEach(state.devices) { Text($0.name).tag($0.uid) }
            }
            if let d = state.device, d.channelCount > 1 {
                Picker("Channel", selection: $state.channel) {
                    ForEach(0..<d.channelCount, id: \.self) { Text(d.channelNames[$0]).tag($0) }
                }
            }
            LevelMeter(meter: state.meterModel)
            MicTestPanel(test: state.micTest)
        }
        .labelsHidden()
    }
}

/// Peak meter, −60…0 dBFS, with marks at −24/−12/−6, a peak hold and a fixed-width readout
/// (so changing digits never nudge the layout).
struct LevelMeter: View {
    @ObservedObject var meter: MeterModel
    private let marks: [Double] = [-24, -12, -6]

    private func x(_ db: Double, _ w: CGFloat) -> CGFloat { w * CGFloat(max(0, min(1, (db + 60) / 60))) }
    private func color(_ db: Double) -> Color { db > -3 ? .red : db > -12 ? .yellow : .green }

    var body: some View {
        HStack(spacing: 8) {
            VStack(spacing: 2) {
                GeometryReader { g in
                    let w = g.size.width
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                        RoundedRectangle(cornerRadius: 4).fill(color(meter.db)).frame(width: x(meter.db, w))
                        Rectangle().fill(color(meter.hold)).frame(width: 2).offset(x: max(0, x(meter.hold, w) - 2))
                        ForEach(marks, id: \.self) { m in
                            Rectangle().fill(Color.primary.opacity(0.35)).frame(width: 1).offset(x: x(m, w))
                        }
                    }
                }
                .frame(height: 16)
                GeometryReader { g in
                    ZStack(alignment: .topLeading) {
                        ForEach(marks, id: \.self) { m in
                            Text("\(Int(m))").font(.system(size: 9).monospacedDigit()).foregroundStyle(.tertiary)
                                .fixedSize().position(x: x(m, g.size.width), y: 5)
                        }
                    }
                }
                .frame(height: 10)
            }
            Text(meter.hold > -60 ? String(format: "%.0f", meter.hold) : "−∞")
                .font(.callout.monospacedDigit().weight(.medium))
                .foregroundStyle(meter.hold > -3 ? Color.red : .secondary)
                .frame(width: 34, alignment: .trailing)
        }
        .help("Peak dBFS: aim for −12 to −6 on loud words")
    }
}

// MARK: - Video

struct VideoView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .none
        v.videoGravity = .resizeAspect
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}
