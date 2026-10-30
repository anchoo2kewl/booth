import AVFoundation
import CoreGraphics
import CoreText
import Foundation

// `Booth make-test-recording <dir>`: a synthetic Stage recording in the .boothrec format, for testing the polish
// pipeline without screen-recording permission. A fake desktop (menu bar, a notes window with a sidebar, a text
// field and a Save button) is drawn without a cursor; the cursor's scripted path, clicks and typing go to
// events.json, exactly as the capture layer would write them. A camera clip and a mic track come with it.

enum TestRecording {
    static let size = CGSize(width: 2560, height: 1600)
    static let fps = 60.0
    static let duration = 12.5
    static let hostZero: UInt64 = 1_000_000_000_000

    // Layout of the fake desktop (pixels, top-left origin).
    static let window = CGRect(x: 360, y: 180, width: 1840, height: 1200)
    static let sidebarRows = (0..<8).map { CGRect(x: 384, y: 300 + CGFloat($0) * 76, width: 372, height: 64) }
    static let field = CGRect(x: 840, y: 420, width: 1160, height: 84)
    static let saveButton = CGRect(x: 1900, y: 1250, width: 240, height: 84)
    static let typed = "Ship the polish pass"

    struct Stop { var t: Double; var p: CGPoint }

    /// The scripted cursor: moves between stops (eased, slightly curved, a little hand jitter).
    static let moves: [(from: Stop, to: Stop)] = [
        (Stop(t: 0.6, p: CGPoint(x: 2000, y: 900)), Stop(t: 1.4, p: CGPoint(x: 560, y: sidebarRows[3].midY))),
        (Stop(t: 2.4, p: CGPoint(x: 560, y: sidebarRows[3].midY)), Stop(t: 3.1, p: CGPoint(x: 1100, y: field.midY))),
        (Stop(t: 8.4, p: CGPoint(x: 1104, y: field.midY + 2)), Stop(t: 9.2, p: CGPoint(x: saveButton.midX, y: saveButton.midY))),
        (Stop(t: 10.2, p: CGPoint(x: saveButton.midX, y: saveButton.midY)), Stop(t: 11.0, p: CGPoint(x: 2470, y: 22))),
        (Stop(t: 11.6, p: CGPoint(x: 2470, y: 22)), Stop(t: 12.0, p: CGPoint(x: 2300, y: 140))),
    ]
    static let clickTimes: [Double] = [1.6, 3.3, 9.5, 11.2]
    static let typingStart = 3.6, typingStep = 0.12

    static func cursorPosition(at t: Double) -> CGPoint {
        var p = CGPoint(x: 2000, y: 900)
        for m in moves {
            if t < m.from.t { break }
            if t >= m.to.t { p = m.to.p; continue }
            let u = (t - m.from.t) / (m.to.t - m.from.t)
            let e = u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
            // A gentle arc and a small tremor, like a hand on a trackpad.
            let dx = m.to.p.x - m.from.p.x, dy = m.to.p.y - m.from.p.y
            let len = max(hypot(dx, dy), 1)
            let arc = sin(e * .pi) * len * 0.08
            let jitter = sin(t * 47) * 1.3 + sin(t * 83) * 0.7
            p = CGPoint(x: m.from.p.x + dx * e - dy / len * arc + jitter, y: m.from.p.y + dy * e + dx / len * arc + jitter * 0.6)
            return p
        }
        // Tiny drift while typing, so there are samples around the shake spike.
        if t >= 4.9, t < 5.12 { return CGPoint(x: 1100 + (t - 4.9) * 20, y: field.midY + (t - 4.9) * 10) }
        return p
    }

    /// Cursor ids are system names, as the capture layer writes them.
    static func cursorID(at p: CGPoint) -> String {
        if field.contains(p) { return "iBeam" }
        if saveButton.contains(p) || sidebarRows.contains(where: { $0.contains(p) }) { return "pointingHand" }
        return "arrow"
    }

    static func events() -> EventLog {
        var e = EventLog()
        var times: [Double] = [0]
        for m in moves { var t = m.from.t; while t <= m.to.t + 1e-9 { times.append(t); t += 1 / fps } }
        var t = 4.9; while t < 5.12 { times.append(t); t += 1 / fps }
        times.sort()
        for t in times {
            let p = cursorPosition(at: t)
            e.moves.append(.init(t: t, x: p.x, y: p.y, cursor: cursorID(at: p)))
        }
        // One-sample shake: the cursor jumps 900 px for a single sample and comes back.
        if let i = e.moves.firstIndex(where: { $0.t >= 5.0 }) {
            e.moves.insert(.init(t: e.moves[i].t - 0.004, x: e.moves[i].x + 900, y: e.moves[i].y, cursor: "arrow"), at: i)
        }
        for c in clickTimes {
            let p = cursorPosition(at: c)
            e.clicks.append(.init(t: c, x: p.x, y: p.y, button: "left", phase: "down", count: 1))
            e.clicks.append(.init(t: c + 0.08, x: p.x, y: p.y, button: "left", phase: "up", count: 1))
        }
        for (i, ch) in typed.enumerated() {
            let t = typingStart + Double(i) * typingStep
            e.keys.append(.init(t: t, keyCode: 0, chars: String(ch), modifiers: [], phase: "down"))
            e.keys.append(.init(t: t + 0.05, keyCode: 0, chars: String(ch), modifiers: [], phase: "up"))
        }
        e.windows = [.init(t: 0, bundleID: "com.example.notes", app: "Notes", title: "Release checklist", rect: window)]
        // No PNGs: these are standard cursors, which the compositor draws itself.
        e.cursors = ["arrow": .init(file: "", hotspot: CGPoint(x: 8, y: 8), size: CGSize(width: 34, height: 46), system: "arrow"),
                     "iBeam": .init(file: "", hotspot: CGPoint(x: 8, y: 18), size: CGSize(width: 18, height: 36), system: "iBeam"),
                     "pointingHand": .init(file: "", hotspot: CGPoint(x: 12, y: 2), size: CGSize(width: 34, height: 40), system: "pointingHand")]
        return e
    }

    // MARK: Writing

    static func make(at dir: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try writeScreen(to: dir.appendingPathComponent(RecordingFormat.Stream.screen.file))
        try writeCamera(to: dir.appendingPathComponent(RecordingFormat.Stream.camera.file))
        try writeMic(to: dir.appendingPathComponent(RecordingFormat.Stream.mic.file))
        try events().write(to: dir.appendingPathComponent(RecordingFormat.eventsFile))
        func stream(_ s: RecordingFormat.Stream, offset: Double, fps: Double?, device: String?, duration: Double) -> RecordingManifest.Stream {
            RecordingManifest.Stream(file: s.file, hostTimeStart: UInt64(Int64(hostZero) + Int64(offset * 1e9)), fps: fps, device: device,
                                     start: offset, duration: duration)
        }
        let m = RecordingManifest(
            id: "test-\(RecordingFormat.newID())", created: Date(),
            source: .init(kind: "display", displayID: 1, windowID: nil, app: nil, title: nil,
                          rectPoints: [0, 0, 1280, 800], scale: 2, pixelSize: [Int(size.width), Int(size.height)]),
            clock: .init(hostTimeZero: hostZero), duration: duration,
            streams: ["screen": stream(.screen, offset: 0, fps: fps, device: nil, duration: duration),
                      "camera": stream(.camera, offset: -0.05, fps: 30, device: "Test camera", duration: duration + 0.1),
                      "mic": stream(.mic, offset: -0.02, fps: nil, device: "Test mic", duration: duration + 0.05)],
            markers: [.init(t: 3.3, label: "Typing")])
        try RecordingFormat.encoder.encode(m).write(to: dir.appendingPathComponent(RecordingFormat.manifestFile))
    }

    private static func writer(_ url: URL, size: CGSize, codec: AVVideoCodecType) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor) {
        try? FileManager.default.removeItem(at: url)
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        ])
        input.expectsMediaDataInRealTime = false
        w.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        guard w.startWriting() else { throw VideoError.writeFailed(w.error?.localizedDescription ?? "writer") }
        w.startSession(atSourceTime: .zero)
        return (w, input, adaptor)
    }

    private static func frames(_ url: URL, size: CGSize, codec: AVVideoCodecType, fps: Double, count: Int,
                               draw: (CGContext, Double) -> Void) throws {
        let (w, input, adaptor) = try writer(url, size: size, codec: codec)
        for i in 0..<count {
            while !input.isReadyForMoreMediaData { usleep(2000) }
            guard let pool = adaptor.pixelBufferPool else { throw VideoError.writeFailed("no pixel buffer pool") }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { throw VideoError.writeFailed("no pixel buffer") }
            CVPixelBufferLockBaseAddress(pb, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: Int(size.width), height: Int(size.height),
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            // Top-left origin like the screen.
            ctx.translateBy(x: 0, y: size.height); ctx.scaleBy(x: 1, y: -1)
            draw(ctx, Double(i) / fps)
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        w.finishWriting { sem.signal() }
        sem.wait()
        if w.status != .completed { throw VideoError.writeFailed(w.error?.localizedDescription ?? "finish") }
    }

    private static func text(_ s: String, in ctx: CGContext, at p: CGPoint, size: CGFloat, color: CGColor, bold: Bool = false) {
        let font = CTFontCreateWithName((bold ? "HelveticaNeue-Bold" : "HelveticaNeue") as CFString, size, nil)
        let attr = NSAttributedString(string: s, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.saveGState()
        // Text draws y-up: flip locally around the baseline.
        ctx.translateBy(x: p.x, y: p.y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func rounded(_ r: CGRect, _ radius: CGFloat, in ctx: CGContext, fill: CGColor) {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.setFillColor(fill); ctx.fillPath()
    }

    static func drawDesktop(_ ctx: CGContext, t: Double) {
        let W = size.width, H = size.height
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [CGColor.hex("#41566E"), CGColor.hex("#7A8A9C")] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: W, y: H), options: [])
        // Menu bar with a ticking clock.
        ctx.setFillColor(CGColor.hex("#E9ECEFEE")); ctx.fill(CGRect(x: 0, y: 0, width: W, height: 48))
        text("Notes", in: ctx, at: CGPoint(x: 90, y: 33), size: 26, color: .hex("#111111"), bold: true)
        for (i, m) in ["File", "Edit", "View", "Window"].enumerated() {
            text(m, in: ctx, at: CGPoint(x: 210 + CGFloat(i) * 110, y: 33), size: 26, color: .hex("#222222"))
        }
        text(String(format: "10:15:%02d", Int(t) % 60), in: ctx, at: CGPoint(x: W - 190, y: 33), size: 26, color: .hex("#111111"))
        // Window.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 20), blur: 60, color: CGColor(gray: 0, alpha: 0.35))
        rounded(window, 22, in: ctx, fill: .hex("#FBFBFC"))
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: window, cornerWidth: 22, cornerHeight: 22, transform: nil)); ctx.clip()
        ctx.setFillColor(CGColor.hex("#EEF0F3")); ctx.fill(CGRect(x: window.minX, y: window.minY, width: 420, height: window.height))
        ctx.setFillColor(CGColor.hex("#E4E7EB")); ctx.fill(CGRect(x: window.minX, y: window.minY, width: window.width, height: 72))
        for (i, c) in ["#FF5F57", "#FEBC2E", "#28C840"].enumerated() {
            ctx.setFillColor(CGColor.hex(c))
            ctx.fillEllipse(in: CGRect(x: window.minX + 28 + CGFloat(i) * 40, y: window.minY + 24, width: 24, height: 24))
        }
        text("Release checklist", in: ctx, at: CGPoint(x: window.midX - 120, y: window.minY + 46), size: 26, color: .hex("#333333"), bold: true)
        // Sidebar: row 3 becomes selected at the first click.
        let notes = ["Inbox", "Ideas", "Meeting notes", "Release checklist", "Bugs", "Design review", "Reading", "Archive"]
        for (i, r) in sidebarRows.enumerated() {
            if i == (t >= clickTimes[0] ? 3 : 0) { rounded(r, 12, in: ctx, fill: .hex("#2F6FEB")) }
            text(notes[i], in: ctx, at: CGPoint(x: r.minX + 24, y: r.midY + 10), size: 28,
                 color: i == (t >= clickTimes[0] ? 3 : 0) ? .hex("#FFFFFF") : .hex("#222222"))
        }
        // Main column: heading, the text field (focused after the second click), some body lines and a progress bar.
        text(t >= clickTimes[0] ? "Release checklist" : "Inbox", in: ctx, at: CGPoint(x: 840, y: 360), size: 52, color: .hex("#111111"), bold: true)
        let focused = t >= clickTimes[1]
        rounded(field.insetBy(dx: -3, dy: -3), 14, in: ctx, fill: focused ? .hex("#7FA8F5") : .hex("#D5D9DF"))
        rounded(field, 12, in: ctx, fill: .hex("#FFFFFF"))
        let n = max(0, min(typed.count, Int(((t - typingStart) / typingStep).rounded(.down)) + 1))
        let shown = t >= typingStart ? String(typed.prefix(n)) : ""
        text(shown.isEmpty && !focused ? "Add a task…" : shown, in: ctx, at: CGPoint(x: field.minX + 28, y: field.midY + 14), size: 36,
             color: shown.isEmpty ? .hex("#9AA0A8") : .hex("#111111"))
        if focused, Int(t * 2) % 2 == 0 {
            let w = CGFloat(shown.count) * 17.5
            ctx.setFillColor(CGColor.hex("#2F6FEB")); ctx.fill(CGRect(x: field.minX + 30 + w, y: field.minY + 18, width: 3, height: 48))
        }
        for i in 0..<6 {
            let y = 600 + CGFloat(i) * 92
            ctx.setFillColor(CGColor.hex("#C9CED6")); ctx.fillEllipse(in: CGRect(x: 850, y: y - 14, width: 28, height: 28))
            ctx.setFillColor(CGColor.hex("#DADFE5")); ctx.fill(CGRect(x: 900, y: y - 10, width: CGFloat(520 + (i * 137) % 600), height: 20))
        }
        let prog = CGFloat((t / duration).truncatingRemainder(dividingBy: 1))
        rounded(CGRect(x: 840, y: 1180, width: 1000, height: 18), 9, in: ctx, fill: .hex("#E1E5EA"))
        rounded(CGRect(x: 840, y: 1180, width: 1000 * prog, height: 18), 9, in: ctx, fill: .hex("#34C759"))
        // Save button: hover and press states, then a confirmation.
        let c = cursorPosition(at: t)
        let pressed = t >= clickTimes[2] && t < clickTimes[2] + 0.12
        let hover = saveButton.contains(c)
        rounded(saveButton, 16, in: ctx, fill: pressed ? .hex("#1F4FB0") : hover ? .hex("#2A63D6") : .hex("#2F6FEB"))
        text("Save", in: ctx, at: CGPoint(x: saveButton.minX + 80, y: saveButton.midY + 12), size: 34, color: .hex("#FFFFFF"), bold: true)
        if t >= clickTimes[2] + 0.1, t < clickTimes[2] + 2 {
            rounded(CGRect(x: 1560, y: 1262, width: 300, height: 60), 30, in: ctx, fill: .hex("#1E8E3E"))
            text("Saved", in: ctx, at: CGPoint(x: 1660, y: 1302), size: 30, color: .hex("#FFFFFF"), bold: true)
        }
        ctx.restoreGState()
    }

    private static func writeScreen(to url: URL) throws {
        try frames(url, size: size, codec: .hevc, fps: fps, count: Int(duration * fps)) { ctx, t in drawDesktop(ctx, t: t) }
    }

    /// A stand-in camera: a soft room, and a friendly figure that breathes and sways a little.
    private static func writeCamera(to url: URL) throws {
        let s = CGSize(width: 1280, height: 720)
        try frames(url, size: s, codec: .h264, fps: 30, count: Int((duration + 0.1) * 30)) { ctx, t in
            let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [CGColor.hex("#3B3330"), CGColor.hex("#8C7462")] as CFArray, locations: [0, 1])!
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: s.width, y: s.height), options: [])
            ctx.setFillColor(CGColor.hex("#F2D6A2")); ctx.fillEllipse(in: CGRect(x: 980, y: 90, width: 160, height: 160))
            let sway = sin(t * 1.3) * 14, breathe = sin(t * 2.2) * 5
            ctx.setFillColor(CGColor.hex("#2D4E7A"))
            ctx.fillEllipse(in: CGRect(x: 400 + sway, y: 470 - breathe, width: 480, height: 420))
            ctx.setFillColor(CGColor.hex("#E2B48C"))
            ctx.fillEllipse(in: CGRect(x: 520 + sway * 1.2, y: 180 - breathe, width: 240, height: 290))
            ctx.setFillColor(CGColor.hex("#3A2A22"))
            ctx.fillEllipse(in: CGRect(x: 505 + sway * 1.2, y: 150 - breathe, width: 270, height: 140))
            ctx.setFillColor(CGColor.hex("#2B1E18"))
            for dx in [585.0, 675.0] { ctx.fillEllipse(in: CGRect(x: dx + sway * 1.2, y: 310 - breathe, width: 20, height: 20)) }
        }
    }

    /// A stand-in voice: short syllable-like tone bursts while "talking".
    private static func writeMic(to url: URL) throws {
        let fs = 48000.0
        var x = [Float](repeating: 0, count: Int((duration + 0.05) * fs))
        var seed: UInt32 = 1
        for i in x.indices {
            let t = Double(i) / fs - 0.02
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
            let talking = (t > 0.5 && t < 3.0) || (t > 8.3 && t < 11.5)
            let syll = max(0, sin(t * 2 * .pi * 3.1)) * (talking ? 1 : 0)
            let f0 = 140 + 25 * sin(t * 2.1)
            x[i] = noise + Float(syll * 0.18 * (sin(2 * .pi * f0 * t) + 0.5 * sin(4 * .pi * f0 * t) + 0.25 * sin(6 * .pi * f0 * t)))
        }
        let w = try WavWriter(url: url, sampleRate: Int(fs), channels: 1, format: .float32)
        try w.write(x)
        try w.close()
    }
}
