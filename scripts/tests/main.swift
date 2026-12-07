// macOS test harness for the parts that make the test fair: scoring, MP3 encode, alignment, level matching.
// Run with scripts/run-tests.sh. No device needed.
import Foundation
import AVFoundation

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

        // MARK: gain (level match brings each lossy file to the lossless RMS)
        let refRMS = try SongPreparer.rms(of: src), r = try SongPreparer.rms(of: out)
        let g = refRMS / r
        check(g > 0.8 && g < 1.25, "\(tier.title): level-match gain \(String(format: "%.3f", g)) is near unity")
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
        _ = try timed("rms lossless") { try SongPreparer.rms(of: lossless) }
        for tier in Tier.lossy {
            let out = dir.appendingPathComponent("real-\(tier.rawValue).mp3")
            try SongPreparer.encodeMP3(from: lossless, to: out, rate: r, kbps: tier.bitrate! / 1000)
            _ = try timed("rms \(tier.title)") { try SongPreparer.rms(of: out) }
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
    let sem = DispatchSemaphore(value: 0)
    Task {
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
        sem.signal()
    }
    sem.wait()
}

print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) FAILED.")
exit(failures == 0 ? 0 : 1)
