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
}

enum JamendoError: LocalizedError {
    case noClientID, http(Int), api(String), shortFill(Int)
    var errorDescription: String? {
        switch self {
        case .noClientID: "No Jamendo client ID set."
        case .http(let c): "Jamendo is unavailable (HTTP \(c))."
        case .api(let m): "Jamendo: \(m)"
        case .shortFill(let n): "Only \(n) FLAC tracks found"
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
    func page(search: String?, order: String, limit: Int, offset: Int, tags: String? = nil) async throws -> [Track] {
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

    /// Tracks of the playlist in playlist order, filtered by checks 1 and 2.
    func playlist() async throws -> [Track] {
        var c = URLComponents(string: "https://api.jamendo.com/v3.0/playlists/tracks/")!
        c.queryItems = [URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "format", value: "json"),
                        URLQueryItem(name: "id", value: Self.playlistID), URLQueryItem(name: "audiodlformat", value: "flac")]
        let data = try await Self.cachedData(c.url!)
        let r = try JSONDecoder().decode(PlaylistResponse.self, from: data)
        return (r.results.first?.tracks ?? []).compactMap { i in
            guard i.audiodownload_allowed == true, let dl = i.audiodownload, let url = URL(string: dl) else { return nil }
            return Track(id: i.id, name: Self.unescape(i.name), artist: Self.unescape(i.artist_name),
                         imageURL: i.image.flatMap(URL.init(string:)), previewURL: i.audio.flatMap(URL.init(string:)),
                         flacURL: url, licence: Self.licenceName(i.license_ccurl))
        }
    }

    /// Check 3: first bytes carry the `fLaC` signature.
    func hasFLACSignature(_ track: Track) async -> Bool {
        var req = URLRequest(url: track.flacURL)
        req.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        req.timeoutInterval = 15
        guard let (bytes, resp) = try? await URLSession.shared.bytes(for: req),
              (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else { return false }
        var head = [UInt8]()
        do { for try await b in bytes { head.append(b); if head.count == 4 { break } } } catch { return false }
        return head == Array("fLaC".utf8)
    }

    /// Tracks passing checks 1-3, probing signatures in parallel.
    func usable(_ tracks: [Track]) async -> [Track] {
        await withTaskGroup(of: (Int, Bool).self) { g in
            for (i, t) in tracks.enumerated() { g.addTask { (i, await hasFLACSignature(t)) } }
            var ok = Set<Int>()
            for await (i, good) in g where good { ok.insert(i) }
            return tracks.enumerated().filter { ok.contains($0.offset) }.map(\.element)
        }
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

    /// Quick pick: random songs from the curated playlist; if it has fewer than `n`, top up with this week's trending.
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
        if out.count < n { throw JamendoError.shortFill(out.count) }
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
            try? d.write(to: file)
            return d
        } catch {
            if let d = try? Data(contentsOf: file) { return d }   // stale cache beats nothing
            throw error
        }
    }
}

/// Genre and mood tags Jamendo understands.
enum Browse {
    static let genres = ["Rock", "Pop", "Electronic", "Hip hop", "Jazz", "Classical", "Ambient", "Metal", "Folk", "Blues", "Reggae", "Lounge", "World", "Soundtrack", "Country", "Funk"]
    static let moods = ["Relaxing", "Energetic", "Happy", "Sad", "Dark", "Epic", "Romantic", "Dreamy", "Powerful", "Groovy"]
    /// Jamendo tags are lower-case without spaces.
    static func tag(_ name: String) -> String { name.lowercased().replacingOccurrences(of: " ", with: "") }
}
