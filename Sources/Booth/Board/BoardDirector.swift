import CoreGraphics
import Foundation

/// Proposes a shot list from a diagram and the voice-over lines: one camera move per line, elements revealed in
/// the order the diagram flows (and as soon as a line names them), connectors drawn once both ends are up, packets
/// flowing along what was just connected, named elements highlighted, and a pull back to the whole picture at
/// the end. The default should already be good, so edits are small.
enum BoardDirector {
    static func direct(diagram d: Diagram, lines raw: [ScriptLine], document doc: BoardDocument) -> [Shot] {
        let order = d.flowOrder()
        guard !order.isEmpty || !d.drawable.isEmpty else { return [] }
        let lines = raw.isEmpty ? syntheticBeats(order: order) : raw.sorted { $0.start < $1.start }
        let L = lines.count
        let links = d.links()
        let labelled = order

        // 1. Which shapes each line names.
        let mentioned: [[String]] = lines.map { l in
            labelled.map { ($0, score(label: d.element($0)?.label ?? d.element($0)?.name ?? "", line: l.text)) }
                .filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.prefix(3).map(\.0)
        }

        // 2. When each shape appears: the first line that names it, and never later than its place in the flow
        //    (so by line i, a matching share of the diagram is up). Everything is up by the last line.
        var revealLine: [String: Int] = [:]
        for (i, m) in mentioned.enumerated() { for id in m where revealLine[id] == nil { revealLine[id] = i } }
        for (k, id) in order.enumerated() {
            let byQuota = order.count <= 1 ? 0 : Int((Double(k) / Double(order.count) * Double(max(L - 1, 1))).rounded(.down))
            revealLine[id] = min(revealLine[id] ?? byQuota, byQuota)
        }
        // Containers (a box around two or more shapes) come up with their first member; decorations with the
        // shape they sit next to.
        let shapes = d.drawable.filter(\.isShape)
        var containers: [String: Int] = [:]
        for s in shapes where !order.contains(s.id) || s.label != nil {
            let inside = order.filter { $0 != s.id && s.bounds.insetBy(dx: -2, dy: -2).contains(d.element($0)!.bounds) }
            if inside.count >= 2, let first = inside.compactMap({ revealLine[$0] }).min() { containers[s.id] = first }
        }
        for (id, i) in containers { revealLine[id] = min(revealLine[id] ?? i, i) }
        for e in d.drawable where revealLine[e.id] == nil && !e.isConnector {
            if let near = d.nearestShape(to: e.center, among: order), let i = revealLine[near] { revealLine[e.id] = i }
            else { revealLine[e.id] = 0 }
        }
        var linkLine: [String: Int] = [:]
        for l in links {
            let ends = [l.from, l.to].compactMap { $0 }.compactMap { revealLine[$0] }
            if let i = ends.max() { linkLine[l.id] = i }
            else if let e = d.element(l.id), let near = d.nearestShape(to: e.center, among: order), let i = revealLine[near] { linkLine[l.id] = i }
            else { linkLine[l.id] = 0 }
        }

        // 3. One shot per line.
        let all = d.bounds
        var shots: [Shot] = []
        var prevFocus: CGRect = all
        for (i, line) in lines.enumerated() {
            let start = i == 0 ? 0 : max(shots.last!.start + 0.8, line.start - 0.3)
            let newShapes = order.filter { revealLine[$0] == i } + containers.keys.filter { revealLine[$0] == i && !order.contains($0) }.sorted()
            let decorations = d.drawable.filter { !$0.isConnector && revealLine[$0.id] == i && !newShapes.contains($0.id) && !order.contains($0.id) }.map(\.id)
            let newLinks = links.filter { linkLine[$0.id] == i }
            let named = mentioned[i]
            let focusIDs = Array(Set(newShapes.filter { !containers.keys.contains($0) } + named))
            var focus = rect(focusIDs + newLinks.map(\.id), in: d) ?? prevFocus
            let last = i == L - 1
            if last || focus.width * focus.height > 0.55 * all.width * all.height { focus = all }

            var shot = Shot(id: "shot-\(i + 1)", start: start, end: start + 1, target: focus == all ? .everything : .elements(focusIDs + newLinks.map(\.id)),
                            line: raw.isEmpty ? nil : line.n)
            let far = hypot(focus.midX - prevFocus.midX, focus.midY - prevFocus.midY) > 0.6 * max(prevFocus.width, focus.width)
            let lineLength = line.finish - line.start
            if i == 0 { shot.move = focus == all ? .drift : .push }
            else if last { shot.move = .pull }
            else if focus == all { shot.move = .ease }
            else if newLinks.count == 1 && newShapes.count == 1 && lineLength >= 2.5, let l = newLinks.first, l.from != nil, l.to != nil {
                shot.move = .track
                shot.target = .elements([l.id] + newShapes)
            } else if far && lineLength < 3 { shot.move = .whip }
            else if focus.width < prevFocus.width * 0.8 { shot.move = .push }
            else { shot.move = i % 4 == 2 ? .orbit : .ease }

            // Actions, relative to the shot's start; the words begin at `o`.
            let o = max(0, line.start - start)
            var acts: [ShotAction] = []
            let boxes = newShapes.filter { containers.keys.contains($0) }
            if !boxes.isEmpty { acts.append(ShotAction(kind: .draw, ids: boxes, at: max(0, o - 0.2), duration: 0.9)) }
            let appearing = newShapes.filter { !containers.keys.contains($0) }
            var shapeTime: [String: Double] = [:]
            for (j, id) in appearing.enumerated() {
                let at = o + 0.1 + 0.22 * Double(j)
                shapeTime[id] = at
                acts.append(ShotAction(kind: .reveal, ids: [id], at: at, duration: 0.6))
            }
            if !decorations.isEmpty { acts.append(ShotAction(kind: .reveal, ids: decorations, at: o + 0.25, duration: 0.6)) }
            for l in newLinks {
                let ends = [l.from, l.to].compactMap { $0 }.compactMap { shapeTime[$0] }
                acts.append(ShotAction(kind: .draw, ids: [l.id], at: (ends.max() ?? o) + 0.35, duration: nil))
            }
            shot.actions = acts
            shots.append(shot)
            prevFocus = focus
        }
        // Close each shot at the next one's start; the last holds through the tail.
        for i in shots.indices {
            shots[i].end = i + 1 < shots.count ? shots[i + 1].start : max(lines[i].finish + doc.tail, shots[i].start + 2)
        }
        // Flow and highlights need the final lengths.
        for i in shots.indices {
            let len = shots[i].end - shots[i].start
            let o = max(0, lines[i].start - shots[i].start)
            let drawn = shots[i].actions.filter { $0.kind == .draw }.flatMap(\.ids).filter { id in links.contains { $0.id == id } }
            if !drawn.isEmpty, len - o > 2.2 {
                let at = (shots[i].actions.filter { $0.kind == .draw }.map(\.at).max() ?? o) + 0.7
                if len - at > 1.2 { shots[i].actions.append(ShotAction(kind: .flow, ids: Array(drawn.prefix(3)), at: at, duration: len - at)) }
            }
            let named = mentioned[i]
            let emphatic = lines[i].text.lowercased().range(of: #"\b(block|blocks|blocked|stop|stops|stopped|deny|denied|reject|only|never|check|checks|checked)\b"#, options: .regularExpression) != nil
            if !named.isEmpty {
                let revealed = shots[i].actions.filter { $0.kind == .reveal }.flatMap(\.ids)
                let at = named.allSatisfy(revealed.contains) ? o + 0.9 : o + 0.35
                shots[i].actions.append(ShotAction(kind: .highlight, ids: named, at: at, duration: min(1.8, max(0.8, len - at - 0.2)),
                                                   color: emphatic ? "#B4532A" : nil))
                if emphatic, named.count <= 2, order.count >= 6, len - at > 1.4 {
                    shots[i].actions.append(ShotAction(kind: .dim, ids: named, at: at, duration: len - at - 0.3))
                }
            }
        }
        return shots
    }

    /// With no lines, a walk through the diagram: about one beat per two shapes, 3 s each.
    private static func syntheticBeats(order: [String]) -> [ScriptLine] {
        let n = max(1, Int((Double(order.count) / 2).rounded(.up)))
        return (0..<n).map { i in ScriptLine(n: i + 1, start: 0.5 + Double(i) * 3, finish: 0.5 + Double(i) * 3 + 2.6, onScreen: "", text: "", original: "") }
    }

    static func rect(_ ids: [String], in d: Diagram) -> CGRect? {
        let rs = ids.compactMap { d.element($0)?.bounds }.filter { !$0.isNull }
        guard let f = rs.first else { return nil }
        return rs.dropFirst().reduce(f) { $0.union($1) }
    }

    // MARK: Matching words to labels

    private static let synonyms: [String: String] = [
        "database": "db", "databases": "db", "postgres": "db", "sql": "db", "datastore": "db",
        "authentication": "auth", "login": "auth", "logins": "auth", "identity": "auth", "sso": "auth",
        "users": "user", "customer": "user", "customers": "user", "people": "user",
        "gateway": "api", "endpoint": "api", "endpoints": "api", "apis": "api",
        "logs": "log", "logged": "log", "audit": "log", "record": "log", "records": "log", "recorded": "log",
        "agents": "agent", "llm": "model", "llms": "model", "models": "model",
        "tools": "tool", "mcp": "tool", "queues": "queue", "caches": "cache", "files": "file", "repos": "repo",
        "repository": "repo", "checkpoint": "shield", "policy": "shield", "firewall": "shield",
    ]
    private static let stop: Set<String> = ["the", "and", "for", "with", "that", "this", "you", "your", "our", "its", "are", "was",
                                             "from", "into", "what", "when", "then", "they", "them", "has", "have", "can", "not"]

    static func tokens(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 && !stop.contains($0) }.map { w in
            if let syn = synonyms[w] { return syn }
            if w.count > 3, w.hasSuffix("s"), !w.hasSuffix("ss") { return synonyms[String(w.dropLast())] ?? String(w.dropLast()) }
            return w
        }
    }

    /// How strongly a line names a label: shared words, plus a bonus when the whole label appears.
    static func score(label: String, line: String) -> Double {
        let lt = Set(tokens(label)), wt = Set(tokens(line))
        guard !lt.isEmpty, !wt.isEmpty else { return 0 }
        let shared = Double(lt.intersection(wt).count)
        guard shared > 0 else { return 0 }
        let whole = line.lowercased().contains(label.lowercased()) ? 1.0 : 0
        return shared / Double(lt.count) + whole
    }
}
