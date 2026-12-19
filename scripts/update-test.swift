import CryptoKit
import Foundation

@main
enum UpdateTest {
    static func main() throws {
        let zip = URL(fileURLWithPath: CommandLine.arguments[1])
        let version = CommandLine.arguments[2]
        let data = try Data(contentsOf: zip)
        let digest = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let name = "Booth-\(version)-arm64.zip"
        let url = URL(string: "https://github.com/anchoo2kewl/booth/releases/download/v\(version)/\(name)")!
        let asset = BoothRelease.Asset(name: name, size: data.count, digest: digest, browser_download_url: url)
        let release = BoothRelease(tag_name: "v" + version, draft: false, prerelease: false, assets: [asset])
        precondition(release.asset?.digest == digest && !release.newer(than: version))
        let future = BoothRelease(tag_name: "v0.10.0", draft: false, prerelease: false, assets: [])
        precondition(future.newer(than: "0.9.9") && !future.newer(than: "1.0.0"))
        precondition(!BoothRelease.valid("1.2.0-beta") && !BoothRelease.valid("1..0") && !BoothRelease.valid("01.0.0"))
        precondition(!BoothRelease(tag_name: "v9.0.0", draft: true, prerelease: false, assets: []).newer(than: "1.0.0"))
        precondition(!BoothRelease(tag_name: "v9.0.0", draft: false, prerelease: true, assets: []).newer(than: "1.0.0"))
        let wrongURL = BoothRelease.Asset(name: name, size: data.count, digest: digest, browser_download_url: URL(string: "https://example.com/other.zip")!)
        precondition(BoothRelease(tag_name: "v" + version, draft: false, prerelease: false, assets: [wrongURL]).asset == nil)
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let app = dir.appendingPathComponent("Booth.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let old = ["CFBundleIdentifier": "com.anshumanbiswas.booth", "CFBundleShortVersionString": "old", "CFBundleExecutable": "Booth"]
        try PropertyListEncoder().encode(old).write(to: plist)
        let bad = BoothRelease.Asset(name: name, size: data.count, digest: "sha256:bad", browser_download_url: url)
        do {
            _ = try release.stage(app, running: "old", zip: zip, asset: bad)
            fatalError("Accepted a bad digest")
        } catch URLError.cannotDecodeContentData {}
        do {
            try release.stage(app, running: "different", zip: zip, asset: asset).install()
            fatalError("Replaced an unexpected installation")
        } catch CocoaError.fileWriteFileExists {}
        let pending = try release.stage(app, running: "old", zip: zip, asset: asset)
        let before = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: plist))
        precondition(before == old)
        try pending.install()
        precondition(Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version)
        print("Update checks passed for Booth \(version)")
    }
}
