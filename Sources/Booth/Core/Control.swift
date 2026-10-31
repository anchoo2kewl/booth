import Darwin
import Foundation

// The live control channel between `Booth mcp` and the running app. The app listens on a Unix domain socket in its
// support folder (owner-only); a client connects, writes one JSON request line ({"action": …, …}) and reads one JSON
// reply line, then the connection closes. File-level work (projects, edits, exports) doesn't need it: the app picks
// up project.json changes on its own. It's for what only the app can do: play, seek, switch modes, record.

enum Control {
    static var socketURL: URL { Processor.supportDir.appendingPathComponent("control.sock") }

    struct ControlError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func sockaddr(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    /// Read until a newline (or EOF), up to 4 MB.
    static func readLine(_ fd: Int32) -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < 4 << 20 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
            if buf[n - 1] == 10 { break }
        }
        return out
    }

    static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    /// A peer that hangs up must give an error, not SIGPIPE (which would quit the app).
    static func noSigpipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}

/// The app's side: accepts connections and hands each request to `handler` (which runs on the main actor).
final class ControlServer: @unchecked Sendable {
    static let shared = ControlServer()

    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "booth.control", attributes: .concurrent)
    private var handler: (@MainActor @Sendable ([String: Any]) async -> [String: Any])?

    func start(_ handler: @escaping @MainActor @Sendable ([String: Any]) async -> [String: Any]) {
        guard fd < 0 else { return }
        signal(SIGPIPE, SIG_IGN)
        self.handler = handler
        let path = Control.socketURL.path
        unlink(path)
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0, var addr = Control.sockaddr(path) else { return }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0, listen(s, 16) == 0 else { close(s); return }
        chmod(path, 0o600)
        fd = s
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in
            let c = accept(s, nil, nil)
            if c >= 0 { self?.serve(c) }
        }
        src.resume()
        source = src
    }

    func stop() {
        source?.cancel()
        source = nil
        if fd >= 0 { close(fd); fd = -1 }
        unlink(Control.socketURL.path)
    }

    private func serve(_ c: Int32) {
        queue.async { [handler] in
            Control.noSigpipe(c)
            Control.setTimeout(c, seconds: 10)
            let data = Control.readLine(c)
            // A bare connect-and-close is a liveness probe: nothing to answer.
            guard !data.isEmpty else { close(c); return }
            let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var reply: [String: Any] = ["error": "The app isn't ready"]
            Task { @MainActor in
                if let handler { reply = await handler(request) }
                sem.signal()
            }
            sem.wait()
            var out = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{}".utf8)
            out.append(10)
            Control.writeAll(c, out)
            close(c)
        }
    }
}

/// The MCP side: one request, one reply.
enum ControlClient {
    static var isListening: Bool {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { close(s) }
        Control.noSigpipe(s)
        return connect(s) == 0
    }

    private static func connect(_ s: Int32) -> Int32 {
        guard var addr = Control.sockaddr(Control.socketURL.path) else { return -1 }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    static func send(_ request: [String: Any], timeout: Int = 30) throws -> [String: Any] {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw Control.ControlError(message: "socket() failed") }
        defer { close(s) }
        Control.noSigpipe(s)
        guard connect(s) == 0 else { throw Control.ControlError(message: "Booth isn't running (no control socket)") }
        Control.setTimeout(s, seconds: timeout)
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(10)
        Control.writeAll(s, data)
        let reply = Control.readLine(s)
        guard let obj = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else {
            throw Control.ControlError(message: "No reply from Booth within \(timeout) s")
        }
        return obj
    }

    /// Launch the app if it isn't running and wait for its socket.
    static func ensureRunning(wait seconds: Double = 15) throws {
        if isListening { return }
        let app = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.bundleURL
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Booth.app")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", app.path]       // in the background: don't steal focus from the user
        try p.run()
        p.waitUntilExit()
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if isListening { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw Control.ControlError(message: "Booth didn't start within \(Int(seconds)) s")
    }
}
