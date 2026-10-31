import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import WebKit

// Hosts a `.boothmotion` bundle's HTML player (window.boothMotion, see docs/MOTION.md) in a WKWebView: preview,
// scrubbing, hit-testing and live edits in the Board view, and frame-exact snapshots for rendering. The bundle is
// served through a private URL scheme, so the player's fetch() of scene.json, sprites and fonts works without a
// local web server and without file:// restrictions.

/// Serves files from one bundle folder as `boothmotion://bundle/<path>`.
final class MotionSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "boothmotion"
    let root: URL
    /// An in-memory scene.json, so unsaved edits load without touching the file.
    var sceneOverride: Data?

    init(root: URL) { self.root = root.standardizedFileURL }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let rel = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        let file = root.appendingPathComponent(rel).standardizedFileURL
        let data: Data?
        if rel == "scene.json", let o = sceneOverride { data = o }
        else if file.path.hasPrefix(root.path + "/") { data = try? Data(contentsOf: file) }
        else { data = nil }
        guard let data else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            task.didFinish()
            return
        }
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)", "Access-Control-Allow-Origin": "*"])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

@MainActor
final class MotionPlayer: NSObject {
    enum PlayerError: LocalizedError {
        case notLoaded(String), script(String)
        var errorDescription: String? {
            switch self {
            case let .notLoaded(m): "Motion player didn't load: \(m)"
            case let .script(m): "Motion player: \(m)"
            }
        }
    }

    let bundle: URL
    let webView: WKWebView
    private let handler: MotionSchemeHandler
    private var window: NSWindow?
    private(set) var duration = 0.0
    private(set) var canvas = CGSize(width: 1920, height: 1080)
    private(set) var fps = 60.0

    /// `offscreen`: put the view in a borderless window outside the screen, so snapshots work without the UI.
    init(bundle: URL, offscreen: Bool, viewSize: CGSize? = nil) {
        self.bundle = bundle
        handler = MotionSchemeHandler(root: bundle)
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: MotionSchemeHandler.scheme)
        cfg.suppressesIncrementalRendering = true
        let size = viewSize ?? CGSize(width: 960, height: 540)
        webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: cfg)
        webView.setValue(false, forKey: "drawsBackground")
        super.init()
        if offscreen {
            // On screen but invisible and click-through: a window macOS considers hidden (off-screen or covered) gets
            // its rendering throttled, which makes every snapshot wait.
            let origin = NSScreen.main?.visibleFrame.origin ?? .zero
            let w = NSWindow(contentRect: CGRect(origin: origin, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.alphaValue = 0.01
            w.ignoresMouseEvents = true
            w.level = .floating
            w.hasShadow = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            w.contentView = webView
            w.orderFrontRegardless()
            window = w
        }
    }

    /// Resize the view (offscreen renders: the output size in points, so the player's stage fills it).
    func setViewSize(_ size: CGSize) {
        window?.setContentSize(size)
        webView.frame = CGRect(origin: .zero, size: size)
    }

    /// Load the player and the bundle's scene (or `scene`, unsaved), and wait until fonts and sprites are ready.
    func load(scene: Data? = nil) async throws {
        handler.sceneOverride = scene
        let url = URL(string: "\(MotionSchemeHandler.scheme)://bundle/player/index.html?scene=../scene.json&base=../")!
        webView.load(URLRequest(url: url))
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            if let d = try? await eval("window.boothMotion && window.boothMotion.duration > 0 ? window.boothMotion.duration : 0") as? Double, d > 0 {
                duration = d
                break
            }
        }
        guard duration > 0 else { throw PlayerError.notLoaded("no duration after 30 s (check scene.json)") }
        _ = try await webView.callAsyncJavaScript("await window.boothMotion.ready; return true", contentWorld: .page)
        if let info = try await eval("[boothMotion.width, boothMotion.height, boothMotion.fps]") as? [Double], info.count == 3 {
            canvas = CGSize(width: info[0], height: info[1])
            fps = info[2]
        }
    }

    /// Load a new scene in place (after edits that setProps can't express).
    func reload(scene: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: scene)
        handler.sceneOverride = data
        let js = "await window.boothMotion.load(JSON.parse(json), { baseURL: '../' }); await window.boothMotion.ready; return window.boothMotion.duration"
        if let d = try await webView.callAsyncJavaScript(js, arguments: ["json": String(decoding: data, as: UTF8.self)], contentWorld: .page) as? Double {
            duration = d
        }
    }

    @discardableResult
    func eval(_ js: String) async throws -> Any? {
        try await webView.evaluateJavaScript(js)
    }

    func seek(_ t: Double) async throws { _ = try await webView.callAsyncJavaScript("window.boothMotion.seek(t); return true", arguments: ["t": t], contentWorld: .page) }
    func play() async { _ = try? await eval("window.boothMotion.play()") }
    func pause() async { _ = try? await eval("window.boothMotion.pause()") }
    var currentTime: Double { get async { (try? await eval("window.boothMotion.time") as? Double) ?? 0 } }

    func setProps(_ id: String, _ props: [String: Any]) async throws {
        _ = try await webView.callAsyncJavaScript("window.boothMotion.setProps(id, props); return true", arguments: ["id": id, "props": props], contentWorld: .page)
    }

    /// Canvas-pixel bounds of an element at the current time.
    func rect(_ id: String, world: Bool = false) async -> CGRect? {
        guard let o = try? await webView.callAsyncJavaScript("return window.boothMotion.getElementRect(id, space)",
                                                            arguments: ["id": id, "space": world ? "world" : "screen"], contentWorld: .page) as? [String: Any],
              let x = o["x"] as? Double, let y = o["y"] as? Double, let w = o["w"] as? Double, let h = o["h"] as? Double else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// The topmost element under a canvas point.
    func element(at p: CGPoint) async -> String? {
        try? await webView.callAsyncJavaScript("return window.boothMotion.elementAt(x, y)", arguments: ["x": p.x, "y": p.y], contentWorld: .page) as? String
    }

    /// The live scene, with setProps edits applied.
    func scene() async throws -> [String: Any] {
        let s = try await webView.callAsyncJavaScript("return JSON.stringify(window.boothMotion.getScene())", contentWorld: .page) as? String ?? "{}"
        return try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] ?? [:]
    }

    /// The frame at `t`, exactly `size` pixels.
    func frame(at t: Double, size: CGSize) async throws -> CGImage {
        try await seek(t)
        let cfg = WKSnapshotConfiguration()
        cfg.afterScreenUpdates = true
        let scale = webView.window?.backingScaleFactor ?? 1
        cfg.snapshotWidth = NSNumber(value: Double(size.width / scale))
        let img = try await webView.takeSnapshot(configuration: cfg)
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            throw PlayerError.script("bitmap")
        }
        ctx.interpolationQuality = .high
        var r = CGRect(origin: .zero, size: size)
        guard let cg = img.cgImage(forProposedRect: &r, context: nil, hints: nil) else { throw PlayerError.script("snapshot") }
        ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        return ctx.makeImage()!
    }

    func close() {
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
    }
}
