import CryptoKit
import Foundation

struct BoothRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let size: Int
        let digest: String?
        let browser_download_url: URL
    }

    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    var version: String { String(tag_name.dropFirst()) }

    static func valid(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { part in
            guard let n = UInt32(part) else { return false }
            return String(n) == part
        }
    }

    func newer(than installed: String) -> Bool {
        !draft && !prerelease && tag_name.hasPrefix("v") && Self.valid(version) && Self.valid(installed)
            && version.compare(installed, options: .numeric) == .orderedDescending
    }

    var asset: Asset? {
        let name = "Booth-\(version)-arm64.zip"
        let url = "https://github.com/anchoo2kewl/booth/releases/download/\(tag_name)/\(name)"
        return assets.first { $0.name == name && $0.browser_download_url.absoluteString == url &&
            $0.size > 0 && $0.size <= 512 * 1024 * 1024 && $0.digest?.hasPrefix("sha256:") == true }
    }

    static func latest() async throws -> BoothRelease? {
        let url = URL(string: "https://api.github.com/repos/anchoo2kewl/booth/releases/latest")!
        let (data, response) = try await URLSession.shared.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 { return nil }
        guard status == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func download(for target: URL, running: String) async throws -> Pending {
        guard newer(than: running), let asset else { throw URLError(.badServerResponse) }
        let (zip, response) = try await URLSession.shared.download(from: asset.browser_download_url)
        defer { try? FileManager.default.removeItem(at: zip) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try stage(target, running: running, zip: zip, asset: asset)
    }

    func stage(_ target: URL, running: String, zip: URL, asset: Asset) throws -> Pending {
        let fm = FileManager.default
        guard try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize == asset.size else { throw URLError(.cannotDecodeContentData) }
        let bytes = try Data(contentsOf: zip, options: .mappedIfSafe)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard asset.digest == "sha256:" + hash else { throw URLError(.cannotDecodeContentData) }

        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        let app = dir.appendingPathComponent("Booth.app")
        do {
            try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path])
            guard Self.matches(app, version: version) else { throw CocoaError(.fileReadCorruptFile) }
            try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            guard fm.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            return Pending(app: app, target: target, running: running, version: version)
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    struct Pending {
        let app: URL
        let target: URL
        let running: String
        let version: String

        func install() throws {
            defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
            // A different Booth process may have updated the app since this download.
            guard BoothRelease.matches(target, version: running) else { throw CocoaError(.fileWriteFileExists) }
            guard renamex_np(app.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }

    private static func matches(_ app: URL, version: String) -> Bool {
        guard app.pathExtension == "app", (try? app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return plist["CFBundleIdentifier"] as? String == "com.anshumanbiswas.booth"
            && plist["CFBundleShortVersionString"] as? String == version && plist["CFBundleExecutable"] as? String == "Booth"
    }

    private static func run(_ path: String, _ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
}
