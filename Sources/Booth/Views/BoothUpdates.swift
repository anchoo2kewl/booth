import AppKit

@MainActor
final class BoothUpdates: NSObject, ObservableObject {
    @Published private(set) var available: String?
    @Published private(set) var pending: BoothRelease.Pending?
    @Published private(set) var busy = false
    private var timer: Timer?
    private var restarting = false
    private var restartPipe: Pipe?

    func start() {
        guard timer == nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(finishUpdate), name: NSApplication.willTerminateNotification, object: nil)
        if let error = UserDefaults.standard.string(forKey: "lastBoothUpdateError") {
            UserDefaults.standard.removeObject(forKey: "lastBoothUpdateError")
            notify(error)
        }
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    func check(manual: Bool = false) {
        guard !busy, pending == nil,
              let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let release = try await BoothRelease.latest(), release.newer(than: current) else {
                    available = nil
                    if manual { notify("Booth is up to date.") }
                    return
                }
                available = release.version
                guard manual || UserDefaults.standard.bool(forKey: "autoInstallBoothUpdates") else { return }
                pending = try await release.download(for: Bundle.main.bundleURL, running: current)
                available = nil
            } catch {
                if manual { notify("Update failed. " + error.localizedDescription) }
            }
        }
    }

    func restart(_ state: AppState) {
        guard state.recording == nil, !StageController.shared.phase.active, Jobs.shared.active.isEmpty else {
            notify("Finish the recording or background job before you restart Booth.")
            return
        }
        restarting = true
        NSApp.terminate(nil)
        restarting = false
    }

    @objc private func finishUpdate() {
        guard let pending else { return }
        do { try pending.install() } catch {
            UserDefaults.standard.set("Update failed. " + error.localizedDescription, forKey: "lastBoothUpdateError")
        }
        guard restarting else { return }
        // The pipe closes when Booth exits, after it saves the open project.
        let process = Process()
        let pipe = Pipe()
        process.standardInput = pipe
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"read -r _; exec /usr/bin/open "$1""#, "sh", Bundle.main.bundlePath]
        do {
            try process.run()
            restartPipe = pipe
        } catch { notify(error.localizedDescription) }
    }

    private func notify(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }
}
