import Foundation
import CryptoKit

struct Track: Identifiable, Hashable {
    let id: String
    let name: String
    let artist: String
    let imageURL: URL?
    let previewURL: URL?      // standard streamed MP3, preview only
    let flacURL: URL
    let licence: String

    var ref: SongRef { SongRef(jamendoID: id, title: name, artist: artist, licence: licence, flacSHA256: nil) }

    // Identity is the id alone: the same song can come back from two endpoints with, say, a
    // different image URL, and must still count as one song (one cache folder per id).
    static func == (a: Track, b: Track) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

enum JamendoError: LocalizedError {
    case noClientID, http(Int), api(String)
    var errorDescription: String? {
        switch self {
        case .noClientID: "No Jamendo client ID set."
        case .http(let c): "Jamendo is unavailable (HTTP \(c))."
        case .api(let m): "Jamendo: \(m)"
        }
    }
}

struct JamendoClient {
    let clientID: String
    private static let base = "https://api.jamendo.com/v3.0/tracks/"

    private struct Response: Decodable {
        struct Headers: Decodable { let status: String?; let code: Int?; let error_message: String? }
        struct Item: Decodable {
            let id: String
            let name: String
            let artist_name: String
            let image: String?
            let audio: String?
            let audiodownload: String?
            let audiodownload_allowed: Bool?
            let license_ccurl: String?
        }
        let headers: Headers
        let results: [Item]
    }

    /// Raw page of results, already filtered by checks 1 and 2 (download allowed, FLAC link present).
    func page(search: String?, order: String, limit: Int, offset: Int, tags: String? = nil,
              extra: [String: String] = [:]) async throws -> [Track] {
        var c = URLComponents(string: Self.base)!
        var items = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "audiodlformat", value: "flac"),
            URLQueryItem(name: "audiodownload_allowed", value: "true"),
            URLQueryItem(name: "include", value: "licenses"),
            URLQueryItem(name: "order", value: order),
        ]
        if let s = search, !s.isEmpty { items.append(URLQueryItem(name: "search", value: s)) }
        if let t = tags { items.append(URLQueryItem(name: "tags", value: t)) }
        for (k, v) in extra.sorted(by: { $0.key < $1.key }) { items.append(URLQueryItem(name: k, value: v)) }   // sorted: stable cache key
        c.queryItems = items
        let data = try await Self.cachedData(c.url!)
        let r = try JSONDecoder().decode(Response.self, from: data)
        if let code = r.headers.code, code != 0 { throw JamendoError.api(r.headers.error_message ?? "error \(code)") }
        return r.results.compactMap { i in
            guard i.audiodownload_allowed == true, let dl = i.audiodownload, let url = URL(string: dl) else { return nil }
            return Track(id: i.id, name: Self.unescape(i.name), artist: Self.unescape(i.artist_name),
                         imageURL: i.image.flatMap(URL.init(string:)),
                         previewURL: i.audio.flatMap(URL.init(string:)),
                         flacURL: url, licence: Self.licenceName(i.license_ccurl))
        }
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
    }

    // MARK: curated playlist ("Fresh & New", maintained on Jamendo)

    static let playlistID = "500608490"
    static let playlistTitle = "Fresh & New"

    private struct PlaylistResponse: Decodable {
        struct Playlist: Decodable { let tracks: [Response.Item] }
        let results: [Playlist]
    }

    /// Tracks of a Jamendo playlist in playlist order, filtered by checks 1 and 2.
    func playlist(_ id: String = playlistID) async throws -> [Track] {
        var c = URLComponents(string: "https://api.jamendo.com/v3.0/playlists/tracks/")!
        c.queryItems = [URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "format", value: "json"),
                        URLQueryItem(name: "id", value: id), URLQueryItem(name: "audiodlformat", value: "flac")]
        let data = try await Self.cachedData(c.url!)
        let r = try JSONDecoder().decode(PlaylistResponse.self, from: data)
        return (r.results.first?.tracks ?? []).compactMap { i in
            guard i.audiodownload_allowed == true, let dl = i.audiodownload, let url = URL(string: dl) else { return nil }
            return Track(id: i.id, name: Self.unescape(i.name), artist: Self.unescape(i.artist_name),
                         imageURL: i.image.flatMap(URL.init(string:)), previewURL: i.audio.flatMap(URL.init(string:)),
                         flacURL: url, licence: Self.licenceName(i.license_ccurl))
        }
    }

    struct PlaylistInfo: Identifiable, Hashable { let id: String; let name: String }

    private struct PlaylistSearch: Decodable {
        struct Item: Decodable { let id: String; let name: String }
        let results: [Item]
    }

    /// Public Jamendo playlists whose name contains `name`.
    func findPlaylists(_ name: String, limit: Int = 20) async throws -> [PlaylistInfo] {
        var c = URLComponents(string: "https://api.jamendo.com/v3.0/playlists/")!
        c.queryItems = [URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "format", value: "json"),
                        URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "namesearch", value: name)]
        let data = try await Self.cachedData(c.url!)
        let r = try JSONDecoder().decode(PlaylistSearch.self, from: data)
        return r.results.map { PlaylistInfo(id: $0.id, name: Self.unescape($0.name)) }
    }

    /// Tracks by Jamendo ID (for shelves built from your own results), in the order given.
    func tracks(ids: [String]) async throws -> [Track] {
        let ids = Array(ids.filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }.prefix(100))
        guard !ids.isEmpty else { return [] }
        let found = try await page(search: nil, order: "relevance", limit: ids.count, offset: 0,
                                   extra: ["id": ids.joined(separator: " ")])
        let byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byID[$0] }
    }

    /// One shelf's songs. Only `.local` and `.history` need data from outside the client.
    func tracks(for source: ShelfSource, limit: Int = 30) async throws -> [Track] {
        switch source {
        case .playlist(let id): return await usable(try await playlist(id))
        case .query(let order, let tags, let extra):
            return await usable(try await page(search: nil, order: order, limit: limit, offset: 0, tags: tags, extra: extra))
        case .local, .history: return []
        }
    }

    /// Check 3: first bytes carry the `fLaC` signature. nil: no answer (network), so nothing is learned.
    func hasFLACSignature(_ track: Track) async -> Bool? {
        var req = URLRequest(url: track.flacURL)
        req.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        req.timeoutInterval = 15
        guard let (bytes, resp) = try? await URLSession.shared.bytes(for: req),
              let status = (resp as? HTTPURLResponse)?.statusCode else { return nil }
        if status == 404 || status == 410 { return false }          // no file: a definite no
        guard (200..<300).contains(status) else { return nil }
        var head = [UInt8]()
        do { for try await b in bytes { head.append(b); if head.count == 4 { break } } } catch { return nil }
        return head == Array("fLaC".utf8)
    }

    /// Tracks passing checks 1-3. Known answers come from the cache; the rest are probed in parallel
    /// and remembered (a Jamendo file doesn't change, so neither does its answer).
    func usable(_ tracks: [Track], cache: FLACCheckCache = .shared) async -> [Track] {
        let known = await cache.results(for: tracks.map(\.id))
        let unknown = tracks.filter { known[$0.id] == nil }
        let probed: [String: Bool] = await withTaskGroup(of: (String, Bool?).self) { g in
            for t in unknown { g.addTask { (t.id, await hasFLACSignature(t)) } }
            var out: [String: Bool] = [:]
            for await (id, answer) in g { if let answer { out[id] = answer } }
            return out
        }
        if !probed.isEmpty { await cache.store(probed) }
        return tracks.filter { (known[$0.id] ?? probed[$0.id]) == true }
    }

    func search(_ query: String, limit: Int = 30) async throws -> [Track] {
        await usable(try await page(search: query, order: "relevance", limit: limit, offset: 0))
    }

    /// Popular tracks for a genre or mood tag, this month.
    func tagged(_ tag: String, limit: Int = 30) async throws -> [Track] {
        await usable(try await page(search: nil, order: "popularity_month", limit: limit, offset: 0, tags: tag))
    }

    /// Default shelf: the curated playlist.
    func featured() async throws -> [Track] { await usable(try await playlist()) }

    /// Quick pick from a tab's shelves: shelves in random order until there are enough songs, then
    /// shuffled. Stops early, so a tab with many shelves (Genres) costs only a few requests.
    /// Returns fewer than `n` when the shelves run out.
    func quickPick(_ n: Int, from sources: [ShelfSource]) async -> [Track] {
        var pool: [Track] = []
        for s in sources.shuffled() where pool.count < n * 2 {
            let more = (try? await tracks(for: s, limit: 50)) ?? []
            pool += more.filter { t in !pool.contains(where: { $0.id == t.id }) }
        }
        return Array(pool.shuffled().prefix(n))
    }

    /// Quick pick: random songs from the curated playlist; if it has fewer than `n`, top up with this week's trending.
    /// Returns fewer than `n` when not enough usable tracks turn up.
    func quickPick(_ n: Int) async throws -> [Track] {
        var out = Array(try await featured().shuffled().prefix(n))
        var offset = 0
        let cap = max(200, n * 3)    // trending tracks inspected before giving up
        while out.count < n && offset < cap {
            let raw = try await page(search: nil, order: "popularity_week", limit: 50, offset: offset)
            offset += 50
            let fresh = raw.filter { t in !out.contains(where: { $0.id == t.id }) }
            for t in await usable(fresh) where out.count < n { out.append(t) }
            if raw.isEmpty { break }
        }
        return out
    }

    func test() async throws {
        _ = try await page(search: nil, order: "popularity_week", limit: 1, offset: 0)
    }

    static func licenceName(_ url: String?) -> String {
        guard let url, let r = url.range(of: "/licenses/") else { return "CC" }
        let parts = url[r.upperBound...].split(separator: "/")
        guard let kind = parts.first else { return "CC" }
        return "CC " + kind.uppercased() + (parts.count > 1 ? " " + parts[1] : "")
    }

    // MARK: 24 h response cache

    private static func cachedData(_ url: URL) async throws -> Data {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("jamendo-search")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = dir.appendingPathComponent(name)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
           let mod = attrs[.modificationDate] as? Date, Date().timeIntervalSince(mod) < 86_400,
           let d = try? Data(contentsOf: file) { return d }
        do {
            let (d, resp) = try await URLSession.shared.data(from: url)
            if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw JamendoError.http(h.statusCode) }
            // Jamendo reports errors (bad client ID, rate limit) with HTTP 200: never keep those for a day.
            if isSuccess(d) { try? d.write(to: file) }
            return d
        } catch {
            if let d = try? Data(contentsOf: file) { return d }   // stale cache beats nothing
            throw error
        }
    }

    private struct StatusOnly: Decodable {
        struct Headers: Decodable { let code: Int? }
        let headers: Headers?
    }

    /// A response worth caching: valid JSON whose `headers.code`, if present, is 0.
    static func isSuccess(_ d: Data) -> Bool {
        guard let s = try? JSONDecoder().decode(StatusOnly.self, from: d) else { return false }
        return (s.headers?.code ?? 0) == 0
    }
}

/// Answers of the `fLaC` header check by Jamendo track id, kept on disk for good: without it every
/// visit to a tab probed 30-50 files per shelf again.
actor FLACCheckCache {
    static let shared = FLACCheckCache(file: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("jamendo-search").appendingPathComponent("flac-checks.json"))

    private let file: URL
    private var answers: [String: Bool]?

    init(file: URL) { self.file = file }

    func results(for ids: [String]) -> [String: Bool] {
        let all = loaded()
        var out: [String: Bool] = [:]
        for id in ids { if let a = all[id] { out[id] = a } }
        return out
    }

    func store(_ new: [String: Bool]) {
        var all = loaded()
        all.merge(new) { _, b in b }
        answers = all
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: file, options: .atomic)
    }

    private func loaded() -> [String: Bool] {
        if let answers { return answers }
        let a = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Bool].self, from: $0) } ?? [:]
        answers = a
        return a
    }
}

/// Where a shelf's songs come from.
enum ShelfSource: Hashable {
    case playlist(String)
    case query(order: String, tags: String?, extra: [String: String])
    case local                    // your own FLAC files
    case history(HistoryShelf)    // built from saved sittings

    static func top(_ order: String = "popularity_month", tags: String? = nil, _ extra: [String: String] = [:]) -> ShelfSource {
        .query(order: order, tags: tags, extra: extra)
    }
}

enum HistoryShelf: Hashable { case lastSitting, fooledYou }

struct Shelf: Identifiable, Hashable {
    let title: String
    let source: ShelfSource
    var id: String { title }
}

/// The pick screen's tabs and their shelves.
enum BrowseTab: String, CaseIterable, Identifiable {
    case forYou = "For you", revealing = "Revealing", trending = "Trending", genres = "Genres", moods = "Moods", mine = "Mine"
    var id: String { rawValue }

    /// One line under the tabs, where it helps.
    var blurb: String? {
        switch self {
        case .revealing: "Acoustic instruments, cymbals, quiet passages and dense mixes make lossy coding easier to hear."
        case .mine: "Your own FLAC files and any public Jamendo playlist."
        default: nil
        }
    }

    var shelves: [Shelf] {
        switch self {
        case .forYou:
            [Shelf(title: JamendoClient.playlistTitle, source: .playlist(JamendoClient.playlistID)),
             Shelf(title: "Songs that fooled you", source: .history(.fooledYou)),
             Shelf(title: "Your last sitting", source: .history(.lastSitting)),
             Shelf(title: "Featured on Jamendo", source: .top("popularity_month", ["featured": "1"]))]
        case .revealing:
            [Shelf(title: "Acoustic recordings", source: .top("popularity_month", ["acousticelectric": "acoustic"])),
             Shelf(title: "Acoustic jazz", source: .top("popularity_month", tags: "jazz", ["acousticelectric": "acoustic"])),
             Shelf(title: "Classical", source: .top("popularity_month", tags: "classical")),
             Shelf(title: "Instrumental", source: .top("popularity_month", ["vocalinstrumental": "instrumental"])),
             Shelf(title: "Quiet and slow", source: .top("popularity_month", ["speed": "verylow low", "acousticelectric": "acoustic"])),
             Shelf(title: "Dense and loud", source: .top("popularity_month", ["fuzzytags": "rock metal electronic", "speed": "high veryhigh"]))]
        case .trending:
            [Shelf(title: "This week", source: .top("popularity_week")),
             Shelf(title: "This month", source: .top("popularity_month")),
             Shelf(title: "All time", source: .top("popularity_total")),
             Shelf(title: "Newest releases", source: .top("releasedate_desc"))]
        case .genres:
            Browse.genres.map { Shelf(title: $0, source: .top(tags: Browse.tag($0))) }
        case .moods:
            Browse.moods.map { Shelf(title: $0, source: .top(tags: Browse.tag($0))) }
            + [Shelf(title: "Slow", source: .top("popularity_month", ["speed": "verylow low"])),
               Shelf(title: "Fast", source: .top("popularity_month", ["speed": "high veryhigh"]))]
        case .mine:
            [Shelf(title: "My files", source: .local)]
        }
    }

    /// Jamendo shelves a tab's Quick pick draws from.
    var quickPickSources: [ShelfSource] {
        shelves.map(\.source).filter { if case .local = $0 { false } else if case .history = $0 { false } else { true } }
    }
}

/// Genre and mood tags Jamendo understands.
enum Browse {
    static let genres = ["Rock", "Pop", "Electronic", "Hip hop", "Jazz", "Classical", "Ambient", "Metal", "Folk", "Blues", "Reggae", "Lounge", "World", "Soundtrack", "Country", "Funk"]
    static let moods = ["Relaxing", "Energetic", "Happy", "Sad", "Dark", "Epic", "Romantic", "Dreamy", "Powerful", "Groovy"]
    /// Jamendo tags are lower-case without spaces.
    static func tag(_ name: String) -> String { name.lowercased().replacingOccurrences(of: " ", with: "") }
}
