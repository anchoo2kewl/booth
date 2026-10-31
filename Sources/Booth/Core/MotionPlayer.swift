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
    /// The editor's helpers (free camera view, hit lists) are installed after every load.
    let editor: Bool

    /// `offscreen`: put the view in a borderless window outside the screen, so snapshots work without the UI.
    init(bundle: URL, offscreen: Bool, viewSize: CGSize? = nil, editor: Bool = false) {
        self.bundle = bundle
        self.editor = editor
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
        if editor { _ = try? await eval(Self.editorJS) }
    }

    // MARK: Editor helpers

    /// Installed beside any player version (it only uses API v1 and the stage's DOM): a free view that shows the
    /// whole world through its own camera (the scene's camera is still computed and reported), and every element
    /// under a point. Runs after the player's own camera on each frame (onTime).
    static let editorJS = #"""
    (function () {
      if (window.__boothEditor) { window.__boothEditor.install(); return true; }
      const E = { view: null, real: null };
      const api = () => window.boothMotion;
      const layers = () => { const st = document.querySelector('.bm-stage'); return st ? [...st.children].filter(n => n.classList.contains('bm-layer')) : []; };
      function apply() {
        const a = api(); if (!a || !a.camera) return;
        E.real = Object.assign({}, a.camera);
        const L = layers(), cam = L[1], scr = L[2], world = document.querySelector('.bm-world');
        if (scr) scr.style.opacity = E.view ? '0.4' : '';
        if (!E.view || !world) return;
        const v = E.view;
        world.style.transform = `translate(${a.width / 2}px,${a.height / 2}px) scale(${v.zoom}) translate(${-v.cx}px,${-v.cy}px)`;
        if (cam) cam.style.filter = 'none';
        a.camera = { cx: v.cx, cy: v.cy, zoom: v.zoom, roll: 0, tiltX: 0, tiltY: 0 };
      }
      E.install = function () { const a = api(); if (a && a.onTime !== apply) a.onTime = apply; if (a) a.lite = true; };
      E.setView = function (v) { E.view = v || null; const a = api(); if (a) a.seek(a.time); return E.state(); };
      E.fit = function () {
        const a = api(), s = a.getScene(), W = a.width, H = a.height;
        let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
        const add = (x, y, w, h) => { if (!isFinite(x) || !isFinite(y)) return; x0 = Math.min(x0, x); y0 = Math.min(y0, y); x1 = Math.max(x1, x + w); y1 = Math.max(y1, y + h); };
        (s.elements || []).forEach(e => { if (e.parent || e.layer === 'screen') return; const r = a.getElementRect(e.id, 'world'); if (r && (r.w > 0 || r.h > 0)) add(r.x, r.y, r.w, r.h); });
        const box = c => { const z = c.zoom || 1; add(c.cx - W / 2 / z, c.cy - H / 2 / z, W / z, H / z); };
        if (E.real) box(E.real);
        const c = s.camera || {}; if (c.initial && c.initial.cx != null) box(Object.assign({ cy: H / 2, zoom: 1 }, c.initial));
        (c.shots || []).forEach(sh => { const t = sh.to || {}; if (t.cx != null && t.cy != null) box(t); });
        if (!isFinite(x0)) return { cx: W / 2, cy: H / 2, zoom: 1 };
        return { cx: (x0 + x1) / 2, cy: (y0 + y1) / 2, zoom: Math.min(W / (x1 - x0), H / (y1 - y0)) * 0.92 };
      };
      E.idsAt = function (x, y) {
        const a = api(), st = document.querySelector('.bm-stage'); if (!st) return [];
        const sr = st.getBoundingClientRect(), k = sr.width / a.width, out = [];
        for (const n of document.elementsFromPoint(sr.left + x * k, sr.top + y * k)) {
          const e = n.closest && n.closest('.bm-el'); const id = e && e.dataset.id;
          if (id && !out.includes(id)) out.push(id);
        }
        return out;
      };
      E.state = () => JSON.stringify({ real: E.real, view: E.view });
      window.__boothEditor = E; E.install();
      return true;
    })();
    """#

    /// Every element under a canvas point, topmost first.
    func ids(at p: CGPoint) async -> [String] {
        (try? await webView.callAsyncJavaScript("return window.__boothEditor ? __boothEditor.idsAt(x, y) : [window.boothMotion.elementAt(x, y)].filter(Boolean)",
                                                arguments: ["x": p.x, "y": p.y], contentWorld: .page) as? [String]) ?? []
    }

    /// The scene's camera at the playhead and the free view's camera (nil: the view is the scene's camera).
    func editorState() async -> (real: [String: Double]?, view: [String: Double]?) {
        guard let s = try? await webView.callAsyncJavaScript("return window.__boothEditor ? __boothEditor.state() : '{}'", contentWorld: .page) as? String,
              let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return (nil, nil) }
        func cam(_ v: Any?) -> [String: Double]? { (v as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.doubleValue } }
        return (cam(o["real"]), cam(o["view"]))
    }

    /// Show the world through `view` ({cx, cy, zoom}), or the scene's camera again (nil).
    func setView(_ view: [String: Double]?) async {
        _ = try? await webView.callAsyncJavaScript("if (window.__boothEditor) __boothEditor.setView(v); return true", arguments: ["v": view ?? NSNull()], contentWorld: .page)
    }

    /// A view that frames the whole world: every element, the camera now and every shot's target.
    func fitView() async -> [String: Double]? {
        (try? await webView.callAsyncJavaScript("return window.__boothEditor ? __boothEditor.fit() : null", contentWorld: .page) as? [String: Any])?
            .compactMapValues { ($0 as? NSNumber)?.doubleValue }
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
