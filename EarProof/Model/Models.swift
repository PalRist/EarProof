import Foundation

enum Tier: String, Codable, CaseIterable, Hashable {
    case lossless, mp3_320, mp3_256, mp3_128

    /// 1 = best.
    var rank: Int {
        switch self {
        case .lossless: 1
        case .mp3_320: 2
        case .mp3_256: 3
        case .mp3_128: 4
        }
    }

    var title: String {
        switch self {
        case .lossless: "Lossless"
        case .mp3_320: "320"
        case .mp3_256: "256"
        case .mp3_128: "128"
        }
    }

    /// Target bitrate in bit/s for lossy tiers.
    var bitrate: Int? {
        switch self {
        case .lossless: nil
        case .mp3_320: 320_000
        case .mp3_256: 256_000
        case .mp3_128: 128_000
        }
    }

    static let lossy: [Tier] = [.mp3_320, .mp3_256, .mp3_128]
}

/// Bump when the fixed MP3 profile changes.
let encoderProfileVersion = 2
let encoderProfileDescription = "LAME MP3 3.100, constant bitrate, quality 0 (best), joint stereo, 128/256/320 kbps"

struct SongRef: Codable, Hashable, Identifiable {
    let jamendoID: String
    let title: String
    let artist: String
    let licence: String
    var flacSHA256: String?
    var id: String { jamendoID }
}

struct SongTrial: Codable, Identifiable {
    var id: String { song.jamendoID }
    var song: SongRef
    let mapping: [Tier]          // index 0...3 = tiles A...D
    var labels: [Tier?]          // user's label per tile
    var skipped: Bool
    var listenSeconds: Int
    var switches: Int
    var note: String?            // e.g. "flagged: lossy source"
    var answerRevealed: Bool?    // encoding details were shown (still scored)
    var nerdInfoViewed: Bool?    // live analyser was shown during this song
    var measuredKbps: [Int]?     // per tile, 0 = lossless
    var gainDB: [Double]?        // level-matching gain per tile

    init(song: SongRef, mapping: [Tier]) {
        self.song = song
        self.mapping = mapping
        self.labels = Array(repeating: nil, count: 4)
        self.skipped = false
        self.listenSeconds = 0
        self.switches = 0
    }

    var isLabelled: Bool { labels.allSatisfy { $0 != nil } && Set(labels.compactMap { $0 }).count == 4 }
    var distance: Int? { skipped ? nil : Scoring.distance(labels: labels, mapping: mapping) }
}

struct Sitting: Codable, Identifiable {
    let id: UUID
    let date: Date
    let encoderProfile: Int
    var songs: [SongTrial]
    var outputNote: String?

    var ranked: [SongTrial] { songs.filter { $0.distance != nil } }
}

/// Last 20 sittings, kept in iCloud key-value storage with a local fallback.
enum HistoryStore {
    private static let key = "history.v1"
    private static let limit = 20

    /// Merges iCloud and local copies by `id`, so a dropped iCloud write
    /// (offline, quota, signed out) can't hide newer local sittings.
    static func load() -> [Sitting] {
        func decode(_ d: Data?) -> [Sitting] {
            guard let d, let s = try? JSONDecoder().decode([Sitting].self, from: d) else { return [] }
            return s
        }
        let cloud = decode(NSUbiquitousKeyValueStore.default.data(forKey: key))
        let local = decode(UserDefaults.standard.data(forKey: key))
        var byID: [UUID: Sitting] = [:]
        for s in cloud + local { byID[s.id] = s }
        return Array(byID.values.sorted { $0.date < $1.date }.suffix(limit))
    }

    static func append(_ sitting: Sitting) {
        var all = load()
        all.append(sitting)
        all = Array(all.suffix(limit))
        save(all)
    }

    static func reset() { save([]) }

    /// Jamendo IDs for the shelves built from your results, newest first, without repeats.
    /// Fooled you: songs you ranked no better than chance (D of 4 or more; guessing averages 5).
    static func songIDs(_ shelf: HistoryShelf) -> [String] {
        let sittings = load().reversed()
        let trials: [SongTrial]
        switch shelf {
        case .lastSitting: trials = sittings.first?.songs ?? []
        case .fooledYou: trials = sittings.flatMap { $0.songs.filter { ($0.distance ?? 0) >= 4 } }
        }
        var seen = Set<String>()
        return trials.map(\.song.jamendoID).filter { seen.insert($0).inserted }
    }

    /// iCloud key-value storage takes at most 1 MB per value and tvOS keeps little in user defaults,
    /// and an oversized write is dropped without a word. Long sittings add up (200 songs is about
    /// 90 KB), so the oldest sittings go first until the history fits.
    static let maxBytes = 400_000

    static func encodeTrimmed(_ all: [Sitting]) -> Data? {
        var keep = all[...]
        while let data = try? JSONEncoder().encode(Array(keep)) {
            if data.count <= maxBytes || keep.count <= 1 { return data }
            keep = keep.dropFirst()
        }
        return nil
    }

    private static func save(_ all: [Sitting]) {
        guard let data = encodeTrimmed(all) else { return }
        UserDefaults.standard.set(data, forKey: key)
        NSUbiquitousKeyValueStore.default.set(data, forKey: key)
        NSUbiquitousKeyValueStore.default.synchronize()
    }
}
