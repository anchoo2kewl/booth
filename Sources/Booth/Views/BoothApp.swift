import AVKit
import SwiftUI

struct BoothApp: App {
    @StateObject private var state = AppState()
    @StateObject private var updates = BoothUpdates()
    @AppStorage("autoInstallBoothUpdates") private var autoInstall = false

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        if let url = Bundle.main.url(forResource: "Booth", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            NSApplication.shared.applicationIconImage = icon
        }
        DispatchQueue.main.async { NSApplication.shared.activate(ignoringOtherApps: true) }
    }

    var body: some Scene {
        WindowGroup("Booth") {
            RootView()
                .environmentObject(updates)
                .onAppear { updates.start() }
                .environmentObject(state)
                .frame(minWidth: 1100, minHeight: 720)
                .onAppear { StageController.shared.app = state }   // Stage's global hotkeys work from launch
        }
        .commands {
            CommandGroup(after: .appInfo) {
                if updates.pending != nil {
                    Button("Restart to Update") { updates.restart(state) }
                } else {
                    Button(updates.available == nil ? "Check for Updates…" : "Install Update") {
                        updates.check(manual: true)
                    }.disabled(updates.busy)
                }
                Toggle("Automatically Install Updates", isOn: $autoInstall)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Project…") { state.showNewProject = true }.keyboardShortcut("n")
                Button("Import Script…") { state.openScriptPanel() }.keyboardShortcut("o")
            }
            CommandGroup(replacing: .undoRedo) {
                // Text fields keep their own undo while you type in them; otherwise ⌘Z steps through timeline edits.
                Button(state.undo.undoName.map { "Undo \($0)" } ?? "Undo") {
                    if Self.editingText { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) } else { state.undoEdit() }
                }
                .keyboardShortcut("z")
                Button(state.undo.redoName.map { "Redo \($0)" } ?? "Redo") {
                    if Self.editingText { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) } else { state.redoEdit() }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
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
            CommandMenu("Mode") {
                ForEach(Array(Modes.all.enumerated()), id: \.offset) { i, m in
                    Button(m.title) { state.switchMode(m.id) }
                        .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: .command)
                }
                Divider()
                ForEach(state.mode.commands) { c in
                    if let key = c.key {
                        Button(c.title) { c.action(state) }.keyboardShortcut(key, modifiers: c.modifiers)
                    } else {
                        Button(c.title) { c.action(state) }
                    }
                }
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
                .background(CaptureExcluded())   // readable while recording; recordings never show it
        }
    }
}

extension BoothApp {
    /// A text field (or text view) has the keyboard focus.
    @MainActor static var editingText: Bool { NSApp.keyWindow?.firstResponder is NSTextView }
}

/// The window's content: whichever mode is active, with the mode switcher in the toolbar.
struct RootView: View {
    @EnvironmentObject var updates: BoothUpdates
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // The project list stays in every mode, so any project is one click away whatever you're doing.
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            state.mode.makeView(state)
                .navigationTitle(state.project?.id ?? "Booth")
        }
            .toolbar {
                ToolbarItem(placement: .principal) { ModePicker() }
                ToolbarItem(placement: .primaryAction) {
                    if let version = updates.pending?.version {
                        Button("Restart to Update (\(version))") { updates.restart(state) }
                    } else if let version = updates.available {
                        Button("Install Booth \(version)") { updates.check(manual: true) }.disabled(updates.busy)
                    }
                }
                ToolbarItem(placement: .primaryAction) { JobsButton() }
            }
            .sheet(isPresented: $state.showNewProject) { NewProjectSheet().environmentObject(state) }
            .sheet(isPresented: $state.showPasteLines) { PasteLinesSheet().environmentObject(state) }
            .overlay(alignment: .bottom) { StatusBar() }
            .onChange(of: state.prompterRequests) { openWindow(id: "prompter") }
            .onAppear { Jobs.shared.state = state }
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
        Group {
            if state.project != nil {
                ProjectView()
            } else {
                ContentUnavailableView {
                    Label("Pick a project", systemImage: "text.alignleft")
                } description: {
                    Text("A project is a video and the lines you read over it. Start one from any video.")
                } actions: {
                    Button("New Project…") { state.showNewProject = true }
                }
            }
        }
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
            List(selection: Binding(get: { state.project?.id }, set: { id in if let id { state.openProject(id) } })) {
                Section {
                    if state.projects.isEmpty {
                        Text("No projects yet").foregroundStyle(.secondary)
                    }
                    ForEach(state.projects) { p in
                        ProjectRow(project: p)
                            .tag(p.id)
                            .contextMenu {
                                Button("Rename…") { rename(p) }
                                Button("Show in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([ProjectStore.root.appendingPathComponent(p.id)])
                                }
                                Divider()
                                Button("Move to Trash…", role: .destructive) { confirmTrash(p) }
                            }
                    }
                } header: {
                    HStack {
                        Text("Projects")
                        Spacer()
                        Button { state.showNewProject = true } label: { Image(systemName: "plus") }
                            .buttonStyle(.plain).help("New project from a video (⌘N)")
                        Button { state.openScriptPanel() } label: { Image(systemName: "square.and.arrow.down") }
                            .buttonStyle(.plain).help("Import a Booth .md script (⌘O)")
                    }
                }
                if !state.importableScripts.isEmpty {
                    Section {
                        ForEach(state.importableScripts, id: \.self) { url in
                            Button { state.open(url) } label: {
                                Label(url.deletingPathExtension().lastPathComponent, systemImage: "doc.text")
                            }
                            .buttonStyle(.plain)
                            .help("Make a project from \(url.lastPathComponent)")
                        }
                    } header: {
                        HStack {
                            Text("Scripts in \(state.scriptsDir.lastPathComponent)")
                            Spacer()
                            Button { state.chooseScriptsFolder() } label: { Image(systemName: "folder") }
                                .buttonStyle(.plain).help("Choose the scripts folder")
                        }
                    }
                }
            }
            Divider()
            InputPanel().padding(12)
        }
    }

    /// Short name (the folder, export file names, how MCP and scripts refer to it) and the full title.
    private func rename(_ p: ProjectSummary) {
        let a = NSAlert()
        a.messageText = "Rename “\(p.id)”"
        a.informativeText = "The short name is how the project is listed and what exports are called."
        let name = NSTextField(string: p.id), title = NSTextField(string: p.title)
        name.placeholderString = "Short name"
        title.placeholderString = "Title"
        let stack = NSStackView(views: [name, title])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: 54)
        for f in [name, title] { f.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        a.accessoryView = stack
        a.addButton(withTitle: "Rename")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = name
        if a.runModal() == .alertFirstButtonReturn {
            state.renameProject(p.id, to: name.stringValue, title: title.stringValue)
        }
    }

    private func confirmTrash(_ p: ProjectSummary) {
        let a = NSAlert()
        a.messageText = "Move “\(p.id)” to the Trash?"
        a.informativeText = "Its recordings go with it. The video\(p.script.map { " and \($0)" } ?? "") stay where they are."
        a.addButton(withTitle: "Move to Trash")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { state.trashProject(p.id) }
    }
}

struct ProjectRow: View {
    let project: ProjectSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(project.id).fontWeight(.semibold).lineLimit(1)
                Spacer()
                if project.recorded {
                    Image(systemName: "waveform").foregroundStyle(.secondary).font(.caption)
                }
            }
            Text("\(ScriptParser.format(project.duration)) · \(project.lineCount) line\(project.lineCount == 1 ? "" : "s")\(project.script.map { " · \($0)" } ?? "")")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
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
