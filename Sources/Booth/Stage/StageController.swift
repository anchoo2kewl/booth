import AppKit
import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI

/// Stage's state: what to record, with which devices, and the session in progress. One instance for the app, so a
/// recording keeps going when you switch modes, and the global hotkeys always reach it.
@MainActor
final class StageController: ObservableObject {
    static let shared = StageController()

    enum SourceKind: String, CaseIterable, Identifiable {
        case display = "Display", window = "Window", region = "Area"
        var id: String { rawValue }
    }

    enum Phase: Equatable {
        case idle, countdown(Int), recording, paused, finishing
        var active: Bool { self != .idle }
    }

    struct DisplayChoice: Identifiable, Hashable { var id: CGDirectDisplayID; var name: String }
    struct WindowChoice: Identifiable, Hashable { var id: CGWindowID; var name: String; var app: String }
    struct CameraChoice: Identifiable, Hashable { var id: String; var name: String }

    weak var app: AppState?

    @Published var sourceKind = SourceKind(rawValue: UserDefaults.standard.string(forKey: "stage.source") ?? "") ?? .display {
        didSet { UserDefaults.standard.set(sourceKind.rawValue, forKey: "stage.source") }
    }
    @Published var displays: [DisplayChoice] = []
    @Published var displayID: CGDirectDisplayID = CGMainDisplayID()
    @Published var windows: [WindowChoice] = []
    @Published var windowID: CGWindowID?
    /// The chosen area, in global points, and the display it's on.
    @Published var region: CGRect?
    @Published var regionDisplay: CGDirectDisplayID = CGMainDisplayID()

    @Published var useMic = UserDefaults.standard.object(forKey: "stage.mic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useMic, forKey: "stage.mic") }
    }
    @Published var useCamera = UserDefaults.standard.bool(forKey: "stage.camera") {
        didSet { UserDefaults.standard.set(useCamera, forKey: "stage.camera"); updatePreview() }
    }
    @Published var useSystemAudio = UserDefaults.standard.bool(forKey: "stage.systemAudio") {
        didSet { UserDefaults.standard.set(useSystemAudio, forKey: "stage.systemAudio") }
    }
    @Published var cameras: [CameraChoice] = []
    @Published var cameraID = UserDefaults.standard.string(forKey: "stage.cameraID") ?? "" {
        didSet { UserDefaults.standard.set(cameraID, forKey: "stage.cameraID"); updatePreview(restart: true) }
    }
    @Published var fps = UserDefaults.standard.object(forKey: "stage.fps") as? Int ?? 60 {
        didSet { UserDefaults.standard.set(fps, forKey: "stage.fps") }
    }
    @Published var countdown = UserDefaults.standard.object(forKey: "stage.countdown") as? Bool ?? true {
        didSet { UserDefaults.standard.set(countdown, forKey: "stage.countdown") }
    }
    @Published var includeBooth = false
    /// Record into a new project rather than the open one.
    @Published var intoNewProject = false

    @Published private(set) var permissions: [CapturePermission: Bool] = [:]
    @Published private(set) var phase = Phase.idle
    @Published private(set) var elapsed: Double = 0
    @Published var message: String?
    @Published private(set) var cameraPreview: CameraCapture?

    private var recorder: StageRecorder?
    /// The project the recording goes into (nil: a new project made from it).
    private var targetProject: String?
    private var ticker: Timer?
    private var countdownTask: Task<Void, Never>?
    private let panel = StagePanel()
    private var visible = false

    private init() {
        refreshPermissions()
        registerHotKeys()
    }

    // MARK: Appearance

    func appeared(_ app: AppState) {
        self.app = app
        visible = true
        refreshPermissions()
        refreshCameras()
        Task { await refreshSources() }
        updatePreview()
    }

    func disappeared() {
        visible = false
        if !phase.active { updatePreview() }
    }

    // MARK: Permissions

    func refreshPermissions() {
        permissions = Dictionary(uniqueKeysWithValues: CapturePermission.allCases.map { ($0, $0.granted) })
    }

    /// Permissions this setup needs that aren't granted yet.
    var missing: [CapturePermission] {
        var need: [CapturePermission] = [.screen, .inputMonitoring]
        if useMic { need.append(.microphone) }
        if useCamera { need.append(.camera) }
        return need.filter { permissions[$0] != true }
    }

    // MARK: Sources

    func refreshSources() async {
        var ds: [DisplayChoice] = []
        for (k, s) in NSScreen.screens.enumerated() {
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            let size = s.frame.size
            ds.append(DisplayChoice(id: id, name: "\(s.localizedName.isEmpty ? "Display \(k + 1)" : s.localizedName) — \(Int(size.width))×\(Int(size.height))"))
        }
        displays = ds
        if !ds.contains(where: { $0.id == displayID }) { displayID = ds.first?.id ?? CGMainDisplayID() }

        guard CapturePermission.screen.granted,
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { windows = []; return }
        let me = Bundle.main.bundleIdentifier
        windows = content.windows
            .filter { $0.windowLayer == 0 && $0.frame.width >= 120 && $0.frame.height >= 80 && $0.owningApplication?.bundleIdentifier != me }
            .map { w in
                let app = w.owningApplication?.applicationName ?? "?"
                let title = (w.title ?? "").isEmpty ? app : "\(app) — \(w.title!)"
                return WindowChoice(id: w.windowID, name: title, app: app)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if let id = windowID, !windows.contains(where: { $0.id == id }) { windowID = nil }
        if windowID == nil { windowID = windows.first?.id }
    }

    func selectRegion() {
        RegionSelector.pick { [weak self] rect, display in
            guard let self, let rect else { return }
            self.region = rect
            self.regionDisplay = display
            self.sourceKind = .region
        }
    }

    var target: CaptureTarget? {
        switch sourceKind {
        case .display: return .display(displayID)
        case .window: return windowID.map { .window($0) }
        case .region: return region.map { .region(regionDisplay, $0) }
        }
    }

    // MARK: Camera

    func refreshCameras() {
        cameras = CameraCapture.devices().map { CameraChoice(id: $0.uniqueID, name: $0.localizedName) }
        if !cameras.contains(where: { $0.id == cameraID }) { cameraID = cameras.first?.id ?? "" }
    }

    private func updatePreview(restart: Bool = false) {
        if phase.active { return }
        let want = useCamera && visible && permissions[.camera] != false
        if restart || !want, let c = cameraPreview { c.stopSession(); cameraPreview = nil }
        guard want, cameraPreview == nil, let d = CameraCapture.devices().first(where: { $0.uniqueID == cameraID }) ?? CameraCapture.devices().first else { return }
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in Task { @MainActor in self.refreshPermissions(); self.updatePreview() } }
            return
        }
        let c = CameraCapture(device: d, pauses: PauseLedger())
        do { try c.startSession(); cameraPreview = c } catch { message = "Camera: \(error.localizedDescription)" }
    }

    // MARK: Recording

    func toggleRecord() { phase.active ? stop() : start() }

    func start() {
        guard phase == .idle else { return }
        refreshPermissions()
        guard permissions[.screen] == true else {
            CapturePermission.screen.request()
            message = "Booth needs Screen Recording: turn it on in System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen Booth."
            return
        }
        guard let target else { message = sourceKind == .region ? "Select an area first." : "Pick a window first."; return }
        if useMic, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { CapturePermission.microphone.request() }
        panel.show(self)
        countdownTask = Task { @MainActor in
            if countdown {
                for n in stride(from: 3, through: 1, by: -1) {
                    phase = .countdown(n)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { phase = .idle; panel.hide(); return }
                }
            }
            await begin(target)
        }
    }

    private func begin(_ target: CaptureTarget) async {
        phase = .recording
        var config = StageConfig(target: target)
        config.fps = fps
        config.includeBooth = includeBooth
        if useMic, let app, let d = app.device { config.mic = d; config.micChannel = app.channel }
        if useCamera {
            if cameraPreview == nil, let d = CameraCapture.devices().first(where: { $0.uniqueID == cameraID }) {
                let c = CameraCapture(device: d, pauses: PauseLedger())
                try? c.startSession()
                cameraPreview = c
            }
            config.camera = cameraPreview
        }
        config.systemAudio = useSystemAudio
        let newProject = intoNewProject || app?.project == nil
        targetProject = newProject ? nil : app?.project?.id
        do {
            let r = try await StageRecorder.begin(config, in: ProjectStore.recordingsFolder(for: newProject ? nil : app?.project))
            try await r.waitForFirstFrame()
            recorder = r
            elapsed = 0
            ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { if let self, let r = self.recorder { self.elapsed = r.elapsed } }
            }
        } catch {
            phase = .idle
            panel.hide()
            message = "Couldn't start recording: \(error.localizedDescription)"
        }
    }

    func togglePause() {
        guard let r = recorder else { return }
        if r.isPaused { r.resume(); phase = .recording } else { r.pause(); phase = .paused }
    }

    func mark() { recorder?.mark() }

    func stop() {
        if case .countdown = phase { countdownTask?.cancel(); phase = .idle; panel.hide(); return }
        guard let r = recorder, phase == .recording || phase == .paused else { return }
        phase = .finishing
        ticker?.invalidate(); ticker = nil
        Task { @MainActor in
            defer { recorder = nil; phase = .idle; panel.hide(); updatePreview() }
            do {
                let res = try await r.finish()
                try place(res)
            } catch {
                message = "Recording failed: \(error.localizedDescription)"
            }
        }
    }

    /// Put the finished recording in a project: the one it was started in, or a new one made from it.
    private func place(_ res: StageResult) throws {
        guard let app else { return }
        if let id = targetProject {
            let open = app.project?.id == id
            guard var p = open ? app.project : ProjectStore.load(id) else { throw ProjectError.notFound(id) }
            p.addRecording(res.bundle, manifest: res.manifest, asPicture: p.videoPath.isEmpty)
            if open { app.project = p; app.persist() } else { try ProjectStore.save(p) }
            message = "Recorded \(format(res.manifest.duration)) into \(p.title)"
        } else {
            let p = try ProjectStore.create(recording: res.bundle)
            app.show(p)
            app.refreshProjects()
            message = "Recorded \(format(res.manifest.duration)) as a new project, \(p.title)"
        }
        switch res.inputSource {
        case .tap: break
        case .monitor: message! += ". Without Input Monitoring, clicks were logged but keys weren't."
        case .none: message! += ". Clicks and keys weren't logged (Input Monitoring is off)."
        }
    }

    func format(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    // MARK: Hotkeys

    private func registerHotKeys() {
        let cmdShift = UInt32(cmdKey | shiftKey)
        HotKeys.shared.register(UInt32(kVK_ANSI_2), cmdShift) { StageController.shared.toggleRecord() }
        HotKeys.shared.register(UInt32(kVK_ANSI_P), cmdShift) { StageController.shared.togglePause() }
        HotKeys.shared.register(UInt32(kVK_ANSI_M), cmdShift) { StageController.shared.mark() }
    }
}

/// System-wide hotkeys through Carbon (no permission needed).
final class HotKeys {
    static let shared = HotKeys()
    private var refs: [EventHotKeyRef?] = []
    private var actions: [UInt32: @MainActor () -> Void] = [:]
    private var installed = false

    func register(_ keyCode: UInt32, _ modifiers: UInt32, _ action: @escaping @MainActor () -> Void) {
        install()
        let id = UInt32(actions.count + 1)
        actions[id] = action
        var ref: EventHotKeyRef?
        RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x4254_4853), id: id), GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }

    fileprivate func fire(_ id: UInt32) {
        guard let a = actions[id] else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { a() } }
    }

    private func install() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            HotKeys.shared.fire(hk.id)
            return noErr
        }, 1, &spec, nil, nil)
    }
}
