import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Choices in the New Project sheet.
@MainActor
final class NewProjectModel: ObservableObject {
    enum Source: String, CaseIterable, Identifiable {
        case blank = "Start empty: add lines as you go"
        case paste = "Paste text"
        case file = "Import a file (.md, .srt, .vtt, .txt)"
        case speech = "Draft from the video's speech"
        var id: String { rawValue }
    }

    @Published var video: URL?
    @Published var title = ""
    @Published var source = Source.blank
    @Published var text = ""
    @Published var file: URL?
    @Published var split = LineImport.Split.paragraphs
    @Published var working: String?
    @Published var error: String?

    var canCreate: Bool {
        guard video != nil, working == nil else { return false }
        switch source {
        case .blank, .speech: return true
        case .paste: return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .file: return file != nil
        }
    }

    func setVideo(_ url: URL) {
        video = url
        if title.isEmpty {
            title = ProjectStore.cleanStem(url).replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        }
    }

    func chooseVideo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setVideo(url)
    }

    func chooseFile(from dir: URL) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = LineImport.fileExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = dir
        guard panel.runModal() == .OK, let url = panel.url else { return }
        file = url
    }

    func create(in state: AppState) async -> Bool {
        guard let video else { return false }
        error = nil
        working = source == .speech ? "Transcribing the video's speech…" : "Creating…"
        defer { working = nil }
        do {
            let dur = try await AVURLAsset(url: video).load(.duration).seconds
            let lines: [ScriptLine]
            switch source {
            case .blank: lines = []
            case .paste: lines = LineImport.spread(LineImport.pieces(text, split: split), duration: dur)
            case .file: lines = try LineImport.lines(from: file!, duration: dur, split: split)
            case .speech:
                lines = try await Task.detached { try await ProjectStore.draftLines(fromAudioOf: video, duration: dur) }.value
            }
            let name = title.trimmingCharacters(in: .whitespaces)
            try await state.newProject(video: video, title: name.isEmpty ? nil : name, lines: lines)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

/// New Project: any video, plus where its lines come from.
struct NewProjectSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = NewProjectModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Project").font(.title2.weight(.semibold))
            Text("A project is a video and the lines you read over it.").foregroundStyle(.secondary)

            GroupBox {
                HStack {
                    Image(systemName: "film").foregroundStyle(.secondary)
                    Text(model.video?.lastPathComponent ?? "Drop a video here, or choose one")
                        .foregroundStyle(model.video == nil ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose Video…") { model.chooseVideo() }
                }
                .padding(4)
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let u = urls.first else { return false }
                model.setVideo(u)
                return true
            }

            TextField("Name", text: $model.title)

            Picker("Lines", selection: $model.source) {
                ForEach(NewProjectModel.Source.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.radioGroup)

            Group {
                switch model.source {
                case .blank:
                    Text("Play the video and use Add Line (⇧⌘N), then set each line's start and finish from the playhead (⌘[ and ⌘]).")
                case .paste:
                    TextEditor(text: $model.text)
                        .font(.body)
                        .frame(height: 150)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                    splitPicker
                case .file:
                    HStack {
                        Text(model.file?.lastPathComponent ?? "No file chosen").foregroundStyle(model.file == nil ? .secondary : .primary)
                        Spacer()
                        Button("Choose File…") { model.chooseFile(from: state.scriptsDir) }
                    }
                    if model.file?.pathExtension.lowercased() == "txt" { splitPicker }
                    Text(".srt, .vtt and .md keep their times. Plain text is spread over the video by length; adjust from there.")
                case .speech:
                    Text("Transcribes the video's own audio with whisper and starts a new line at each pause. Good for re-voicing a narrated video.")
                    if Transcriber.modelURL == nil || Transcriber.cliURL == nil {
                        Text("Whisper isn't installed: run scripts/install-models.sh first.").foregroundStyle(.orange)
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            if let e = model.error { Text(e).foregroundStyle(.red).font(.callout) }

            HStack {
                if let w = model.working { ProgressView().controlSize(.small); Text(w).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") {
                    Task { if await model.create(in: state) { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canCreate)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private var splitPicker: some View {
        Picker("One line per", selection: $model.split) {
            Text("Paragraph").tag(LineImport.Split.paragraphs)
            Text("Sentence").tag(LineImport.Split.sentences)
        }
        .pickerStyle(.segmented)
        .frame(width: 280)
    }
}

/// Paste text to replace the open project's lines.
struct PasteLinesSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var text = LocalState("")
    @StateObject private var split = LocalState(LineImport.Split.paragraphs)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Paste Lines").font(.title2.weight(.semibold))
            Text("Each paragraph (or sentence) becomes a line, spread over the video by length. Then set the times from the playhead.")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $text.value)
                .frame(height: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            Picker("One line per", selection: $split.value) {
                Text("Paragraph").tag(LineImport.Split.paragraphs)
                Text("Sentence").tag(LineImport.Split.sentences)
            }
            .pickerStyle(.segmented)
            .frame(width: 280)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Replace Lines") {
                    let t = text.value, s = split.value
                    dismiss()
                    DispatchQueue.main.async { state.pasteLines(t, split: s) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
