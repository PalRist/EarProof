// macOS test harness for the parts that make the test fair: scoring, MP3 encode, alignment, level matching.
// Run with scripts/run-tests.sh. No device needed.
import Foundation
import AVFoundation
import Network

nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "PASS " : "FAIL ") + what)
    if !ok { failures += 1 }
}

// MARK: Scoring
check(abs(Scoring.expectedD - 5.0) < 1e-12, "expected distance per song is 5")
check(abs(Scoring.perSong.values.reduce(0, +) - 1) < 1e-12, "per-song distribution sums to 1")
check(Scoring.distance(labels: Tier.allCases.map { Optional($0) }, mapping: Tier.allCases) == 0, "perfect ranking has distance 0")
check(Scoring.distance(labels: Tier.allCases.reversed().map { Optional($0) }, mapping: Tier.allCases) == 8, "reversed ranking has distance 8")
check(Scoring.score(averageD: 5) == 0 && Scoring.score(averageD: 0) == 100, "score is 0 at chance and 100 when perfect")
for n in [1, 5, 20, 200] {
    let dist = Scoring.sumDistribution(songs: n)
    check(abs(dist.values.reduce(0, +) - 1) < 1e-9, "n=\(n): sum distribution sums to 1")
}
var last = 0.0, monotonic = true
for s in 0...40 { let c = Scoring.chanceByGuessing(sumD: s, songs: 10); if c < last { monotonic = false }; last = c }
check(monotonic, "chanceByGuessing never decreases with sumD")
check(Scoring.chanceByGuessing(sumD: 0, songs: 1) == 1.0 / 24, "perfect single song: 1 in 24")
let t1 = Scoring.thresholdScore(songs: 1), t200 = Scoring.thresholdScore(songs: 200)
check(t1 > 90 && t200 > 0 && t200 < t1, "threshold falls as songs increase (\(t1) -> \(t200))")
// Threshold must agree with a slow brute-force definition.
func slowThreshold(_ n: Int) -> Double {
    let dist = Scoring.sumDistribution(songs: n)
    var best = 0
    for s in dist.keys.sorted() where Scoring.chanceByGuessing(sumD: s, songs: n) < 0.05 { best = s }
    return Scoring.score(averageD: Double(best) / Double(n))
}
check([1, 3, 10, 40].allSatisfy { abs(Scoring.thresholdScore(songs: $0) - slowThreshold($0)) < 1e-9 }, "threshold matches brute force")

// MARK: signal helpers
struct LCG { var s: UInt64; mutating func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: s >> 11) % 20001 - 10000) / 10000 } }
let rate = 44_100.0
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("earproof-tests-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

/// Noise-like "music": filtered noise plus a few tones, 12 s stereo, starts loud.
func makeSource(seconds: Double, amplitude: Float = 1, leadingSilence: Double = 0, tonalOnly: Bool = false) throws -> URL {
    let url = dir.appendingPathComponent("source-\(Int(seconds))-\(UUID().uuidString.prefix(6)).caf")
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
    let n = AVAudioFrameCount(seconds * rate)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
    buf.frameLength = n
    var rng = LCG(s: 42)
    var lp: [Float] = [0, 0]
    for i in 0..<Int(n) {
        let t = Float(i) / Float(rate)
        for c in 0..<2 {
            lp[c] = 0.7 * lp[c] + 0.3 * rng.next()
            let tones = 0.15 * sinf(2 * .pi * 220 * t) + 0.1 * sinf(2 * .pi * (1000 + 37 * Float(c)) * t) + 0.05 * sinf(2 * .pi * 5000 * t)
            let v = tonalOnly ? 0.4 * sinf(2 * .pi * 220 * t) + 0.2 * sinf(2 * .pi * 440 * t) : 0.5 * lp[c] + tones
            buf.floatChannelData![c][i] = Double(t) < leadingSilence ? 0 : v * amplitude
        }
    }
    let f = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                                        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
                                                        AVLinearPCMIsFloatKey: true], commonFormat: .pcmFormatFloat32, interleaved: false)
    try f.write(from: buf)
    return url
}

do {
    let src = try makeSource(seconds: 12)
    let ref = try AVAudioFile(forReading: src)

    // MARK: encode + bitrate
    var offsets: [Int] = []
    for tier in Tier.lossy {
        let out = dir.appendingPathComponent("\(tier.rawValue).mp3")
        try SongPreparer.encodeMP3(from: src, to: out, rate: rate, kbps: tier.bitrate! / 1000)
        let f = try AVAudioFile(forReading: out)
        let kbps = try SongPreparer.audioPayloadBytes(out) * 8 / (Double(f.length) / f.processingFormat.sampleRate) / 1000
        let target = Double(tier.bitrate! / 1000)
        check(abs(kbps - target) / target < 0.02, "\(tier.title): measured \(String(format: "%.2f", kbps)) kbps within 2% of \(Int(target))")
        let info = try SongPreparer.trackInfo(out)
        check(info.codec == "MP3 (LAME)" && info.sampleRate == rate && info.channels == 2, "\(tier.title): trackInfo reports MP3 / 44100 / 2ch")

        // MARK: align
        let window = try SongPreparer.alignmentWindow(ref)
        let o = try SongPreparer.align(reference: ref, candidate: out, window: window)
        offsets.append(o)
        check(o == 576, "\(tier.title): alignment offset is the 576-sample LAME delay (got \(o))")

        // MARK: gain (loudness matching brings each lossy file to the lossless loudness)
        let g = SongPreparer.loudnessGain(reference: try SongPreparer.loudness(of: src).lufs, measured: try SongPreparer.loudness(of: out).lufs)
        // The synthetic source is full-band noise, so the 128 kbps low-pass removes audible energy: allow 1 dB.
        check(abs(20 * log10(Double(g))) < 1, "\(tier.title): loudness-match gain \(String(format: "%+.2f", 20 * log10(Double(g)))) dB is near 0")
    }

    // MARK: align refuses rather than guessing
    let shortSrc = try makeSource(seconds: 1)
    let shortOut = dir.appendingPathComponent("short.mp3")
    try SongPreparer.encodeMP3(from: shortSrc, to: shortOut, rate: rate, kbps: 128)
    let shortRef = try AVAudioFile(forReading: shortSrc)
    let w = try SongPreparer.alignmentWindow(shortRef)
    var refused = false
    do { _ = try SongPreparer.align(reference: shortRef, candidate: shortOut, window: w) } catch is AlignFailure { refused = true }
    check(refused, "a 1 s song is refused, not silently misaligned")

    // Unrelated candidate must be refused too.
    var rng = LCG(s: 7)
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
    let nb = AVAudioFrameCount(12 * rate)
    let noise = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: nb)!; noise.frameLength = nb
    for c in 0..<2 { for i in 0..<Int(nb) { noise.floatChannelData![c][i] = 0.4 * rng.next() } }
    let noiseURL = dir.appendingPathComponent("noise.caf")
    let nf = try AVAudioFile(forWriting: noiseURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    try nf.write(from: noise)
    let noiseMP3 = dir.appendingPathComponent("noise.mp3")
    try SongPreparer.encodeMP3(from: noiseURL, to: noiseMP3, rate: rate, kbps: 128)
    let win = try SongPreparer.alignmentWindow(ref)
    var refusedOther = false
    do { _ = try SongPreparer.align(reference: ref, candidate: noiseMP3, window: win) } catch is AlignFailure { refusedOther = true }
    check(refusedOther, "an unrelated file is refused")
} catch {
    check(false, "unexpected error: \(error)")
}

// MARK: scoring speed (the results screen computes this on every render)
do {
    let t = Date()
    _ = Scoring.thresholdScore(songs: 199)
    check(Date().timeIntervalSince(t) < 1.0, "threshold for 199 songs computes in under a second")
}

// MARK: history store
do {
    func sitting(_ minutes: Int, id: UUID = UUID()) -> Sitting {
        Sitting(id: id, date: Date(timeIntervalSince1970: 1_700_000_000 + Double(minutes) * 60), encoderProfile: 1,
                songs: [SongTrial(song: SongRef(jamendoID: "x\(minutes)", title: "t", artist: "a", licence: "l", flacSHA256: nil), mapping: Tier.allCases)],
                outputNote: nil)
    }
    HistoryStore.reset()
    check(HistoryStore.load().isEmpty, "history starts empty")
    let a = sitting(1), b = sitting(2)
    HistoryStore.append(b); HistoryStore.append(a)
    check(HistoryStore.load().map(\.id) == [a.id, b.id], "history is merged and ordered by date")
    HistoryStore.append(a)
    check(HistoryStore.load().count == 2, "the same sitting is never listed twice")
    for m in 3...30 { HistoryStore.append(sitting(m)) }
    let h = HistoryStore.load()
    check(h.count == 20 && h.last?.songs.first?.song.jamendoID == "x30", "history keeps the newest 20")
    HistoryStore.reset()
    check(HistoryStore.load().isEmpty, "history reset empties it")

    // Long sittings: the stored history must stay under the size limit, dropping the oldest first.
    func big(_ minutes: Int) -> Sitting {
        var s = sitting(minutes)
        s.songs = (0..<200).map { k in
            var t = SongTrial(song: SongRef(jamendoID: "\(minutes)-\(k)", title: "A fairly long song title", artist: "Some artist",
                                            licence: "CC BY-NC-SA 4.0", flacSHA256: String(repeating: "ab", count: 32)),
                              mapping: Tier.allCases)
            t.labels = Tier.allCases.map { Optional($0) }; t.measuredKbps = [0, 320, 256, 128]; t.gainDB = [0, -0.1, -0.2, -0.3]
            return t
        }
        return s
    }
    let bigs = (1...20).map(big)
    let data = HistoryStore.encodeTrimmed(bigs)
    let kept = data.flatMap { try? JSONDecoder().decode([Sitting].self, from: $0) } ?? []
    check((data?.count ?? .max) <= HistoryStore.maxBytes && !kept.isEmpty && kept.last?.id == bigs.last?.id,
          "20 sittings of 200 songs are trimmed to fit (\(kept.count) kept, \(data?.count ?? 0) bytes), newest kept")
}

// MARK: identity and Jamendo responses
do {
    let u = URL(string: "https://example.com/a.flac")!
    let a = Track(id: "1", name: "n", artist: "a", imageURL: URL(string: "https://img/1"), previewURL: nil, flacURL: u, licence: "CC")
    let b = Track(id: "1", name: "n", artist: "a", imageURL: URL(string: "https://img/2"), previewURL: nil, flacURL: u, licence: "CC")
    check(a == b && Set([a, b]).count == 1, "the same Jamendo song from two endpoints is one song")
    check(JamendoClient.isSuccess(Data(#"{"headers":{"status":"success","code":0},"results":[]}"#.utf8)), "a good response is cached")
    check(!JamendoClient.isSuccess(Data(#"{"headers":{"status":"failed","code":5,"error_message":"bad id"},"results":[]}"#.utf8)), "an error response is not cached")
    check(!JamendoClient.isSuccess(Data("<html>".utf8)), "a non-JSON response is not cached")
}

// MARK: awkward songs: align must either be right or refuse, never be wrong
do {
    func offset(of src: URL, label: String, expectExact: Bool) throws {
        let ref = try AVAudioFile(forReading: src)
        let out = dir.appendingPathComponent("awkward-\(UUID().uuidString.prefix(6)).mp3")
        try SongPreparer.encodeMP3(from: src, to: out, rate: rate, kbps: 128)
        let w = try SongPreparer.alignmentWindow(ref)
        do {
            let o = try SongPreparer.align(reference: ref, candidate: out, window: w)
            check(o == 576, "\(label): offset is 576 (got \(o))")
        } catch let why as AlignFailure {
            check(!expectExact, "\(label): refused (\(why)) - acceptable only for songs that are truly ambiguous")
        }
    }
    try offset(of: try makeSource(seconds: 12, amplitude: 0.01), label: "very quiet song", expectExact: true)
    try offset(of: try makeSource(seconds: 12, leadingSilence: 5), label: "5 s silent intro", expectExact: true)
    try offset(of: try makeSource(seconds: 120), label: "2 minute song", expectExact: true)
    try offset(of: try makeSource(seconds: 12, tonalOnly: true), label: "pure tonal song", expectExact: false)
    try offset(of: try makeSource(seconds: 45, leadingSilence: 35), label: "35 s silent intro", expectExact: true)
}

// MARK: sample rates and channels
check(SongPreparer.mp3Rate(for: 44_100) == 44_100 && SongPreparer.mp3Rate(for: 48_000) == 48_000 && SongPreparer.mp3Rate(for: 32_000) == 32_000,
      "MP3 rates are kept as they are")
check(SongPreparer.mp3Rate(for: 88_200) == 44_100 && SongPreparer.mp3Rate(for: 96_000) == 48_000 && SongPreparer.mp3Rate(for: 22_050) == 44_100
      && SongPreparer.mp3Rate(for: 37_800) == 48_000, "other rates go to a rate MP3 supports (88.2->44.1, 96->48, 37.8->48)")
do {
    // 5.1 with sound only in the centre channel: the stereo version must not be silent.
    let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A)!   // L R C LFE Ls Rs
    let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
    let n = AVAudioFrameCount(rate * 2)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!; buf.frameLength = n
    for c in 0..<6 { for i in 0..<Int(n) { buf.floatChannelData![c][i] = c == 2 ? 0.5 * sinf(2 * .pi * 440 * Float(i) / Float(rate)) : 0 } }
    let url = dir.appendingPathComponent("centre.caf")
    var settings = fmt.settings; settings[AVFormatIDKey] = kAudioFormatLinearPCM
    try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false).write(from: buf)
    var peak: Float = 0
    try SongPreparer.forEachStereoBuffer(from: url, rate: rate) { b in
        for c in 0..<2 { for i in 0..<Int(b.frameLength) { peak = max(peak, abs(b.floatChannelData![c][i])) } }
    }
    check(peak > 0.1, "5.1 centre channel is mixed into stereo (peak \(String(format: "%.2f", peak)))")
} catch { check(false, "5.1 downmix: \(error)") }

// Optional: real audio, e.g. scripts/run-tests.sh ~/Music/song.flac
for path in CommandLine.arguments.dropFirst() {
    do {
        let ref = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let r = ref.processingFormat.sampleRate
        let lossless = dir.appendingPathComponent("real.caf")
        try SongPreparer.convert(from: URL(fileURLWithPath: path), to: lossless, rate: r, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: r, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true])
        let lf = try AVAudioFile(forReading: lossless)
        let window = try SongPreparer.alignmentWindow(lf)
        func timed<T>(_ what: String, _ f: () throws -> T) rethrows -> T { let t = Date(); let r = try f(); print(String(format: "  %@: %.2f s", what, Date().timeIntervalSince(t))); return r }
        _ = try timed("loudness lossless") { try SongPreparer.loudness(of: lossless) }
        for tier in Tier.lossy {
            let out = dir.appendingPathComponent("real-\(tier.rawValue).mp3")
            try SongPreparer.encodeMP3(from: lossless, to: out, rate: r, kbps: tier.bitrate! / 1000)
            _ = try timed("loudness \(tier.title)") { try SongPreparer.loudness(of: out) }
            _ = try timed("trackInfo \(tier.title)") { try SongPreparer.trackInfo(out) }
            // Null test: how far is each MP3 from the lossless original (after alignment)? Informational.
            if let o = try? SongPreparer.align(reference: lf, candidate: out, window: window) {
                let n = Int(r * 60)
                let a = try SongPreparer.readMono(lf, start: 0, count: n)
                let b = try SongPreparer.readMono(try AVAudioFile(forReading: out), start: AVAudioFramePosition(o), count: n)
                let m = min(a.count, b.count)
                var sig = 0.0, err = 0.0
                for i in 0..<m { sig += Double(a[i] * a[i]); err += Double((a[i] - b[i]) * (a[i] - b[i])) }
                print(String(format: "  null test %@: signal-to-difference %.1f dB over %d s", tier.title, 10 * log10(sig / max(err, 1e-20)), m / Int(r)))
            }
            do { let o = try timed("align \(tier.title)") { try SongPreparer.align(reference: lf, candidate: out, window: window) }; check(o == 576, "real \((path as NSString).lastPathComponent) \(tier.title): offset \(o)") }
            catch { check(false, "real \((path as NSString).lastPathComponent) \(tier.title): \(error)") }
        }
    } catch { check(false, "real file \(path): \(error)") }
}

// Full pipeline on the first real file, plus cancellation.
if let path = CommandLine.arguments.dropFirst().first {
    let track = Track(id: "test-\(UUID().uuidString.prefix(6))", name: "t", artist: "a", imageURL: nil, previewURL: nil, flacURL: URL(fileURLWithPath: path), licence: "")
    do {
        if let u = ProcessInfo.processInfo.environment["EARPROOF_TEST_URL"].flatMap(URL.init(string:)) {
            let rt = Track(id: "test-remote", name: "t", artist: "a", imageURL: nil, previewURL: nil, flacURL: u, licence: "")
            do { let song = try await SongPreparer.prepare(rt) { _ in }; check(song.files.count == 4, "remote prepare() completes") }
            catch { check(false, "remote prepare() failed: \(error)") }
        }
        do { let song = try await SongPreparer.prepare(track) { _ in }; check(song.offsets.count == 4 && song.files.count == 4, "prepare() completes: offsets \(song.offsets)") }
        catch { check(false, "prepare() failed: \(error)") }
        let t2 = Track(id: "test-\(UUID().uuidString.prefix(6))", name: "t", artist: "a", imageURL: nil, previewURL: nil, flacURL: URL(fileURLWithPath: path), licence: "")
        let task = Task { try await SongPreparer.prepare(t2) { _ in } }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do { _ = try await task.value; check(false, "cancelled prepare() should throw") } catch is CancellationError { check(true, "cancelled prepare() throws CancellationError") } catch { check(false, "cancelled prepare() threw \(error)") }
        SongPreparer.evict(keeping: [])
    }
}

// MARK: loudness (BS.1770) and playback levels
do {
    // Reference point of the standard: a 997 Hz sine at -20 dBFS in both channels reads -20 LUFS.
    for fs in [44_100.0, 48_000.0] {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fs, channels: 2, interleaved: false)!
        let n = AVAudioFrameCount(fs * 5)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!; buf.frameLength = n
        for c in 0..<2 { for i in 0..<Int(n) { buf.floatChannelData![c][i] = 0.1 * sinf(2 * .pi * 997 * Float(i) / Float(fs)) } }
        let url = dir.appendingPathComponent("sine-\(Int(fs)).caf")
        try AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false).write(from: buf)
        let m = try SongPreparer.loudness(of: url)
        check(abs(m.lufs + 20) < 0.1 && abs(m.peak - 0.1) < 0.001,
              "\(Int(fs)) Hz: -20 dBFS 997 Hz sine reads \(String(format: "%.2f", m.lufs)) LUFS (expect -20.0), peak \(m.peak)")
    }
    check(SongPreparer.gatedLoudness([]) == -.infinity && SongPreparer.gatedLoudness([0, 0, 0, 0, 0]) == -.infinity, "silence has no loudness")
    // Quiet passages below the relative gate don't drag the measurement down (an ungated mean would be 3 dB lower;
    // only the few blocks straddling the change count, as the standard says).
    let loud = Array(repeating: 0.01, count: 50), quiet = Array(repeating: 0.00001, count: 50)
    let gatedDiff = SongPreparer.gatedLoudness(loud) - SongPreparer.gatedLoudness(loud + quiet)
    check(gatedDiff >= 0 && gatedDiff < 0.2, "relative gate ignores the quiet half (\(String(format: "%.2f", gatedDiff)) dB)")
    check(SongPreparer.loudnessGain(reference: -20, measured: -21) > 1.12 && SongPreparer.loudnessGain(reference: -20, measured: -40) == 4,
          "gain makes up the difference, at most +12 dB")

    let g = Levels.playbackGains(raw: [1, 1, 1, 1.05], peaks: [0.5, 0.5, 0.5, 0.5])
    check(abs(Double(g[3]) - 0.891) < 0.001 && abs(Double(g[0] / g[3]) - 1 / 1.05) < 1e-6, "1 dB headroom, relative levels kept")
    let hot = Levels.playbackGains(raw: [1, 1, 1, 1], peaks: [0.98, 1.0, 1.3, 1.1])
    check(zip(hot, [0.98, 1.0, 1.3, 1.1] as [Float]).allSatisfy { $0 * $1 <= 1.0001 } && Set(hot).count == 1,
          "an MP3 overshoot gets more headroom, the same for all four")
} catch { check(false, "loudness: \(error)") }

// MARK: kept downloads
do {
    let flac = dir.appendingPathComponent("fake.flac")
    try (Data("fLaC".utf8) + Data(repeating: 7, count: 1000)).write(to: flac)
    let id = "earproof-test-\(UUID().uuidString.prefix(8))"
    let t = Track(id: id, name: "t", artist: "a", imageURL: nil, previewURL: nil, flacURL: flac, licence: "")
    let first = try await SongPreparer.download(t)
    try FileManager.default.removeItem(at: flac)                      // the source is gone now...
    let second = try await SongPreparer.download(t)                   // ...but the kept copy is used
    check(first == second && SongPreparer.hasFLACHeader(second), "a downloaded FLAC is kept and reused")
    try? FileManager.default.removeItem(at: second)
} catch { check(false, "downloads: \(error)") }

// MARK: FLAC check cache
do {
    let file = dir.appendingPathComponent("checks.json")
    let a = FLACCheckCache(file: file)
    await a.store(["1": true, "2": false])
    let b = FLACCheckCache(file: file)                                 // as after a restart
    let r = await b.results(for: ["1", "2", "3"])
    check(r == ["1": true, "2": false], "FLAC check answers survive a restart; unknown ids stay unknown")
}

// MARK: song queue (preparation of the current and next song)
final class FakePreparer: SongPreparing, @unchecked Sendable {
    private let lock = NSLock()
    private var _evicted: [Set<String>] = []
    private var _priorities: [String: TaskPriority] = [:]
    var evicted: [Set<String>] { lock.withLock { _evicted } }
    var priorities: [String: TaskPriority] { lock.withLock { _priorities } }
    let delay: Duration
    init(delay: Duration) { self.delay = delay }
    func prepare(_ track: Track, priority: TaskPriority, progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedSong {
        lock.withLock { _priorities[track.id] = priority }
        progress(0.5); progress(0.2)                                     // out of order, as can happen
        // Ignores cancellation on purpose: a run that finishes after being cancelled must not count.
        let until = ContinuousClock.now + delay
        while ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(5)) }
        return PreparedSong(trackID: track.id, dir: URL(fileURLWithPath: "/tmp"), files: [:], offsets: [:], gains: [:], peaks: [:],
                            sampleRate: 44_100, frames: 0, sha256: "", kbps: [:], info: [:],
                            sourceInfo: TrackInfo(codec: "", container: "", sampleRate: 44_100, channels: 2, bitDepth: 16, kbps: 0, bytes: 0, seconds: 0))
    }
    func evict(keeping ids: Set<String>) { lock.withLock { _evicted.append(ids) } }
}
do {
    let fake = FakePreparer(delay: .milliseconds(100))
    let q = SongQueue(preparer: fake)
    let tracks = (0..<5).map { Track(id: "s\($0)", name: "", artist: "", imageURL: nil, previewURL: nil, flacURL: URL(fileURLWithPath: "/x"), licence: "") }
    q.reset(tracks)
    let t0 = q.task(0)!
    check(q.task(0) == t0, "asking twice for a song reuses its run")
    q.task(1, background: true)
    _ = try await t0.value
    try? await Task.sleep(for: .milliseconds(50))
    check(q.isReady(0) && q.progress(0) == 0.5, "a finished song is ready; progress never goes backwards")
    check(fake.priorities["s0"] == .userInitiated && fake.priorities["s1"] == .utility, "the next song is prepared at low priority")

    q.focus(on: 3)                                                    // jump ahead: 0 and 1 are dropped
    check(q.active.isEmpty && !q.isReady(0), "moving on stops other songs' runs")
    check(fake.evicted.last == ["s3", "s4"], "moving on keeps only the files of this song and the next")
    try? await Task.sleep(for: .milliseconds(200))                    // the dropped run for song 1 finishes anyway...
    check(!q.isReady(1), "...but a dropped run never marks its song ready")

    let t3 = q.task(3)!
    q.forget(3)                                                        // e.g. failed: forget it
    let t3b = q.task(3)!
    check(t3 != t3b, "a forgotten song starts afresh")
    _ = try? await t3b.value
    q.cancelAll(evict: true)
    check(q.active.isEmpty && fake.evicted.last == [], "ending the sitting stops everything and deletes all prepared files")
}

// MARK: upload server
do {
    let server = UploadServer()
    server.idleTimeout = 1
    server.start()
    let pin = server.pin
    try? await Task.sleep(for: .milliseconds(300))
    func status(_ path: String) async -> Int {
        let r = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8080\(path)")!)
        return (r?.1 as? HTTPURLResponse)?.statusCode ?? 0
    }
    check(await status("/\(pin)/") == 200, "upload page opens with the PIN")
    check(await status("/favicon.ico") == 404, "a browser's icon request is not a PIN guess")
    // A sender that goes quiet mid-file is dropped after the idle timeout.
    let conn = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)
    conn.start(queue: .global())
    let head = "POST /\(pin)/upload?name=stall.flac HTTP/1.1\r\nHost: x\r\nContent-Length: 1000000\r\n\r\n"
    conn.send(content: Data(head.utf8) + Data(repeating: 1, count: 1000), completion: .idempotent)
    try? await Task.sleep(for: .milliseconds(2500))
    check(server.recent.first?.name == "stall.flac" && server.recent.first?.error?.contains("Timed out") == true && server.inProgress.isEmpty,
          "a stalled upload times out: \(server.recent.first?.error ?? "nothing reported")")
    conn.cancel()
    // Ten wrong PINs and receiving stops.
    for k in 0..<10 { _ = await status("/9\(k)9\(k)/") }
    try? await Task.sleep(for: .milliseconds(200))
    check(server.address == nil && server.error != nil, "receiving stops after 10 wrong PINs")
    server.stop()
}

print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) FAILED.")
exit(failures == 0 ? 0 : 1)
