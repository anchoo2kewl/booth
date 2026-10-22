import AVKit
import SwiftUI

struct BoothApp: App {
    @StateObject private var state = AppState()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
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
        VStack(alignment: .leading, spacing: 8) {
            Picker("Input", selection: $state.deviceUID) {
                ForEach(state.devices) { Text($0.name).tag($0.uid) }
            }
            if let d = state.device, d.channelCount > 1 {
                Picker("Channel", selection: $state.channel) {
                    ForEach(0..<d.channelCount, id: \.self) { Text(d.channelNames[$0]).tag($0) }
                }
            }
            LevelMeter(db: state.levelDb)
        }
        .labelsHidden()
    }
}

struct LevelMeter: View {
    var db: Double
    var body: some View {
        GeometryReader { g in
            let f = max(0, min(1, (db + 60) / 60))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(.quaternary)
                RoundedRectangle(cornerRadius: 3)
                    .fill(db > -3 ? Color.red : db > -12 ? Color.yellow : Color.green)
                    .frame(width: g.size.width * f)
            }
        }
        .frame(height: 8)
        .help(String(format: "Peak %.0f dBFS: aim for −12 to −6 on loud words", db))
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
