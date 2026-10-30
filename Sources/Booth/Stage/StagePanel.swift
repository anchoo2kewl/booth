import AppKit
import SwiftUI

/// The small floating control shown while recording: countdown, elapsed time, pause, marker, stop. It floats over
/// every app and is never captured.
@MainActor
final class StagePanel {
    private var window: NSPanel?

    func show(_ c: StageController) {
        if window == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 56),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .statusBar
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.sharingType = .none
            p.contentView = NSHostingView(rootView: StagePanelView(c: c))
            window = p
        }
        guard let p = window else { return }
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let f = screen.visibleFrame
        p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.maxY - p.frame.height - 12))
        p.orderFrontRegardless()
    }

    func hide() { window?.orderOut(nil) }
}

struct StagePanelView: View {
    @ObservedObject var c: StageController

    var body: some View {
        HStack(spacing: 12) {
            switch c.phase {
            case let .countdown(n):
                Text("\(n)").font(.system(size: 28, weight: .bold).monospacedDigit()).frame(width: 36)
                Text("Recording starts…").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { c.stop() }
            case .finishing:
                ProgressView().controlSize(.small)
                Text("Saving…")
                Spacer()
            default:
                Circle().fill(c.phase == .paused ? Color.yellow : Color.red).frame(width: 10, height: 10)
                Text(c.format(c.elapsed)).font(.system(.title3, design: .rounded).monospacedDigit().weight(.semibold))
                    .frame(width: 56, alignment: .leading)
                Spacer()
                Button { c.togglePause() } label: { Image(systemName: c.phase == .paused ? "play.fill" : "pause.fill") }
                    .help("Pause / resume (⌘⇧P)")
                Button { c.mark() } label: { Image(systemName: "flag.fill") }.help("Add a marker (⌘⇧M)")
                Button { c.stop() } label: { Image(systemName: "stop.fill").foregroundStyle(.red) }.help("Stop (⌘⇧2)")
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 16)
        .frame(width: 300, height: 56)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .environment(\.colorScheme, .dark)
    }
}

/// Drag out an area of any display to record. Esc cancels. The overlay is never captured.
@MainActor
enum RegionSelector {
    private static var windows: [NSWindow] = []

    /// Calls `done` with the area in global points (origin top-left of the main display) and its display, or nil.
    static func pick(_ done: @escaping (CGRect?, CGDirectDisplayID) -> Void) {
        close()
        let finish: (CGRect?, NSScreen?) -> Void = { rect, screen in
            close()
            let id = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
            done(rect, id)
        }
        for screen in NSScreen.screens {
            let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = .screenSaver
            w.isOpaque = false
            w.backgroundColor = .clear
            w.sharingType = .none
            w.ignoresMouseEvents = false
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let v = RegionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.onDone = { local in
                guard let local else { finish(nil, screen); return }
                // View coordinates (bottom-left, this screen) → global top-left points.
                let mainHeight = NSScreen.screens[0].frame.height
                let cocoa = local.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
                finish(CGRect(x: cocoa.minX, y: mainHeight - cocoa.maxY, width: cocoa.width, height: cocoa.height).integral, screen)
            }
            w.contentView = v
            w.setFrame(screen.frame, display: true)
            w.makeKeyAndOrderFront(nil)
            windows.append(w)
        }
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
    }

    private static func close() {
        if !windows.isEmpty { NSCursor.pop() }
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
    }

    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private final class RegionView: NSView {
        var onDone: ((CGRect?) -> Void)?
        private var start: NSPoint?
        private var current: NSRect?

        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }

        override func keyDown(with e: NSEvent) { if e.keyCode == 53 { onDone?(nil) } }

        override func mouseDown(with e: NSEvent) { start = convert(e.locationInWindow, from: nil); current = nil; needsDisplay = true }

        override func mouseDragged(with e: NSEvent) {
            guard let s = start else { return }
            let p = convert(e.locationInWindow, from: nil)
            current = NSRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
            needsDisplay = true
        }

        override func mouseUp(with e: NSEvent) {
            if let r = current, r.width >= 16, r.height >= 16 { onDone?(r) } else { start = nil; current = nil; needsDisplay = true }
        }

        override func draw(_ dirty: NSRect) {
            NSColor.black.withAlphaComponent(0.35).setFill()
            bounds.fill()
            if let r = current {
                NSColor.clear.setFill()
                r.fill(using: .copy)
                NSColor.white.setStroke()
                let path = NSBezierPath(rect: r.insetBy(dx: -0.5, dy: -0.5))
                path.lineWidth = 1
                path.stroke()
                let label = "\(Int(r.width)) × \(Int(r.height))" as NSString
                label.draw(at: NSPoint(x: r.minX + 6, y: r.maxY + 6),
                           withAttributes: [.foregroundColor: NSColor.white, .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
            } else {
                let hint = "Drag to select the area to record. Esc cancels." as NSString
                let attrs: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 18, weight: .medium)]
                let size = hint.size(withAttributes: attrs)
                hint.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
            }
        }
    }
}
