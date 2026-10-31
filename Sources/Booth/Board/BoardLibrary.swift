import AppKit
import SwiftUI

// Board's library: basics (text, shapes, lines, code, math, a graph), the scene's own sprites and images, and go-draw
// drawings, as tiles with thumbnails. A click adds one at the middle of the view with the chosen entrance at the
// playhead.

@MainActor
final class BoardThumbnails: ObservableObject {
    static let shared = BoardThumbnails()
    @Published var images: [String: NSImage] = [:]
    private var loading: Set<String> = []

    /// A go-draw drawing's SVG, fetched once per revision.
    func drawing(_ d: GoDrawClient.Summary) {
        let key = "godraw:\(d.id):\(d.updated_at ?? "")"
        guard images[key] == nil, !loading.contains(key) else { return }
        loading.insert(key)
        Task {
            if let data = try? await GoDrawClient.shared.exportSVG(d.id, revision: d.updated_at), let img = NSImage(data: data) { images[key] = img }
            loading.remove(key)
        }
    }

    func key(_ d: GoDrawClient.Summary) -> String { "godraw:\(d.id):\(d.updated_at ?? "")" }
}

struct BoardLibrary: View {
    @ObservedObject var model: BoardEditorModel
    @ObservedObject private var thumbs = BoardThumbnails.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var query = LocalState("")

    private let columns = [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 12)]

    private var assets: [(id: String, url: URL?)] {
        guard let d = model.doc, let a = d.scene["assets"] as? [String: Any] else { return [] }
        return a.keys.sorted().compactMap { k in
            guard let o = a[k] as? [String: Any], let src = o["src"] as? String else { return nil }
            return (k, src.hasPrefix("http") ? nil : d.url.appendingPathComponent(src))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Library").font(.title2.weight(.semibold))
                Spacer()
                Picker("Entrance", selection: $model.enterPreset) {
                    ForEach(BoardEditorModel.enterPresets, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 200)
                .help("How new things come in, at the playhead")
                Toggle("On screen", isOn: $model.onScreen).toggleStyle(.checkbox)
                    .help("Put new things on the screen layer (the camera doesn't move them) instead of in the world")
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(String(format: "Adds at the middle of the %@, entering at %.2f s.", model.onScreen ? "screen" : "camera's view", model.time))
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    section("Basics") {
                        tile("Text", system: "textformat") { model.addText() }
                        tile("Rectangle", system: "rectangle") { model.addShape("rect") }
                        tile("Ellipse", system: "circle") { model.addShape("ellipse") }
                        tile("Line", system: "line.diagonal") { model.addLine(arrow: false) }
                        tile("Arrow", system: "arrow.right") { model.addLine(arrow: true) }
                        tile("Code", system: "chevron.left.forwardslash.chevron.right") { model.addCode() }
                        tile("Math", system: "function") { model.addMath() }
                        tile("Graph", system: "chart.xyaxis.line") { model.addGraph() }
                    }
                    if !assets.isEmpty {
                        section("In this scene") {
                            ForEach(assets, id: \.id) { a in
                                tile(a.id, image: a.url.flatMap { NSImage(contentsOf: $0) }) { model.addSprite(asset: a.id) }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("go-draw").font(.headline)
                            TextField("Search drawings", text: $query.value).textFieldStyle(.roundedBorder).frame(width: 220)
                            Spacer()
                            Button("Reload") { Task { await model.loadDrawings() } }.controlSize(.small)
                            Button("New Sprite in go-draw…") { Task { await model.newSpriteInGoDraw() } }.controlSize(.small)
                        }
                        if model.drawings.isEmpty {
                            Text("No drawings (or go-draw isn't reachable; its token is in ~/Library/Application Support/Booth/godraw.json).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                            ForEach(model.drawings.filter { query.value.isEmpty || $0.title.localizedCaseInsensitiveContains(query.value) || $0.id.contains(query.value) }) { d in
                                tile(d.title.isEmpty ? d.id : d.title, image: thumbs.images[thumbs.key(d)]) {
                                    Task { await model.addSprite(from: d) }
                                }
                                .onAppear { thumbs.drawing(d) }
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .padding(18)
        .frame(width: 760, height: 560)
        .onAppear { if model.drawings.isEmpty { Task { await model.loadDrawings() } } }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) { content() }
        }
    }

    private func tile(_ title: String, system: String? = nil, image: NSImage? = nil, _ action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor))
                    if let image {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).padding(8)
                    } else {
                        Image(systemName: system ?? "photo").font(.system(size: 30)).foregroundStyle(.secondary)
                    }
                }
                .frame(height: 86)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.25)))
                Text(title).font(.caption).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }
}
