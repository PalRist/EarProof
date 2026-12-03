import Foundation
import AVFoundation
import CryptoKit
import Observation

/// FLAC files the user sent from a phone or computer. Kept in the caches folder,
/// so tvOS may clear them when storage runs low.
@MainActor @Observable
final class LocalLibrary {
    private(set) var tracks: [Track] = []

    nonisolated static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("local-files")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func reload() async {
        let files = ((try? FileManager.default.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "flac" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var out: [Track] = []
        for f in files { out.append(await Self.track(for: f)) }
        tracks = out
    }

    func remove(_ t: Track) {
        try? FileManager.default.removeItem(at: t.flacURL)
        tracks.removeAll { $0.id == t.id }
    }

    nonisolated static func track(for file: URL) async -> Track {
        var title = file.deletingPathExtension().lastPathComponent
        var artist = "Local file"
        let asset = AVURLAsset(url: file)
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                guard let key = item.commonKey?.rawValue, let v = try? await item.load(.stringValue), !v.isEmpty else { continue }
                if key == "title" { title = v } else if key == "artist" { artist = v }
            }
        }
        let hash = SHA256.hash(data: Data(file.lastPathComponent.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
        return Track(id: "local-\(hash)", name: title, artist: artist, imageURL: nil, previewURL: file, flacURL: file, licence: "Your file")
    }

    /// True if the file starts with `fLaC` and decodes.
    nonisolated static func isValidFLAC(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: 4) else { return false }
        try? h.close()
        guard head == Data("fLaC".utf8) else { return false }
        return (try? AVAudioFile(forReading: url)) != nil
    }

    nonisolated static func safeName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let cleaned = base.unicodeScalars.map { CharacterSet.alphanumerics.union(.init(charactersIn: " ._-()")).contains($0) ? Character($0) : "_" }
        var name = String(cleaned).trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name.hasPrefix(".") { name = "track.flac" }
        if !name.lowercased().hasSuffix(".flac") { name += ".flac" }
        return name
    }

    nonisolated static func uniqueURL(_ name: String) -> URL {
        var url = dir.appendingPathComponent(name)
        var n = 2
        let stem = (name as NSString).deletingPathExtension
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(stem)-\(n).flac"); n += 1
        }
        return url
    }
}
