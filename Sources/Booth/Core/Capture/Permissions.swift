import AppKit
import AVFoundation
import SwiftUI

/// The macOS privacy grants capture needs, how to check them, and where in System Settings to turn them on.
/// Grants belong to the app's signature, so Booth is signed with a stable identity (scripts/bundle.sh).
enum CapturePermission: String, CaseIterable, Identifiable {
    case screen, inputMonitoring, camera, microphone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screen: return "Screen Recording"
        case .inputMonitoring: return "Input Monitoring"
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        }
    }

    var why: String {
        switch self {
        case .screen: return "to record the screen and system audio"
        case .inputMonitoring: return "to log clicks and keys, so zooms can follow them (the cursor itself works without it)"
        case .camera: return "to record your camera"
        case .microphone: return "to record your voice"
        }
    }

    var granted: Bool {
        switch self {
        case .screen: return CGPreflightScreenCaptureAccess()
        case .inputMonitoring: return CGPreflightListenEventAccess()
        case .camera: return AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .microphone: return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    /// Ask macOS (shows its prompt the first time; afterwards only System Settings can change it).
    func request() {
        switch self {
        case .screen: _ = CGRequestScreenCaptureAccess()
        case .inputMonitoring: _ = CGRequestListenEventAccess()
        case .camera: AVCaptureDevice.requestAccess(for: .video) { _ in }
        case .microphone: AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
    }

    var settingsURL: URL {
        let pane: String
        switch self {
        case .screen: pane = "Privacy_ScreenCapture"
        case .inputMonitoring: pane = "Privacy_ListenEvent"
        case .camera: pane = "Privacy_Camera"
        case .microphone: pane = "Privacy_Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }

    func openSettings() { NSWorkspace.shared.open(settingsURL) }

    /// Screen Recording takes effect only after the app restarts.
    var needsRelaunch: Bool { self == .screen || self == .inputMonitoring }
}

/// Keeps the window it's attached to out of every screen capture (it stays visible to you). The teleprompter and
/// Stage's floating controls use it.
struct CaptureExcluded: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ v: NSView, context: Context) { v.window?.sharingType = .none }

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.sharingType = .none
        }
    }
}
