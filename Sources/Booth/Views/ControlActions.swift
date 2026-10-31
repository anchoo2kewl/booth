import AppKit
import Foundation

// What the running app does for `Booth mcp` over the control socket (Core/Control.swift): report status, open a
// project, switch modes, play, pause, seek, pick a line, open the teleprompter, and start, pause, mark and stop
// recordings. Replies are small dictionaries; errors come back as {"error": "..."} and never raise a dialog.

/// A mode's own player (Cutting Room and Stage's polish preview keep their own), so play/seek reach the one on screen.
@MainActor
protocol PlayheadControl: AnyObject {
    var time: Double { get }
    var playing: Bool { get }
    func seek(_ t: Double)
    func togglePlay()
}

@MainActor
enum Playheads {
    private static var byMode: [String: WeakPlayhead] = [:]
    private final class WeakPlayhead { weak var value: (any PlayheadControl)?; init(_ v: any PlayheadControl) { value = v } }

    static func register(_ p: any PlayheadControl, mode: String) { byMode[mode] = WeakPlayhead(p) }
    static func current(mode: String) -> (any PlayheadControl)? { byMode[mode]?.value }
}

extension CuttingRoomModel: PlayheadControl {}
extension StagePolishModel: PlayheadControl {}

@MainActor
enum ControlActions {
    /// Two decimals that print as written in JSON.
    static func r2(_ v: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.2f", v)) }

    static func handle(_ req: [String: Any], state: AppState) async -> [String: Any] {
        let action = req["action"] as? String ?? "status"
        do {
            switch action {
            case "status":
                return status(state)

            case "open_project":
                guard let id = req["project"] as? String else { throw Control.ControlError(message: "project is required") }
                let p = try ProjectStore.find(id)
                state.refreshProjects()
                state.openProject(p.id)
                return status(state)

            case "set_mode":
                guard let m = req["mode"] as? String else { throw Control.ControlError(message: "mode is required") }
                let id = ["cutting": "cuttingRoom", "cutting_room": "cuttingRoom", "edit": "cuttingRoom", "record": "stage", "voice": "booth"][m] ?? m
                guard Modes.all.contains(where: { $0.id == id }) else {
                    throw Control.ControlError(message: "Unknown mode \(m): booth, stage, cuttingRoom or board")
                }
                guard isIdle(state) else { throw Control.ControlError(message: "Stop the recording first") }
                state.switchMode(id)
                return status(state)

            case "board_debug":
                // What the Board editor's player is showing (for diagnosing a blank preview).
                guard let m = BoardEditorModel.current, let p = m.player else { throw Control.ControlError(message: "no Board editor open") }
                let js = "JSON.stringify({iw: innerWidth, ih: innerHeight, t: window.boothMotion && boothMotion.time, d: window.boothMotion && boothMotion.duration, st: (document.querySelector('.bm-stage')||{style:{}}).style.transform, n: document.querySelectorAll('.bm-el').length})"
                let info = (try? await p.eval(js)) as? String ?? "?"
                // A diagnostic expression evaluated in the player's page (its result as a string).
                if let expr = req["eval"] as? String {
                    let v = try? await p.eval(expr)
                    return ["result": v.map { "\($0)" } ?? "nil"]
                }
                if let path = req["snapshot"] as? String, let img = try? await p.frame(at: m.time, size: CGSize(width: 960, height: 540)) {
                    try? MotionRender.writePNG(img, to: URL(fileURLWithPath: path))
                }
                // The window's SwiftUI chrome (WebKit's layers come out empty this way; `snapshot` has the picture).
                if let path = req["window"] as? String, let v = p.webView.window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                return ["player": info, "frame": "\(p.webView.frame)", "window": p.webView.window != nil, "hidden": p.webView.isHiddenOrHasHiddenAncestor,
                        "superview": String(describing: type(of: p.webView.superview as Any))]

            case "render":
                // queue a Board project's picture render in the app (the CLI and MCP hand renders here)
                guard let id = req["project"] as? String else { throw Control.ControlError(message: "project is required") }
                let p = try ProjectStore.find(id)
                guard BoardProject.isBoard(p) else { throw Control.ControlError(message: "\(p.id) has no motion document") }
                return Jobs.shared.renderPicture(p.id).summary

            case "jobs":
                // what the app is rendering or exporting, newest first (one job with id)
                if let id = req["id"] as? String {
                    guard let j = Jobs.shared.job(id) else { throw Control.ControlError(message: "no job \(id)") }
                    return j.summary
                }
                return ["jobs": Jobs.shared.list.map(\.summary)]

            case "process":
                // process the open project's takes with the app's own choices (preset, plosives, studio), as the
                // Process button does; does nothing when they're already processed with exactly those
                guard state.project != nil else { throw Control.ControlError(message: "no project open") }
                guard state.recording == nil else { throw Control.ControlError(message: "recording") }
                let preset = req["preset"] as? String ?? state.presetName
                if state.alreadyProcessed(preset) { return ["processed": "already, with these settings"] }
                state.process(presetName: preset)
                while state.busy != nil { try await Task.sleep(nanoseconds: 200_000_000) }
                return ["processed": state.message ?? "done", "stamped": state.alreadyProcessed(preset)]

            case "quick_export":
                // the Quick Export button: picture as it is + finished soundtrack, into Movies/Booth/Exports
                guard state.recording == nil else { throw Control.ControlError(message: "recording") }
                guard let url = state.quickExport() else { throw Control.ControlError(message: state.message ?? "nothing to export") }
                return ["file": url.path, "format": state.quickExporting?.settings.format.rawValue ?? ""]

            case "cancel_job":
                guard let id = req["id"] as? String, let j = Jobs.shared.job(id) else { throw Control.ControlError(message: "no such job") }
                j.cancel()
                return j.summary

            case "board_reload":
                BoardEditorModel.current?.reloadIfChangedOnDisk()
                return status(state)

            case "board":
                return try await board(req, state: state)

            case "play", "pause":
                let want = action == "play"
                if let ph = playhead(state) {
                    if ph.playing != want { ph.togglePlay() }
                } else if state.playing != want {
                    state.togglePlay()
                }
                try? await Task.sleep(nanoseconds: 150_000_000)   // let the player's state catch up before reporting it
                return status(state)

            case "seek":
                guard let t = MCPArgs.num(req["t"]) else { throw Control.ControlError(message: "t is required") }
                if let ph = playhead(state) { ph.seek(t) } else { state.seek(t) }
                return status(state)

            case "select_line":
                guard let n = req["line"] as? Int, let l = state.project?.line(n) else { throw Control.ControlError(message: "No such line") }
                state.selectedLine = n
                state.seek(max(0, l.start - 0.5))
                return status(state)

            case "open_teleprompter":
                state.prompterRequests += 1
                return status(state)

            case "record_start":
                return try await recordStart(req, state: state)

            case "record_pause":
                let s = StageController.shared
                guard s.phase == .recording || s.phase == .paused else { throw Control.ControlError(message: "Stage isn't recording") }
                s.togglePause()
                return status(state)

            case "marker":
                let s = StageController.shared
                guard s.phase == .recording || s.phase == .paused else { throw Control.ControlError(message: "Stage isn't recording") }
                s.mark()
                return status(state)

            case "record_stop":
                if StageController.shared.phase.active {
                    StageController.shared.stop()
                    // Finishing writes the files and adds the recording to a project; wait for it (up to 60 s).
                    for _ in 0..<600 where StageController.shared.phase.active {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                } else if state.recording != nil {
                    state.stop()
                } else {
                    throw Control.ControlError(message: "Nothing is recording")
                }
                return status(state)

            default:
                throw Control.ControlError(message: "Unknown action \(action)")
            }
        } catch {
            var out = status(state)
            out["error"] = error.localizedDescription
            return out
        }
    }

    /// The Board editor's UI state: {project?, select: id | [ids] | null, shot: id | null, seek, play, zoom: px/s | "fit",
    /// view: camera | free, auto_key, library}. Opens the project in Board first when it isn't. Replies with the editor's state.
    static func board(_ req: [String: Any], state: AppState) async throws -> [String: Any] {
        if let id = req["project"] as? String, BoardEditorModel.current?.projectID != id || state.modeID != "board" {
            let p = try ProjectStore.find(id)
            guard BoardProject.isBoard(p) else { throw Control.ControlError(message: "\(p.id) has no motion document") }
            guard isIdle(state) else { throw Control.ControlError(message: "Stop the recording first") }
            if state.project?.id != p.id { state.refreshProjects(); state.openProject(p.id) }
            if state.modeID != "board" { state.switchMode("board") }
        } else if state.modeID != "board" {
            state.switchMode("board")
        }
        var m = BoardEditorModel.current
        for _ in 0..<150 {
            m = BoardEditorModel.current
            if let m, m.player != nil, m.doc != nil, (req["project"] as? String).map({ $0 == m.projectID }) ?? true { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let m, m.player != nil else { throw Control.ControlError(message: "The Board editor didn't open (is a Board project open?)") }
        if let v = req["view"] as? String { await m.setFreeView(v == "free") }
        if let b = req["auto_key"] as? Bool { m.autoKey = b }
        if let z = req["zoom"] { if let n = MCPArgs.num(z), n > 0 { m.pxPerSecond = n } else { m.pxPerSecond = 0; m.viewStart = 0 } }
        if let t = MCPArgs.num(req["seek"]) { await m.seek(t) }
        if req.keys.contains("select") {
            if let id = req["select"] as? String { guard m.doc?.element(id) != nil else { throw Control.ControlError(message: "No element \(id)") }; await m.select(id) }
            else if let ids = req["select"] as? [String] { await m.selectMany(ids.filter { m.doc?.element($0) != nil }) }
            else { await m.deselectAll() }
        }
        if req.keys.contains("shot") { await m.selectShot(req["shot"] as? String) }
        if let b = req["library"] as? Bool { m.showLibrary = b }
        if let b = req["play"] as? Bool, b != m.playing { m.togglePlay() }
        return m.status()
    }

    static func isIdle(_ state: AppState) -> Bool { state.recording == nil && !StageController.shared.phase.active }

    static func playhead(_ state: AppState) -> (any PlayheadControl)? {
        state.modeID == "booth" ? nil : Playheads.current(mode: state.modeID)
    }

    static func status(_ state: AppState) -> [String: Any] {
        let ph = playhead(state)
        var o: [String: Any] = [
            "mode": state.modeID,
            "time": r2(ph?.time ?? state.time),
            "playing": ph?.playing ?? state.playing,
        ]
        if let p = state.project {
            o["project"] = p.id
            o["duration"] = r2(p.timeline.duration > 0 ? p.timeline.duration : p.videoDuration)
            if let n = state.selectedLine { o["line"] = n }
        }
        let stage = StageController.shared
        switch stage.phase {
        case .idle: break
        case let .countdown(n): o["recording"] = "stage countdown \(n)"
        case .recording: o["recording"] = "stage \(r2(stage.elapsed)) s"
        case .paused: o["recording"] = "stage paused \(r2(stage.elapsed)) s"
        case .finishing: o["recording"] = "stage finishing"
        }
        if let r = state.recording { o["recording"] = "booth \(r.label)" }
        let missing = CapturePermission.allCases.filter { !$0.granted }.map(\.rawValue)
        if !missing.isEmpty { o["permissionsMissing"] = missing }
        if let m = stage.message ?? state.message { o["message"] = m }
        return o
    }

    /// Start a recording. Booth: {kind: "full"} or {kind: "line", line: n}. Stage: {kind: "stage", source:
    /// "display" | "window" | "area", window: app or title, mic, camera, system_audio, countdown, new_project}.
    static func recordStart(_ req: [String: Any], state: AppState) async throws -> [String: Any] {
        guard isIdle(state) else { throw Control.ControlError(message: "Already recording") }
        let kind = req["kind"] as? String ?? (state.modeID == "stage" ? "stage" : "full")
        switch kind {
        case "full", "line":
            guard state.project != nil else { throw Control.ControlError(message: "Open a project first") }
            guard CapturePermission.microphone.granted else {
                throw Control.ControlError(message: "Booth needs Microphone access: System Settings → Privacy & Security → Microphone")
            }
            if state.modeID != "booth" { state.switchMode("booth") }
            if kind == "line" {
                guard let n = req["line"] as? Int else { throw Control.ControlError(message: "line is required") }
                state.redub(line: n)
            } else {
                state.recordFull()
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            if state.recording == nil { throw Control.ControlError(message: state.message ?? "Recording didn't start") }
            return status(state)

        case "stage":
            let s = StageController.shared
            s.app = state
            s.refreshPermissions()
            // Report what's missing instead of popping system prompts from an agent's request.
            guard CapturePermission.screen.granted else {
                throw Control.ControlError(message: "Screen Recording isn't granted: System Settings → Privacy & Security → Screen & System Audio Recording → Booth, then reopen Booth")
            }
            if let b = req["mic"] as? Bool { s.useMic = b }
            if let b = req["camera"] as? Bool { s.useCamera = b }
            if let b = req["system_audio"] as? Bool { s.useSystemAudio = b }
            if let b = req["countdown"] as? Bool { s.countdown = b }
            if let b = req["new_project"] as? Bool { s.intoNewProject = b }
            if s.useMic && !CapturePermission.microphone.granted {
                throw Control.ControlError(message: "Microphone isn't granted (or pass mic: false)")
            }
            if s.useCamera && !CapturePermission.camera.granted {
                throw Control.ControlError(message: "Camera isn't granted (or pass camera: false)")
            }
            switch req["source"] as? String ?? "display" {
            case "window":
                s.sourceKind = .window
                await s.refreshSources()
                if let q = (req["window"] as? String)?.lowercased() {
                    guard let w = s.windows.first(where: { $0.app.lowercased().contains(q) || $0.name.lowercased().contains(q) }) else {
                        throw Control.ControlError(message: "No window matching \(q)")
                    }
                    s.windowID = w.id
                }
            case "area":
                s.sourceKind = .region
                guard s.region != nil else { throw Control.ControlError(message: "Select an area in Stage first") }
            default:
                s.sourceKind = .display
                await s.refreshSources()
            }
            if state.modeID != "stage" { state.switchMode("stage") }
            s.start()
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !s.phase.active { throw Control.ControlError(message: s.message ?? "Recording didn't start") }
            return status(state)

        default:
            throw Control.ControlError(message: "kind is full, line or stage")
        }
    }
}

/// Number arguments arrive as Int or Double.
enum MCPArgs {
    static func num(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) ?? (v as? NSNumber)?.doubleValue }
}
