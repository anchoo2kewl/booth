import Foundation

/// The editing ops beyond the basic set (see MotionDocument): direct manipulation, keyframes, timing, stacking,
/// locking and grouping. The editor and the MCP `motion` tool use these same ops.
///
///     {"op": "move", "id": "…" | "ids": […], "x": 100, "y": 80 | "dx": 10, "dy": -4, "at": 3.2}
///     {"op": "resize", "id": "…", "w": 400, "h": 200 | "by": 1.2, "keep_aspect": true, "x": …, "y": …, "at": 3.2}
///     {"op": "set", "id": "…", "props": {"rotation": 15}, "at": 3.2}      (`at`: auto-key, see autoKeyOps)
///     {"op": "edit_key", "id": "…", "prop": "x", "t": 3.2, "to": 3.6, "value": 420, "ease": "power2.out"}
///     {"op": "unkey", "id": "…", "prop": "x", "t": 3.2}                  (no prop: every key of the element at t)
///     {"op": "edit_anim", "id": "<animation id>", "start": 2, "duration": 0.8, "ease": "expo.out", "params": {…}}
///     {"op": "ease", "ease": "sine.inOut", "anim": "<id>" | "shot": "<id>" | "id": "…", "t": 3.2, "prop": "x"}
///     {"op": "z", "id": "…", "to": "front" | "back" | "forward" | "backward" | 12, "above": "<id>", "below": "<id>"}
///     {"op": "lock", "id": "…" | "ids": […], "on": true}
///     {"op": "hide", "id": "…" | "ids": […], "on": true}
///     {"op": "duplicate", "id": "…", "new_id": "…", "dx": 30, "dy": 30}
///     {"op": "group", "ids": […], "id": "…", "name": "…"}
///     {"op": "ungroup", "id": "…"}
///     {"op": "unbeat", "id": "b3"}
extension MotionDocument {
    /// Props the player can key (others are only base values).
    static let keyable: Set<String> = ["x", "y", "rotation", "scale", "scaleX", "scaleY", "rotateY", "opacity", "draw", "blur", "dotT"]

    static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }
    static func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    static func ids(_ op: [String: Any]) -> [String] {
        if let a = op["ids"] as? [String] { return a }
        return (op["id"] as? String).map { [$0] } ?? []
    }

    func index(_ id: String) -> Int? { elements.firstIndex { $0["id"] as? String == id } }

    /// `base`, or `base-2`, `base-3`… if that's taken.
    func freeID(_ base: String, avoiding more: Set<String> = []) -> String {
        let taken = Set(elements.compactMap { $0["id"] as? String }).union(more)
        if !taken.contains(base) { return base }
        var i = 2
        while taken.contains("\(base)-\(i)") { i += 1 }
        return "\(base)-\(i)"
    }

    func isLocked(_ id: String) -> Bool { element(id)?["locked"] as? Bool == true }
    func isHidden(_ id: String) -> Bool { props(id)["visible"] as? Bool == false }

    // MARK: Keys

    /// A prop's value when nothing animates it (the player's defaults).
    func baseValue(_ id: String, _ prop: String) -> Double {
        if let v = Self.num(props(id)[prop]) { return v }
        return ["opacity", "scale", "scaleX", "scaleY", "draw"].contains(prop) ? 1 : 0
    }

    /// Every key of `id` (or of one prop), as (animation id, prop, time, value, ease).
    func keys(_ id: String, prop: String? = nil) -> [(anim: String, prop: String, t: Double, value: Double?, ease: String?)] {
        var out: [(String, String, Double, Double?, String?)] = []
        for a in animations where a["target"] as? String == id {
            guard let tracks = a["tracks"] as? [String: Any] else { continue }
            for (k, v) in tracks where prop == nil || k == prop {
                for key in v as? [[Any]] ?? [] {
                    guard let t = Self.num(key.first) else { continue }
                    out.append((a["id"] as? String ?? "", k, t, key.count > 1 ? Self.num(key[1]) : nil, key.count > 2 ? key[2] as? String : nil))
                }
            }
        }
        return out.sorted { $0.2 < $1.2 }
    }

    func keyTimes(_ id: String, prop: String? = nil) -> [Double] {
        var out: [Double] = []
        for k in keys(id, prop: prop) where !out.contains(where: { abs($0 - k.t) < 1e-6 }) { out.append(k.t) }
        return out
    }

    /// A keyed prop at time t, as the player samples it (keys only; presets aren't included).
    func valueAt(_ id: String, _ prop: String, _ t: Double) -> Double {
        let ks = keys(id, prop: prop).filter { $0.value != nil }
        guard let first = ks.first else { return baseValue(id, prop) }
        if t <= first.t { return first.value! }
        for i in 1..<max(1, ks.count) where i < ks.count {
            if t < ks[i].t {
                let a = ks[i - 1], b = ks[i], span = b.t - a.t
                let k = span <= 0 ? 1 : Self.ease(b.ease)((t - a.t) / span)
                return a.value! + (b.value! - a.value!) * k
            }
        }
        return ks.last!.value!
    }

    /// GSAP's eases by name, closely enough for reading a value back (elastic, bounce and steps read as linear).
    static func ease(_ name: String?) -> (Double) -> Double {
        let n = (name ?? "power2.inOut").lowercased()
        if n == "none" || n == "linear" || n.hasPrefix("power0") { return { $0 } }
        let parts = n.split(separator: ".", maxSplits: 1).map(String.init)
        let family = parts[0], kind = parts.count > 1 ? parts[1] : "out"
        func shaped(_ fin: @escaping (Double) -> Double) -> (Double) -> Double {
            if kind.hasPrefix("inout") { return { p in p < 0.5 ? fin(p * 2) / 2 : 1 - fin((1 - p) * 2) / 2 } }
            if kind.hasPrefix("in") { return fin }
            return { p in 1 - fin(1 - p) }
        }
        let powers = ["power1": 2.0, "quad": 2, "power2": 3, "cubic": 3, "power3": 4, "quart": 4, "power4": 5, "quint": 5, "strong": 5]
        if let e = powers[family] { return shaped { pow($0, e) } }
        switch family {
        case "sine": return shaped { 1 - cos($0 * .pi / 2) }
        case "expo": return shaped { $0 == 0 ? 0 : pow(2, 10 * ($0 - 1)) }
        case "circ": return shaped { 1 - sqrt(max(0, 1 - $0 * $0)) }
        case "back":
            let s = kind.split(separator: "(").dropFirst().first.flatMap { Double($0.dropLast()) } ?? 1.70158
            return shaped { $0 * $0 * ((s + 1) * $0 - s) }
        default: return { $0 }
        }
    }

    /// Set (or add) the key of `prop` at t, in whichever animation already keys it there, else in `k-<id>`.
    /// Without `ease`, an existing key keeps its own.
    mutating func setKey(_ id: String, _ prop: String, _ t: Double, _ value: Any, ease: String?) {
        var anims = animations
        for (ai, a) in anims.enumerated() where a["target"] as? String == id {
            guard var tracks = a["tracks"] as? [String: Any], var ks = tracks[prop] as? [[Any]],
                  let i = ks.firstIndex(where: { abs((Self.num($0.first) ?? -1) - t) < 1e-6 }) else { continue }
            var k: [Any] = [ks[i][0], value]
            if let ease { k.append(ease) } else if ks[i].count > 2 { k.append(ks[i][2]) }
            ks[i] = k
            tracks[prop] = ks
            anims[ai]["tracks"] = tracks
            setAnimations(anims)
            return
        }
        let aid = "k-\(id)"
        var a = anims.first { $0["id"] as? String == aid } ?? ["id": aid, "target": id, "tracks": [String: Any]()]
        var tracks = a["tracks"] as? [String: Any] ?? [:]
        var ks = tracks[prop] as? [[Any]] ?? []
        var k: [Any] = [t, value]
        if let ease { k.append(ease) }
        ks.append(k)
        ks.sort { (Self.num($0.first) ?? 0) < (Self.num($1.first) ?? 0) }
        tracks[prop] = ks
        a["tracks"] = tracks
        if let i = anims.firstIndex(where: { $0["id"] as? String == aid }) { anims[i] = a } else { anims.append(a) }
        setAnimations(anims)
    }

    /// Auto-key: props set at time t. When t is at or after the element's first key, keyable props become keys at t
    /// (a prop keyed for the first time also gets a key holding its old value at the first key's time); otherwise, and
    /// for props that can't be keyed, the base value changes.
    func autoKeyOps(_ id: String, _ props: [String: Any], at t: Double) -> [[String: Any]] {
        guard let first = keyTimes(id).first, t >= first - 1e-6 else { return [["op": "set", "id": id, "props": props]] }
        var rest: [String: Any] = [:], ops: [[String: Any]] = []
        for k in props.keys.sorted() {
            let v = props[k]!
            guard Self.keyable.contains(k), let n = Self.num(v) else { rest[k] = v; continue }
            if keyTimes(id, prop: k).isEmpty, abs(first - t) > 1e-6 {
                ops.append(["op": "key", "id": id, "prop": k, "t": first, "value": baseValue(id, k)])
            }
            ops.append(["op": "key", "id": id, "prop": k, "t": Self.r2(t), "value": n])
        }
        if !rest.isEmpty { ops.insert(["op": "set", "id": id, "props": rest], at: 0) }
        return ops
    }

    /// The element is keyed at or before t (auto-key writes keys there).
    func keyedAt(_ id: String, _ t: Double) -> Bool { keyTimes(id).first.map { t >= $0 - 1e-6 } ?? false }

    /// A prop's value at t when keyed there, else its base value.
    func current(_ id: String, _ prop: String, at t: Double?) -> Double {
        if let t, !keys(id, prop: prop).isEmpty { return valueAt(id, prop, t) }
        return baseValue(id, prop)
    }

    // MARK: Moves and sizes

    private func moveProps(_ id: String, _ op: [String: Any], at t: Double?) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, d) in [("x", "dx"), ("y", "dy")] {
            if let v = Self.num(op[k]) { out[k] = (v * 10).rounded() / 10 }
            else if let dv = Self.num(op[d]) { out[k] = ((current(id, k, at: t) + dv) * 10).rounded() / 10 }
        }
        return out
    }

    private func resizeProps(_ id: String, _ op: [String: Any]) throws -> [String: Any] {
        let p = props(id), type = element(id)?["type"] as? String ?? ""
        let pw = Self.num(p["w"]), ph = Self.num(p["h"])
        var w = Self.num(op["w"]), h = Self.num(op["h"])
        var out: [String: Any] = [:]
        if let by = Self.num(op["by"]) {
            if let pw { w = pw * by }
            if let ph { h = ph * by }
            if pw == nil, ["text", "code", "math"].contains(type) { out["size"] = Self.r2((Self.num(p["size"]) ?? (type == "math" ? 56 : type == "code" ? 28 : 24)) * by) }
            if pw == nil, ph == nil, out["size"] == nil { out["scale"] = Self.r2(baseValue(id, "scale") * by) }
        } else if op["keep_aspect"] as? Bool == true, let pw, let ph, pw > 0, ph > 0 {
            if let ww = w, op["h"] == nil { h = ww * ph / pw } else if let hh = h, op["w"] == nil { w = hh * pw / ph }
        }
        if let w { out["w"] = (max(1, w) * 10).rounded() / 10 }
        if let h { out["h"] = (max(1, h) * 10).rounded() / 10 }
        for k in ["x", "y"] { if let v = Self.num(op[k]) { out[k] = (v * 10).rounded() / 10 } }
        guard !out.isEmpty else { throw MotionError.bad("resize needs w, h or by") }
        return out
    }

    /// set / move / resize with `at`: through auto-key. A resize where the element is keyed becomes a scale key.
    mutating func applyAtTime(_ op: [String: Any]) throws -> String {
        let kind = op["op"] as? String ?? ""
        let t = Self.num(op["at"]) ?? 0
        var log: [String] = []
        let ids = Self.ids(op)
        guard !ids.isEmpty else { throw MotionError.bad("\(kind) needs id") }
        for id in ids {
            guard element(id) != nil else { throw MotionError.notFound(id) }
            var props: [String: Any]
            switch kind {
            case "move": props = moveProps(id, op, at: t)
            case "resize":
                props = try resizeProps(id, op)
                if keyedAt(id, t) {
                    let p = self.props(id)
                    let factor = (Self.num(props["w"]).flatMap { w in Self.num(p["w"]).map { w / max($0, 1e-6) } })
                        ?? (Self.num(props["h"]).flatMap { h in Self.num(p["h"]).map { h / max($0, 1e-6) } })
                        ?? (Self.num(props["size"]).flatMap { s in Self.num(p["size"]).map { s / max($0, 1e-6) } })
                        ?? Self.num(op["by"]) ?? 1
                    for k in ["w", "h", "size"] { props[k] = nil }
                    props["scale"] = (current(id, "scale", at: t) * factor * 1000).rounded() / 1000
                }
            default:
                props = op["props"] as? [String: Any] ?? [:]
                var meta: [String: Any] = ["op": "set", "id": id, "props": [String: Any]()]
                var any = false
                for key in ["name", "parent", "layer", "locked"] where op[key] != nil { meta[key] = op[key]; any = true }
                if any { _ = try apply(meta) }
            }
            for o in autoKeyOps(id, props, at: t) { log.append(try apply(o)) }
        }
        return log.joined(separator: "; ")
    }

    // MARK: The other ops

    mutating func applyEdit(_ kind: String, _ op: [String: Any]) throws -> String {
        switch kind {
        case "move", "resize":
            let ids = Self.ids(op)
            guard !ids.isEmpty else { throw MotionError.bad("\(kind) needs id or ids") }
            for id in ids {
                guard element(id) != nil else { throw MotionError.notFound(id) }
                let props = kind == "move" ? moveProps(id, op, at: nil) : try resizeProps(id, op)
                guard !props.isEmpty else { throw MotionError.bad("move needs x, y, dx or dy") }
                _ = try apply(["op": "set", "id": id, "props": props])
            }
            return "\(kind == "move" ? "moved" : "resized") \(ids.joined(separator: ","))"

        case "edit_key", "unkey":
            guard let id = op["id"] as? String, let t = Self.num(op["t"]) else { throw MotionError.bad("\(kind) needs id, t (and prop)") }
            let prop = op["prop"] as? String
            let to = Self.num(op["to"]), value = op["value"]
            var anims = animations, n = 0
            for ai in anims.indices where anims[ai]["target"] as? String == id {
                guard var tracks = anims[ai]["tracks"] as? [String: Any] else { continue }
                for (k, v) in tracks where prop == nil || k == prop {
                    var ks = v as? [[Any]] ?? []
                    guard let i = ks.firstIndex(where: { abs((Self.num($0.first) ?? -1) - t) < 0.005 }) else { continue }
                    n += 1
                    var key = ks.remove(at: i)
                    if kind == "edit_key" {
                        if let to {
                            key[0] = Self.r2(max(0, to))
                            ks.removeAll { abs((Self.num($0.first) ?? -1) - Self.r2(max(0, to))) < 1e-6 }
                        }
                        if let value { if key.count > 1 { key[1] = value } else { key.append(value) } }
                        if let e = op["ease"] {
                            if e is NSNull || (e as? String)?.isEmpty == true { if key.count > 2 { key.removeLast(key.count - 2) } }
                            else if key.count > 2 { key[2] = e } else { key.append(e) }
                        }
                        ks.append(key)
                        ks.sort { (Self.num($0.first) ?? 0) < (Self.num($1.first) ?? 0) }
                    }
                    tracks[k] = ks.isEmpty ? nil : ks
                }
                anims[ai]["tracks"] = tracks
            }
            guard n > 0 else { throw MotionError.notFound("key \(id)\(prop.map { ".\($0)" } ?? "") @\(t)") }
            anims.removeAll { a in a["preset"] == nil && (a["tracks"] as? [String: Any])?.isEmpty == true }
            setAnimations(anims)
            return "\(kind == "unkey" ? "removed" : "edited") \(n) key\(n == 1 ? "" : "s") \(id)\(prop.map { ".\($0)" } ?? "") @\(t)"

        case "edit_anim":
            guard let aid = op["id"] as? String else { throw MotionError.bad("edit_anim needs id (an animation id)") }
            var anims = animations
            guard let i = anims.firstIndex(where: { $0["id"] as? String == aid }) else { throw MotionError.notFound(aid) }
            var fields = op["animation"] as? [String: Any] ?? op.filter { !["op", "id"].contains($0.key) }
            fields["id"] = nil
            for k in ["start", "duration"] { if let v = Self.num(fields[k]) { fields[k] = Self.r2(max(k == "duration" ? 0.01 : 0, v)) } }
            if let tg = fields["target"] as? String, element(tg) == nil { throw MotionError.notFound(tg) }
            anims[i] = Self.merge(anims[i], fields)
            setAnimations(anims)
            return "edited \(aid) \(fields.keys.sorted().joined(separator: ","))"

        case "ease":
            guard let e = op["ease"] else { throw MotionError.bad("ease needs ease") }
            if let aid = op["anim"] as? String { return try apply(["op": "edit_anim", "id": aid, "ease": e]) }
            if let sid = op["shot"] as? String {
                guard shots.contains(where: { $0["id"] as? String == sid }) else { throw MotionError.notFound(sid) }
                return try apply(["op": "shot", "shot": ["id": sid, "ease": e]])
            }
            var o: [String: Any] = ["op": "edit_key", "id": op["id"] ?? "", "t": op["t"] ?? -1, "ease": e]
            if let p = op["prop"] { o["prop"] = p }
            return try apply(o)

        case "z":
            guard let id = op["id"] as? String, let i = index(id) else { throw MotionError.notFound(op["id"] as? String ?? "") }
            var els = elements
            let me = els[i], par = me["parent"] as? String, lay = me["layer"] as? String ?? "world"
            func z(_ j: Int) -> Double { Self.num((els[j]["props"] as? [String: Any])?["z"]) ?? 0 }
            let sibs = els.indices.filter { j in
                let e = els[j]
                return e["parent"] as? String == par && (par != nil || (e["layer"] as? String ?? "world") == lay)
            }.sorted { (z($0), $0) < (z($1), $1) }
            if let n = Self.num(op["to"]) {
                _ = try apply(["op": "set", "id": id, "props": ["z": n]])
                return "z \(id) \(n)"
            }
            let pos = sibs.firstIndex(of: i)!
            var other: Int?, after = true
            switch op["to"] as? String {
            case "front": other = sibs.last
            case "back": other = sibs.first; after = false
            case "forward": other = pos + 1 < sibs.count ? sibs[pos + 1] : nil
            case "backward": other = pos > 0 ? sibs[pos - 1] : nil; after = false
            default:
                if let a = op["above"] as? String { other = index(a) } else if let b = op["below"] as? String { other = index(b); after = false }
                guard other != nil else { throw MotionError.bad("z needs to: front|back|forward|backward|<number>, above or below") }
            }
            guard let o = other, o != i else { return "z \(id) unchanged" }
            let oid = els[o]["id"] as? String ?? ""
            var e = me
            var p = e["props"] as? [String: Any] ?? [:]
            p["z"] = z(o)
            e["props"] = p
            els.remove(at: i)
            let at = els.firstIndex { $0["id"] as? String == oid }!
            els.insert(e, at: after ? at + 1 : at)
            setElements(els)
            return "z \(id) \(after ? "above" : "below") \(oid)"

        case "lock", "hide":
            let ids = Self.ids(op)
            guard !ids.isEmpty else { throw MotionError.bad("\(kind) needs id or ids") }
            let on = op["on"] as? Bool ?? true
            var els = elements
            for id in ids {
                guard let i = els.firstIndex(where: { $0["id"] as? String == id }) else { throw MotionError.notFound(id) }
                if kind == "lock" { els[i]["locked"] = on ? true : nil } else {
                    var p = els[i]["props"] as? [String: Any] ?? [:]
                    p["visible"] = on ? false : nil
                    els[i]["props"] = p
                }
            }
            setElements(els)
            return "\(on ? "" : "un")\(kind == "lock" ? "locked" : "hid") \(ids.joined(separator: ","))".replacingOccurrences(of: "unhid", with: "showed")

        case "duplicate":
            guard let id = op["id"] as? String, element(id) != nil else { throw MotionError.notFound(op["id"] as? String ?? "") }
            let tree = subtree(id)
            var map: [String: String] = [:]
            map[id] = (op["new_id"] as? String).map { freeID($0) } ?? freeID(id)
            for e in elements { if let eid = e["id"] as? String, tree.contains(eid), eid != id { map[eid] = freeID(eid, avoiding: Set(map.values)) } }
            var copies: [[String: Any]] = []
            for e in elements {
                guard let eid = e["id"] as? String, let nid = map[eid] else { continue }
                var c = e
                c["id"] = nid
                if let par = e["parent"] as? String, let np = map[par] { c["parent"] = np }
                if eid == id {
                    var p = c["props"] as? [String: Any] ?? [:]
                    p["x"] = (Self.num(p["x"]) ?? 0) + (Self.num(op["dx"]) ?? 30)
                    p["y"] = (Self.num(p["y"]) ?? 0) + (Self.num(op["dy"]) ?? 30)
                    c["props"] = p
                }
                copies.append(c)
            }
            var els = elements
            let last = els.lastIndex { tree.contains($0["id"] as? String ?? "") } ?? els.count - 1
            els.insert(contentsOf: copies, at: last + 1)
            setElements(els)
            var anims = animations
            var taken = Set(anims.compactMap { $0["id"] as? String })
            for a in animations {
                guard let tg = a["target"] as? String, let nt = map[tg] else { continue }
                var c = a
                c["target"] = nt
                var aid = (a["id"] as? String ?? "a").replacingOccurrences(of: tg, with: nt)
                if taken.contains(aid) { var n = 2; while taken.contains("\(aid)-\(n)") { n += 1 }; aid = "\(aid)-\(n)" }
                taken.insert(aid)
                c["id"] = aid
                anims.append(c)
            }
            setAnimations(anims)
            return "duplicated \(id) → \(map[id]!)" + (copies.count > 1 ? " (+\(copies.count - 1) inside)" : "")

        case "group":
            let ids = Self.ids(op)
            guard !ids.isEmpty else { throw MotionError.bad("group needs ids") }
            for id in ids where element(id) == nil { throw MotionError.notFound(id) }
            let first = element(ids[0])!
            let par = first["parent"] as? String, lay = first["layer"] as? String
            guard ids.allSatisfy({ element($0)?["parent"] as? String == par && (par != nil || element($0)?["layer"] as? String == lay) }) else {
                throw MotionError.bad("group: the elements must share a parent and layer")
            }
            let gid = (op["id"] as? String).map { freeID($0) } ?? freeID("group")
            let x0 = ids.map { Self.num(props($0)["x"]) ?? 0 }.min()!, y0 = ids.map { Self.num(props($0)["y"]) ?? 0 }.min()!
            let z = ids.map { Self.num(props($0)["z"]) ?? 0 }.max()!
            var g: [String: Any] = ["id": gid, "type": "group", "props": ["x": x0, "y": y0, "z": z]]
            if let n = op["name"] as? String { g["name"] = n }
            if let par { g["parent"] = par }
            if let lay { g["layer"] = lay }
            var els = elements
            for id in ids {
                let i = els.firstIndex { $0["id"] as? String == id }!
                els[i]["parent"] = gid
                els[i]["layer"] = nil
                var p = els[i]["props"] as? [String: Any] ?? [:]
                p["x"] = (Self.num(p["x"]) ?? 0) - x0
                p["y"] = (Self.num(p["y"]) ?? 0) - y0
                els[i]["props"] = p
            }
            els.insert(g, at: ids.compactMap { id in els.firstIndex { $0["id"] as? String == id } }.min()!)
            setElements(els)
            for id in ids { shiftPlace(id, dx: -x0, dy: -y0) }
            return "grouped \(ids.count) as \(gid)"

        case "ungroup":
            guard let gid = op["id"] as? String, let g = element(gid) else { throw MotionError.notFound(op["id"] as? String ?? "") }
            let gp = props(gid), dx = Self.num(gp["x"]) ?? 0, dy = Self.num(gp["y"]) ?? 0
            let kids = elements.filter { $0["parent"] as? String == gid }.compactMap { $0["id"] as? String }
            var els = elements
            for id in kids {
                let i = els.firstIndex { $0["id"] as? String == id }!
                els[i]["parent"] = g["parent"]
                if g["parent"] == nil, let l = g["layer"] { els[i]["layer"] = l }
                var p = els[i]["props"] as? [String: Any] ?? [:]
                p["x"] = (Self.num(p["x"]) ?? 0) + dx
                p["y"] = (Self.num(p["y"]) ?? 0) + dy
                els[i]["props"] = p
            }
            els.removeAll { $0["id"] as? String == gid }
            setElements(els)
            for id in kids { shiftPlace(id, dx: dx, dy: dy) }
            let dropped = animations.filter { $0["target"] as? String == gid }.count
            setAnimations(animations.filter { $0["target"] as? String != gid })
            return "ungrouped \(gid) (\(kids.count))" + (dropped > 0 ? " · dropped its \(dropped) animation\(dropped == 1 ? "" : "s")" : "")

        case "unbeat":
            guard let id = op["id"] as? String, beats.contains(where: { $0["id"] as? String == id }) else { throw MotionError.notFound(op["id"] as? String ?? "") }
            scene["beats"] = beats.filter { $0["id"] as? String != id }
            return "removed beat \(id)"

        default:
            throw MotionError.bad("unknown op '\(kind)'")
        }
    }

    /// Shift an element's x/y keys and move-to targets with its place (grouping changes what x and y are relative to).
    private mutating func shiftPlace(_ id: String, dx: Double, dy: Double) {
        var anims = animations
        for ai in anims.indices where anims[ai]["target"] as? String == id {
            if var tracks = anims[ai]["tracks"] as? [String: Any] {
                for (k, d) in [("x", dx), ("y", dy)] {
                    guard let ks = tracks[k] as? [[Any]] else { continue }
                    tracks[k] = ks.map { key in var key = key; if key.count > 1, let v = Self.num(key[1]) { key[1] = v + d }; return key }
                }
                anims[ai]["tracks"] = tracks
            }
            if var q = anims[ai]["params"] as? [String: Any], ["move-to", "transform"].contains((anims[ai]["preset"] as? String ?? "").lowercased()) {
                if let v = Self.num(q["x"]) { q["x"] = v + dx }
                if let v = Self.num(q["y"]) { q["y"] = v + dy }
                if var to = q["to"] as? [String: Any] {
                    if let v = Self.num(to["x"]) { to["x"] = v + dx }
                    if let v = Self.num(to["y"]) { to["y"] = v + dy }
                    q["to"] = to
                }
                anims[ai]["params"] = q
            }
        }
        setAnimations(anims)
    }
}
