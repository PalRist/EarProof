import Foundation

enum Tier: String, Codable, CaseIterable, Hashable {
    case lossless, aac320, aac256, aac128

    /// 1 = best.
    var rank: Int {
        switch self {
        case .lossless: 1
        case .aac320: 2
        case .aac256: 3
        case .aac128: 4
        }
    }

    var title: String {
        switch self {
        case .lossless: "Lossless"
        case .aac320: "320"
        case .aac256: "256"
        case .aac128: "128"
        }
    }

    /// Target bitrate in bit/s for lossy tiers.
    var bitrate: Int? {
        switch self {
        case .lossless: nil
        case .aac320: 320_000
        case .aac256: 256_000
        case .aac128: 128_000
        }
    }

    static let lossy: [Tier] = [.aac320, .aac256, .aac128]
}

/// Bump when the fixed AAC profile changes.
let encoderProfileVersion = 1
let encoderProfileDescription = "Apple AAC-LC (AVAudioConverter), constant bitrate, max quality, stereo, 128/256/320 kbps"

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

    static func load() -> [Sitting] {
        let data = NSUbiquitousKeyValueStore.default.data(forKey: key)
            ?? UserDefaults.standard.data(forKey: key)
        guard let data, let s = try? JSONDecoder().decode([Sitting].self, from: data) else { return [] }
        return s
    }

    static func append(_ sitting: Sitting) {
        var all = load()
        all.append(sitting)
        all = Array(all.suffix(limit))
        save(all)
    }

    static func reset() { save([]) }

    private static func save(_ all: [Sitting]) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        UserDefaults.standard.set(data, forKey: key)
        NSUbiquitousKeyValueStore.default.set(data, forKey: key)
        NSUbiquitousKeyValueStore.default.synchronize()
    }
}
