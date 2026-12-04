import Foundation

enum Scoring {
    /// Below this many ranked songs the statistics say too little for a verdict.
    static let minSongsForVerdict = 3

    /// D = sum |your rank - true rank| over the four tiles. nil if labels incomplete.
    static func distance(labels: [Tier?], mapping: [Tier]) -> Int? {
        guard labels.count == 4, mapping.count == 4 else { return nil }
        var d = 0
        for i in 0..<4 {
            guard let l = labels[i] else { return nil }
            d += abs(l.rank - mapping[i].rank)
        }
        return d
    }

    /// Distribution of D for a uniformly random labelling (24 permutations).
    static let perSong: [Int: Double] = {
        var counts: [Int: Int] = [:]
        for p in permutations([1, 2, 3, 4]) {
            let d = zip(p, [1, 2, 3, 4]).reduce(0) { $0 + abs($1.0 - $1.1) }
            counts[d, default: 0] += 1
        }
        return counts.mapValues { Double($0) / 24 }
    }()

    static var expectedD: Double { perSong.reduce(0) { $0 + Double($1.key) * $1.value } }  // 5

    private static func permutations(_ a: [Int]) -> [[Int]] {
        if a.count <= 1 { return [a] }
        return a.indices.flatMap { i -> [[Int]] in
            var rest = a; let x = rest.remove(at: i)
            return permutations(rest).map { [x] + $0 }
        }
    }

    /// Exact distribution of the sum of D over n songs.
    static func sumDistribution(songs n: Int) -> [Int: Double] {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let hit = cache, hit.n == n { return hit.dist }
        var dist: [Int: Double] = [0: 1]
        for _ in 0..<max(n, 0) {
            var next: [Int: Double] = [:]
            for (s, p) in dist { for (d, q) in perSong { next[s + d, default: 0] += p * q } }
            dist = next
        }
        cache = (n, dist)
        return dist
    }

    /// The results screen asks for the same n many times; keep the last distribution.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: (n: Int, dist: [Int: Double])?

    /// P(guessing gives a total distance <= sumD). This is a p-value: the chance that a
    /// random ranking does at least this well, not the chance that the listener guessed.
    static func chanceByGuessing(sumD: Int, songs n: Int) -> Double {
        sumDistribution(songs: n).filter { $0.key <= sumD }.values.reduce(0, +)
    }

    static func score(averageD: Double) -> Double { max(0, 100 * (expectedD - averageD) / expectedD) }

    /// Lowest score whose chance by guessing is under 5%.
    static func thresholdScore(songs n: Int) -> Double {
        guard n > 0 else { return 100 }
        let dist = sumDistribution(songs: n)
        var best = 0
        var cumulative = 0.0
        for s in dist.keys.sorted() {
            cumulative += dist[s] ?? 0
            if cumulative < 0.05 { best = s } else { break }
        }
        let avg = Double(best) / Double(n)
        return score(averageD: avg)
    }
}

struct SittingStats {
    let ranked: [SongTrial]
    var n: Int { ranked.count }
    var sumD: Int { ranked.compactMap(\.distance).reduce(0, +) }
    var averageD: Double { n == 0 ? Scoring.expectedD : Double(sumD) / Double(n) }
    var score: Double { Scoring.score(averageD: averageD) }
    let chance: Double
    let threshold: Double
    var hasVerdict: Bool { n >= Scoring.minSongsForVerdict }
    var beatsGuessing: Bool { n > 0 && chance < 0.05 }

    init(ranked: [SongTrial]) {
        self.ranked = ranked
        let n = ranked.count
        let sumD = ranked.compactMap(\.distance).reduce(0, +)
        chance = Scoring.chanceByGuessing(sumD: sumD, songs: n)
        threshold = Scoring.thresholdScore(songs: n)
    }

    /// For neighbouring pairs (better, worse): share of songs where the better was put higher.
    var pairs: [(better: Tier, worse: Tier, share: Double)] {
        let defs: [(Tier, Tier)] = [(.mp3_256, .mp3_128), (.mp3_320, .mp3_256), (.lossless, .mp3_320)]
        return defs.map { better, worse in
            var ok = 0
            for t in ranked {
                guard let bi = t.mapping.firstIndex(of: better), let wi = t.mapping.firstIndex(of: worse),
                      let bl = t.labels[bi], let wl = t.labels[wi] else { continue }
                if bl.rank < wl.rank { ok += 1 }
            }
            return (better, worse, n == 0 ? 0 : Double(ok) / Double(n))
        }
    }

    func hitRate(_ tier: Tier) -> Double {
        guard n > 0 else { return 0 }
        let hits = ranked.filter { t in
            guard let i = t.mapping.firstIndex(of: tier) else { return false }
            return t.labels[i] == tier
        }.count
        return Double(hits) / Double(n)
    }

    /// confusion[true][label] counts.
    var confusion: [Tier: [Tier: Int]] {
        var g: [Tier: [Tier: Int]] = [:]
        for t in ranked {
            for i in 0..<4 { if let l = t.labels[i] { g[t.mapping[i], default: [:]][l, default: 0] += 1 } }
        }
        return g
    }
}
