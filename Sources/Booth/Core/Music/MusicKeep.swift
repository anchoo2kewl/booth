import AVFoundation
import Foundation

// Keeping a generated bed you like: it's copied into the library ("Made in Booth") as a tagged AAC file with its
// copyright holder in the file's metadata and in a licence sidecar, plus the spec that made it (so it can be remade
// at another length). Every project can then pick it from the library, and no credit is added to exports: it's yours.
enum MusicKeep {
    static let ownerKey = "musicCopyrightOwner"

    /// Who owns the music made here (Settings: "Music is copyright of"); the user's name until set.
    static var owner: String {
        get {
            let v = UserDefaults.standard.string(forKey: ownerKey)?.trimmingCharacters(in: .whitespaces) ?? ""
            return v.isEmpty ? NSFullUserName() : v
        }
        set { UserDefaults.standard.set(newValue, forKey: ownerKey) }
    }

    static var folder: URL {
        let dir = MusicLibrary.downloads.appendingPathComponent("Made in Booth", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func notice(_ owner: String, year: Int = Calendar.current.component(.year, from: Date())) -> String {
        "© \(year) \(owner). All rights reserved. Made in Booth."
    }

    /// Keep project `p`'s generated music in the library. Returns the kept file.
    static func keep(_ p: Project, name: String? = nil, owner: String? = nil) async throws -> URL {
        let m = FinishSettings.of(p).music
        guard let spec = m.generated else { throw MusicKeepError.nothingGenerated }
        // The project's copy (rendered once per spec, so this finds it rather than making it again).
        let src = try MusicGenerator.file(spec, in: p.dir.appendingPathComponent("music", isDirectory: true))
        let who = owner ?? Self.owner
        let title = name?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            ?? "\(spec.mood.title) \(Int(spec.resolved.tempo)) bpm, variation \(spec.seed)"
        let safe = title.map { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" ? $0 : "-" }
        let dest = folder.appendingPathComponent(String(safe).trimmingCharacters(in: .whitespaces) + ".m4a")
        try? FileManager.default.removeItem(at: dest)
        try await encode(src, to: dest, title: title, owner: who)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let info = LicenseInfo(source: "booth", id: spec.hash, title: title, creator: who, license: "copyright",
                               licenseVersion: nil, licenseURL: nil, url: nil, landingURL: nil,
                               attribution: notice(who), fetched: Date())
        try enc.encode(info).write(to: LicenseInfo.sidecar(for: dest))
        try enc.encode(spec).write(to: dest.appendingPathExtension("spec.json"))
        return dest
    }

    /// AAC 256 kb/s with title, artist and copyright tags.
    static func encode(_ src: URL, to dest: URL, title: String, owner: String) async throws {
        let asset = AVURLAsset(url: src)
        guard let ex = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw MusicKeepError.encode }
        func item(_ id: AVMetadataIdentifier, _ v: String) -> AVMetadataItem {
            let i = AVMutableMetadataItem(); i.identifier = id; i.value = v as NSString; return i
        }
        ex.metadata = [item(.commonIdentifierTitle, title), item(.commonIdentifierArtist, owner),
                       item(.commonIdentifierCopyrights, notice(owner)), item(.commonIdentifierSoftware, "Booth")]
        try await ex.export(to: dest, as: .m4a)
    }
}

enum MusicKeepError: LocalizedError {
    case nothingGenerated, encode
    var errorDescription: String? {
        switch self {
        case .nothingGenerated: "This project's music wasn't made in Booth (make some first)"
        case .encode: "Couldn't encode the music"
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
