import Foundation
import AVFoundation
import CryptoKit
import Observation

/// FLAC files the user sent from a phone or computer. Kept in the caches folder,
/// so tvOS may clear them when storage runs low.
@MainActor @Observable
final class LocalLibrary {
    private(set) var tracks: [Track] = []
    /// Format details per track id (sample rate, bit depth, length, size).
    private(set) var info: [String: TrackInfo] = [:]

    nonisolated static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("local-files")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private var reloads = 0

    func reload() async {
        reloads += 1
        let mine = reloads
        // Reading tags and format details opens every file: keep that off the main thread.
        let (out, details) = await Task.detached(priority: .userInitiated) { () -> ([Track], [String: TrackInfo]) in
            let files = ((try? FileManager.default.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "flac" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            var out: [Track] = []
            var details: [String: TrackInfo] = [:]
            for f in files {
                let t = await Self.track(for: f)
                out.append(t)
                details[t.id] = try? SongPreparer.trackInfo(f)
            }
            return (out, details)
        }.value
        guard mine == reloads else { return }      // files arriving quickly: only the newest scan counts
        tracks = out; info = details
    }

    func remove(_ t: Track) {
        reloads += 1                // a scan already under way may still list this file
        try? FileManager.default.removeItem(at: t.flacURL)
        if let art = t.imageURL { try? FileManager.default.removeItem(at: art) }
        tracks.removeAll { $0.id == t.id }
        info[t.id] = nil
    }

    func removeAll() { for t in tracks { remove(t) } }

    /// Cover art pulled out of the FLAC files, so tiles show it like Jamendo songs.
    nonisolated static var artDir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("local-art")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    nonisolated static func track(for file: URL) async -> Track {
        var title = file.deletingPathExtension().lastPathComponent
        var artist = "Local file"
        var artwork: Data?
        let asset = AVURLAsset(url: file)
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                guard let key = item.commonKey?.rawValue else { continue }
                if key == "artwork" {
                    if artwork == nil { artwork = try? await item.load(.dataValue) }
                    continue
                }
                guard let v = try? await item.load(.stringValue), !v.isEmpty else { continue }
                if key == "title" { title = v } else if key == "artist" { artist = v }
            }
        }
        let hash = SHA256.hash(data: Data(file.lastPathComponent.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
        var image: URL?
        if let artwork, !artwork.isEmpty {
            let u = artDir.appendingPathComponent("\(hash).img")
            if FileManager.default.fileExists(atPath: u.path) || (try? artwork.write(to: u)) != nil { image = u }
        }
        return Track(id: "local-\(hash)", name: title, artist: artist, imageURL: image, previewURL: file, flacURL: file, licence: "Your file")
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
