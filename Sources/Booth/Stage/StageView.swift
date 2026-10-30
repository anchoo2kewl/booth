import AVFoundation
import SwiftUI

/// Stage's main view: what to record and with what, the record button, and this project's recordings.
struct StageView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var c = StageController.shared

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !c.missing.isEmpty { PermissionsPanel(c: c) }
                    SourceSection(c: c)
                    InputsSection(c: c)
                    OptionsSection(c: c)
                    RecordButton(c: c)
                    if let m = c.message {
                        HStack(alignment: .top) {
                            Text(m).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            Spacer()
                            Button { c.message = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                        }
                    }
                }
                .padding(20)
            }
            .frame(width: 380)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                if c.useCamera, let cam = c.cameraPreview {
                    CameraPreview(session: cam.session)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .frame(maxHeight: 260)
                }
                RecordingsList(c: c)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear { c.appeared(state) }
        .onDisappear { c.disappeared() }
    }
}

private struct PermissionsPanel: View {
    @ObservedObject var c: StageController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Booth needs a few permissions", systemImage: "lock.shield").font(.headline)
            ForEach(c.missing) { p in
                VStack(alignment: .leading, spacing: 4) {
                    Text("**\(p.title)** \(p.why).").font(.callout)
                    HStack {
                        Button("Ask") { p.request(); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { c.refreshPermissions() } }
                        Button("Open System Settings") { p.openSettings() }
                        if p.needsRelaunch {
                            Text("then quit and reopen Booth").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .controlSize(.small)
                }
            }
            Button("Check again") { c.refreshPermissions(); Task { await c.refreshSources() } }.controlSize(.small)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct SourceSection: View {
    @ObservedObject var c: StageController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Record").font(.headline)
            Picker("Record", selection: $c.sourceKind) {
                ForEach(StageController.SourceKind.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch c.sourceKind {
            case .display:
                Picker("Display", selection: $c.displayID) {
                    ForEach(c.displays) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
            case .window:
                HStack {
                    Picker("Window", selection: Binding(get: { c.windowID ?? 0 }, set: { c.windowID = $0 == 0 ? nil : $0 })) {
                        if c.windows.isEmpty { Text("No windows (needs Screen Recording)").tag(CGWindowID(0)) }
                        ForEach(c.windows) { Text($0.name).lineLimit(1).tag($0.id) }
                    }
                    .labelsHidden()
                    Button { Task { await c.refreshSources() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Refresh the window list")
                }
            case .region:
                HStack {
                    Button(c.region == nil ? "Select Area…" : "Select Again…") { c.selectRegion() }
                    if let r = c.region {
                        Text("\(Int(r.width)) × \(Int(r.height)) at \(Int(r.minX)), \(Int(r.minY))")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct InputsSection: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var c: StageController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Inputs").font(.headline)
            Toggle("Microphone", isOn: $c.useMic)
            if c.useMic {
                Picker("Mic", selection: $state.deviceUID) {
                    ForEach(state.devices) { Text($0.name).tag($0.uid) }
                }
                .labelsHidden()
                LevelMeter(meter: state.meterModel)
            }
            Toggle("Camera", isOn: $c.useCamera)
            if c.useCamera {
                Picker("Camera", selection: $c.cameraID) {
                    if c.cameras.isEmpty { Text("No camera found").tag("") }
                    ForEach(c.cameras) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
            }
            Toggle("System audio", isOn: $c.useSystemAudio)
                .help("Everything your Mac plays, except Booth itself")
        }
    }
}

private struct OptionsSection: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var c: StageController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Options").font(.headline)
            Picker("Frame rate", selection: $c.fps) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
            }
            .pickerStyle(.segmented)
            Toggle("Count down 3, 2, 1", isOn: $c.countdown)
            Toggle("Record Booth's own windows", isOn: $c.includeBooth)
                .help("The teleprompter and the recording controls are never recorded either way")
            if let p = state.project {
                Picker("Save to", selection: $c.intoNewProject) {
                    Text("This project (\(p.title))").tag(false)
                    Text("A new project").tag(true)
                }
            } else {
                Text("Saves as a new project.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

private struct RecordButton: View {
    @ObservedObject var c: StageController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { c.toggleRecord() } label: {
                HStack {
                    Image(systemName: c.phase.active ? "stop.fill" : "record.circle")
                    Text(label)
                }
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(c.phase.active ? .gray : .red)
            .disabled(c.phase == .finishing)
            Text("⌘⇧2 start / stop · ⌘⇧P pause · ⌘⇧M marker — from any app")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var label: String {
        switch c.phase {
        case .idle: return "Record"
        case let .countdown(n): return "Starting in \(n)…"
        case .recording: return "Stop  \(c.format(c.elapsed))"
        case .paused: return "Stop (paused)  \(c.format(c.elapsed))"
        case .finishing: return "Saving…"
        }
    }
}

private struct RecordingsList: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var c: StageController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(state.project.map { "Recordings in \($0.title)" } ?? "Recordings").font(.headline)
            let recs = state.project?.recordings ?? []
            if recs.isEmpty {
                Text("Nothing recorded yet. Record, then voice it in Booth or edit it in Cutting Room.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(recs, id: \.source.id) { r in
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.dashed.badge.record").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.manifest?.id ?? r.source.id).font(.callout.weight(.medium))
                        Text(summary(r.manifest)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let p = state.project {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([r.source.url(in: p.dir)]) } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless).help("Show in Finder")
                    }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func summary(_ m: RecordingManifest?) -> String {
        guard let m else { return "missing recording.json" }
        var parts = [c.format(m.duration), "\(m.source.pixelSize.first ?? 0)×\(m.source.pixelSize.last ?? 0)"]
        let streams = ["camera": "camera", "mic": "mic", "system": "system audio"].compactMap { m.streams[$0.key] == nil ? nil : $0.value }
        if !streams.isEmpty { parts.append(streams.sorted().joined(separator: ", ")) }
        if !m.markers.isEmpty { parts.append("\(m.markers.count) marker\(m.markers.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }
}

/// A live camera preview.
struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        v.layer = layer
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        if let l = v.layer as? AVCaptureVideoPreviewLayer, l.session !== session { l.session = session }
    }
}
