import Foundation

/// The user's go-draw server (draw.biswas.me by default): diagrams are kept there, edited in its editor, and read
/// by Board. Configuration lives in `~/Library/Application Support/Booth/godraw.json` (mode 0600, never in the repo):
/// `{"base": "https://draw.biswas.me/draw", "token": "…"}`; `BOOTH_GODRAW_BASE` / `BOOTH_GODRAW_TOKEN` override it.
struct GoDrawClient: Sendable {
    struct Config: Codable {
        var base: String = "https://draw.biswas.me/draw"
        var token: String?
    }

    struct Summary: Codable, Hashable, Identifiable {
        var id: String
        var title: String
        var updated_at: String?
    }

    enum GoDrawError: LocalizedError {
        case http(Int, String), bad(String)
        var errorDescription: String? {
            switch self {
            case let .http(code, what): "go-draw \(what): HTTP \(code)"
            case let .bad(m): "go-draw: \(m)"
            }
        }
    }

    var base: URL
    var token: String?

    static var configURL: URL { Processor.supportDir.appendingPathComponent("godraw.json") }

    static func loadConfig() -> Config {
        var c = (try? Data(contentsOf: configURL)).flatMap { try? JSONDecoder().decode(Config.self, from: $0) } ?? Config()
        let env = ProcessInfo.processInfo.environment
        if let b = env["BOOTH_GODRAW_BASE"], !b.isEmpty { c.base = b }
        if let t = env["BOOTH_GODRAW_TOKEN"], !t.isEmpty { c.token = t }
        return c
    }

    static func saveConfig(_ c: Config) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(c).write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    static var shared: GoDrawClient {
        let c = loadConfig()
        return GoDrawClient(base: URL(string: c.base) ?? URL(string: "https://draw.biswas.me/draw")!, token: c.token)
    }

    func editURL(_ id: String) -> URL { base.appendingPathComponent(id).appendingPathComponent("edit") }
    func viewURL(_ id: String) -> URL { base.appendingPathComponent(id) }

    /// An id from an id or any go-draw URL (…/draw/<id>, …/draw/<id>/edit).
    static func id(from ref: String) -> String {
        guard ref.contains("/") else { return ref }
        let parts = ref.split(separator: "/").map(String.init)
        if let i = parts.lastIndex(of: "draw"), i + 1 < parts.count { return parts[i + 1] }
        return parts.last { !["edit", "data", "outline", "export.svg"].contains($0) } ?? ref
    }

    private func request(_ url: URL, method: String = "GET", body: Any? = nil) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.httpMethod = method
        // Cloudflare in front of the server blocks default user agents.
        r.setValue("Mozilla/5.0 (Macintosh) Booth", forHTTPHeaderField: "User-Agent")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    private func send(_ r: URLRequest, _ what: String) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw GoDrawError.http(code, what) }
        return data
    }

    func list() async throws -> [Summary] {
        let d = try await send(request(base.appendingPathComponent("api/list")), "list")
        struct L: Decodable { var drawings: [Summary] }
        return try JSONDecoder().decode(L.self, from: d).drawings
    }

    /// The scene and its revision (the server's updated_at).
    func fetch(_ id: String) async throws -> (diagram: Diagram, revision: String?, raw: Data) {
        let d = try await send(request(base.appendingPathComponent(id).appendingPathComponent("data")), "data")
        let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:]
        var diagram = try Diagram.decode(d)
        if diagram.title.isEmpty { diagram.title = o["title"] as? String ?? id }
        return (diagram, o["updated_at"] as? String, d)
    }

    func create(title: String) async throws -> String {
        let d = try await send(request(base.appendingPathComponent("api/new"), method: "POST", body: ["name": title]), "new")
        guard let id = (try JSONSerialization.jsonObject(with: d) as? [String: Any])?["id"] as? String else { throw GoDrawError.bad("no id") }
        return id
    }

    /// Replace a drawing's scene. `elements` are go-draw element dictionaries.
    func save(_ id: String, title: String, elements: [[String: Any]]) async throws {
        _ = try await send(request(base.appendingPathComponent(id).appendingPathComponent("save"), method: "POST",
                                   body: ["title": title, "scene": ["version": 1, "elements": elements]]), "save")
    }

    func delete(_ id: String) async throws {
        _ = try await send(request(base.appendingPathComponent("api").appendingPathComponent(id).appendingPathComponent("delete"), method: "POST"), "delete")
    }
}
