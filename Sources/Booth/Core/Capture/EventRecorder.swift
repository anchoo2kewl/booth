import AppKit
import Carbon.HIToolbox
import Foundation

/// Records what the cursor, mouse, keyboard and windows do during a capture, so the cursor can be drawn again
/// (smoothed, resized, swapped) and zooms can follow clicks. Runs on the main run loop.
///
/// - Clicks, keys and scrolls come from a listen-only event tap (needs Input Monitoring). Without it, clicks and
///   scrolls fall back to a global event monitor and keys aren't recorded.
/// - The cursor's position and image are sampled every display refresh; a row is written when either changes.
/// - The frontmost app and window are polled four times a second.
final class EventRecorder: @unchecked Sendable {
    enum InputSource: String { case tap, monitor, none }

    let pauses: PauseLedger
    private(set) var geometry: CaptureGeometry
    let windowID: CGWindowID?
    private(set) var raw = RawEventLog()
    private(set) var inputSource = InputSource.none
    private let cursors: CursorLibrary

    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var monitor: Any?
    private var timer: Timer?
    private var windowTimer: Timer?
    private var tick = 0
    private var lastPoint: CGPoint?
    private var currentCursor = ""
    private var lastWindowKey = ""
    private var running = false

    init(geometry: CaptureGeometry, windowID: CGWindowID?, pauses: PauseLedger, cursorsDir: URL) {
        self.geometry = geometry
        self.windowID = windowID
        self.pauses = pauses
        cursors = CursorLibrary(dir: cursorsDir)
    }

    // MARK: Start / stop

    func start() {
        guard !running else { return }
        running = true
        installTap()
        let hz = Double(max(60, NSScreen.main?.maximumFramesPerSecond ?? 60))
        let t = Timer(timeInterval: 1 / hz, repeats: true) { [weak self] _ in self?.sample() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let w = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.pollWindows() }
        RunLoop.main.add(w, forMode: .common)
        windowTimer = w
        sample()
        pollWindows()
    }

    func stop() {
        running = false
        timer?.invalidate(); timer = nil
        windowTimer?.invalidate(); windowTimer = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil; tapSource = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// The log on the recording clock, in video pixels.
    func finish(zero: UInt64) -> EventLog {
        raw.cursors = cursors.saved
        return raw.finish(zero: zero, geometry: geometry, pauses: pauses)
    }

    // MARK: Input

    private func installTap() {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown,
                                    .otherMouseUp, .keyDown, .keyUp, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        if CGPreflightListenEventAccess(),
           let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                     eventsOfInterest: mask, callback: eventTapCallback, userInfo: me) {
            tap = t
            tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
            CGEvent.tapEnable(tap: t, enable: true)
            inputSource = .tap
            return
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                                               .otherMouseDown, .otherMouseUp, .scrollWheel]) { [weak self] e in
            if let cg = e.cgEvent { self?.handle(cg.type, cg) }
        }
        inputSource = monitor == nil ? .none : .monitor
    }

    fileprivate func reenableTap() { if let tap { CGEvent.tapEnable(tap: tap, enable: true) } }

    fileprivate func handle(_ type: CGEventType, _ e: CGEvent) {
        let host = mach_absolute_time()
        guard running, !pauses.isPaused(host) else { return }
        let p = e.location
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let button = [.leftMouseDown, .leftMouseUp].contains(type) ? "left" : [.rightMouseDown, .rightMouseUp].contains(type) ? "right" : "other"
            let phase = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) ? "down" : "up"
            let count = Int(e.getIntegerValueField(.mouseEventClickState))
            raw.clicks.append(.init(host: host, point: p, button: button, phase: phase, count: count))
            sample(force: true)
        case .keyDown, .keyUp:
            if e.getIntegerValueField(.keyboardEventAutorepeat) != 0 && type == .keyUp { return }
            let secure = IsSecureEventInputEnabled()
            var chars = ""
            if !secure {
                var len = 0
                var buf = [UniChar](repeating: 0, count: 8)
                e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &len, unicodeString: &buf)
                chars = String(utf16CodeUnits: buf, count: len)
            }
            raw.keys.append(.init(host: host, keyCode: secure ? 0 : Int(e.getIntegerValueField(.keyboardEventKeycode)),
                                  chars: chars, modifiers: Self.modifiers(e.flags), phase: type == .keyDown ? "down" : "up"))
        case .scrollWheel:
            let dx = Double(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            let dy = Double(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            raw.scrolls.append(.init(host: host, point: p, dx: dx, dy: dy))
        default:
            break
        }
    }

    static func modifiers(_ f: CGEventFlags) -> [String] {
        var m: [String] = []
        if f.contains(.maskCommand) { m.append("cmd") }
        if f.contains(.maskShift) { m.append("shift") }
        if f.contains(.maskAlternate) { m.append("alt") }
        if f.contains(.maskControl) { m.append("ctrl") }
        if f.contains(.maskSecondaryFn) { m.append("fn") }
        return m
    }

    // MARK: Cursor

    private func sample(force: Bool = false) {
        let host = mach_absolute_time()
        guard running, !pauses.isPaused(host) else { return }
        tick += 1
        // The cursor's image is checked every other refresh; its position on every one.
        if force || tick % 2 == 0 || currentCursor.isEmpty, let c = NSCursor.currentSystem, let id = cursors.identify(c) {
            currentCursor = id
        }
        guard let p = CGEvent(source: nil)?.location else { return }
        if force || p != lastPoint || raw.moves.last?.cursor != currentCursor {
            raw.moves.append(.init(host: host, point: p, cursor: currentCursor))
            lastPoint = p
        }
    }

    // MARK: Windows

    private func pollWindows() {
        let host = mach_absolute_time()
        if let windowID, let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
           let b = info[kCGWindowBounds as String] as? [String: Any], let r = CGRect(dictionaryRepresentation: b as CFDictionary) {
            geometry.moved(to: r, at: host)
        }
        guard !pauses.isPaused(host), let app = NSWorkspace.shared.frontmostApplication else { return }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let front = list.first { ($0[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }
        var rect = CGRect.zero
        if let b = front?[kCGWindowBounds as String] as? [String: Any] { rect = CGRect(dictionaryRepresentation: b as CFDictionary) ?? .zero }
        let title = front?[kCGWindowName as String] as? String ?? ""
        let key = "\(app.bundleIdentifier ?? "")|\(title)|\(rect)"
        if key != lastWindowKey {
            lastWindowKey = key
            raw.windows.append(.init(host: host, bundleID: app.bundleIdentifier ?? "", app: app.localizedName ?? "", title: title, rect: rect))
        }
    }
}

private func eventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let r = Unmanaged<EventRecorder>.fromOpaque(refcon).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { r.reenableTap() } else { r.handle(type, event) }
    return Unmanaged.passUnretained(event)
}

/// Every distinct cursor image seen, saved once as a PNG at its backing scale, and matched against the standard
/// macOS cursors so the compositor can draw its own high-resolution versions.
final class CursorLibrary {
    let dir: URL
    private(set) var saved: [String: EventLog.Cursor] = [:]
    private var byHash: [Int: String] = [:]
    private lazy var standards: [(name: String, hotspot: CGPoint, size: CGSize, mask: [UInt8])] = Self.standardCursors.compactMap { name, c in
        Self.mask(c.image).map { (name, c.hotSpot, c.image.size, $0) }
    }

    init(dir: URL) { self.dir = dir }

    /// The id of `cursor`, saving it the first time it's seen.
    func identify(_ cursor: NSCursor) -> String? {
        let image = cursor.image
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let data = cg.dataProvider?.data as Data? else { return nil }
        var h = Hasher()
        h.combine(data)
        h.combine(cursor.hotSpot.x); h.combine(cursor.hotSpot.y)
        h.combine(image.size.width); h.combine(image.size.height)
        let key = h.finalize()
        if let id = byHash[key] { return id }

        let system = recognise(cursor)
        var id = system ?? "cursor"
        var k = 2
        while saved[id] != nil { id = "\(system ?? "cursor")-\(k)"; k += 1 }
        byHash[key] = id
        let scale = 2.0
        let w = Int((image.size.width * scale).rounded()), hgt = Int((image.size.height * scale).rounded())
        guard w > 0, hgt > 0, let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: hgt, bitsPerSample: 8,
                                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return id }
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = "\(RecordingFormat.cursorsDir)/\(id).png"
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(id).png"))
        saved[id] = EventLog.Cursor(file: file, hotspot: CGPoint(x: cursor.hotSpot.x * scale, y: cursor.hotSpot.y * scale),
                                    size: CGSize(width: w, height: hgt), system: system)
        return id
    }

    private func recognise(_ c: NSCursor) -> String? {
        guard let m = Self.mask(c.image) else { return nil }
        var best: (String, Double)?
        for s in standards where abs(s.size.width - c.image.size.width) < 0.5 && abs(s.size.height - c.image.size.height) < 0.5
            && abs(s.hotspot.x - c.hotSpot.x) <= 1 && abs(s.hotspot.y - c.hotSpot.y) <= 1 {
            let diff = zip(m, s.mask).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(m.count * 255)
            if diff < 0.04, diff < (best?.1 ?? 1) { best = (s.name, diff) }
        }
        return best?.0
    }

    /// The image's alpha at 24×24, for comparing shapes.
    static func mask(_ image: NSImage) -> [UInt8]? {
        let n = 24
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: n * 4, bitsPerPixel: 32),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        image.draw(in: NSRect(x: 0, y: 0, width: n, height: n))
        NSGraphicsContext.restoreGraphicsState()
        guard let p = rep.bitmapData else { return nil }
        return (0..<(n * n)).map { p[$0 * 4 + 3] }
    }

    static let standardCursors: [(String, NSCursor)] = [
        ("arrow", .arrow), ("iBeam", .iBeam), ("pointingHand", .pointingHand), ("openHand", .openHand),
        ("closedHand", .closedHand), ("crosshair", .crosshair), ("resizeLeftRight", .resizeLeftRight),
        ("resizeUpDown", .resizeUpDown), ("resizeLeft", .resizeLeft), ("resizeRight", .resizeRight), ("resizeUp", .resizeUp),
        ("resizeDown", .resizeDown), ("operationNotAllowed", .operationNotAllowed), ("dragLink", .dragLink),
        ("dragCopy", .dragCopy), ("contextualMenu", .contextualMenu), ("disappearingItem", .disappearingItem),
        ("iBeamVertical", .iBeamCursorForVerticalLayout),
    ]
}
