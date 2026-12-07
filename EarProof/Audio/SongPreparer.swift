import Foundation
import AVFoundation
import Accelerate
import CryptoKit
import LAMEEncoder

struct TrackInfo {
    let codec: String
    let container: String
    let sampleRate: Double
    let channels: Int
    let bitDepth: Int?
    let kbps: Double
    let bytes: Int64
    let seconds: Double
}

struct PreparedSong {
    let trackID: String
    let dir: URL
    let files: [Tier: URL]
    let offsets: [Tier: Int]      // file frame that lines up with lossless frame 0
    let gains: [Tier: Float]      // level-matching gain (1 = unchanged)
    let peaks: [Tier: Float]      // highest sample of each decoded version, before any gain
    let sampleRate: Double
    let frames: AVAudioFramePosition
    let sha256: String
    let kbps: [Tier: Double]       // measured average bitrate of the encoded audio
    let info: [Tier: TrackInfo]
    let sourceInfo: TrackInfo
}

/// Why `SongPreparer.align` refused. Refusing is the safe outcome: a wrong offset would bias the test.
enum AlignFailure: Error, CustomStringConvertible {
    case tooShort, weakPeak, notSharp, ambiguous
    var description: String {
        switch self {
        case .tooShort: "the song is too short to check."
        case .weakPeak: "the versions do not match closely enough."
        case .notSharp: "the match is not a single clean peak."
        case .ambiguous: "the match is ambiguous (repetitive or tonal start)."
        }
    }
}

enum PrepError: LocalizedError {
    case download, decode(String), lossySource, bitrate(Tier, Double), alignment(Tier, AlignFailure)
    var errorDescription: String? {
        switch self {
        case .download: "Download failed."
        case .decode(let m): "Audio error: \(m)"
        case .lossySource: "Source looks like it came from a lossy file."
        case .bitrate(let t, let b): "\(t.title) encoded at \(Int(b / 1000)) kbps, outside 2% of target."
        case .alignment(let t, let why): "Could not align \(t.title) to the sample: \(why.description)"
        }
    }
}

/// What each version is played at.
enum Levels {
    /// Common headroom: decoded MP3 can overshoot where the lossless file does not, and an overshoot
    /// that clips at the output would be a playback fault blamed on the codec.
    static let headroom: Float = 0.891              // -1 dB

    /// `raw`: loudness-matching gains; `peaks`: each version's highest sample before gain.
    /// The matched levels are scaled down by one shared factor: at least 1 dB, more if a version
    /// would still go over full scale. Relative levels never change.
    static func playbackGains(raw: [Float], peaks: [Float]) -> [Float] {
        let top = max(raw.max() ?? 1, 1)
        let matched = raw.map { $0 / top }
        let loudest = zip(matched, peaks).map { $0 * $1 }.max() ?? 0
        let k = loudest > 0 ? min(headroom, 1 / loudest) : headroom
        return matched.map { $0 * k }
    }

    /// Gains for the four slots of a prepared song.
    static func playbackGains(_ song: PreparedSong, _ slotTiers: [Tier]) -> [Float] {
        playbackGains(raw: slotTiers.map { song.gains[$0] ?? 1 }, peaks: slotTiers.map { song.peaks[$0] ?? 1 })
    }
}

enum SongPreparer {
    static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("songs")
    }
    static func dir(for id: String) -> URL { cacheRoot.appendingPathComponent(id) }

    static func evict(keeping ids: Set<String>) {
        let fm = FileManager.default
        for u in (try? fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)) ?? []
        where !ids.contains(u.lastPathComponent) { try? fm.removeItem(at: u) }
    }

    /// Whole pipeline for one song. `progress` is 0...1.
    /// Cancelling the caller cancels the work (detached tasks don't inherit cancellation).
    /// `priority`: `.utility` for the song prepared ahead in the background, so encoding never competes
    /// with playback and focus animations; awaiting it from a higher priority raises it again.
    static func prepare(_ track: Track, priority: TaskPriority = .userInitiated,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedSong {
        let work = Task.detached(priority: priority) { () throws -> PreparedSong in
            let fm = FileManager.default
            let dir = dir(for: track.id)
            let started = Date()
            func took() -> String { String(format: "%.1fs", Date().timeIntervalSince(started)) }
            Diag.log("prepare \(track.id): start")
            try Task.checkCancellation()
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)

            // 1. source: your own file where it is, or the FLAC download (kept for later sittings)
            let downloaded = !track.flacURL.isFileURL
            let source = downloaded ? try await download(track) : track.flacURL
            progress(0.25)
            try Task.checkCancellation()
            let bytes = (try? fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
            Diag.log("prepare \(track.id): source ready, \(bytes / 1_000_000) MB, \(took())")
            let sha = try sha256(of: source)

            let src: AVAudioFile
            do { src = try AVAudioFile(forReading: source) } catch {
                if downloaded { try? fm.removeItem(at: source) }     // a damaged download is fetched again next time
                throw PrepError.decode("FLAC unreadable")
            }
            let srcRate = src.processingFormat.sampleRate
            let srcChannels = src.processingFormat.channelCount

            // Check 4: spectrum
            if srcRate >= 44_100, looksLossy(src) { Diag.log("prepare \(track.id): flagged as lossy source"); throw PrepError.lossySource }
            Diag.log("prepare \(track.id): source \(Int(srcRate)) Hz, \(srcChannels) ch")

            // 2. one resample to <= 48 kHz; mono/multichannel -> stereo
            // MP3 supports 32, 44.1 and 48 kHz: anything else is resampled once, for every version alike.
            let rate = mp3Rate(for: srcRate)
            let lossless: URL
            if rate != srcRate || srcChannels != 2 {
                lossless = dir.appendingPathComponent("lossless.m4a")
                try convert(from: source, to: lossless, rate: rate,
                            settings: [AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: rate,
                                       AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 24])
            } else {
                lossless = source
            }
            progress(0.4)
            try Task.checkCancellation()

            // 3. fixed LAME MP3 profile, three bitrates in parallel
            var files: [Tier: URL] = [.lossless: lossless]
            try await withThrowingTaskGroup(of: (Tier, URL).self) { g in
                for tier in Tier.lossy {
                    g.addTask {
                        let out = dir.appendingPathComponent("\(tier.rawValue).mp3")
                        try encodeMP3(from: lossless, to: out, rate: rate, kbps: tier.bitrate! / 1000)
                        return (tier, out)
                    }
                }
                for try await (t, u) in g { files[t] = u }
            }
            progress(0.7)
            try Task.checkCancellation()
            Diag.log("prepare \(track.id): encoded 3 MP3 versions, \(took())")

            // 6. bitrate check
            var kbps: [Tier: Double] = [:]
            for tier in Tier.lossy {
                let f = try AVAudioFile(forReading: files[tier]!)
                let seconds = Double(f.length) / f.processingFormat.sampleRate
                let size = try audioPayloadBytes(files[tier]!)
                let actual = size * 8 / seconds
                kbps[tier] = actual / 1000
                if abs(actual - Double(tier.bitrate!)) / Double(tier.bitrate!) > 0.02 { throw PrepError.bitrate(tier, actual) }
            }

            // 4. align
            try Task.checkCancellation()
            let ref = try AVAudioFile(forReading: lossless)
            var offsets: [Tier: Int] = [.lossless: 0]
            let window = try alignmentWindow(ref)
            for tier in Tier.lossy {
                do { offsets[tier] = try align(reference: ref, candidate: files[tier]!, window: window) }
                catch let why as AlignFailure { Diag.error("prepare \(track.id): align \(tier.title) refused: \(why)"); throw PrepError.alignment(tier, why) }
            }
            progress(0.85)
            try Task.checkCancellation()
            Diag.log("prepare \(track.id): aligned, offsets \(Tier.lossy.map { offsets[$0] ?? 0 }), \(took())")

            // 5. level-match to lossless: same integrated loudness (ITU-R BS.1770), peaks for headroom
            let ref0 = try loudness(of: lossless)
            var gains: [Tier: Float] = [.lossless: 1]
            var peaks: [Tier: Float] = [.lossless: ref0.peak]
            for (n, tier) in Tier.lossy.enumerated() {
                let m = try loudness(of: files[tier]!)
                gains[tier] = loudnessGain(reference: ref0.lufs, measured: m.lufs)
                peaks[tier] = m.peak
                progress(0.85 + 0.1 * Double(n + 1) / Double(Tier.lossy.count))
            }
            try Task.checkCancellation()

            defer {
                progress(1)
                let db = Tier.lossy.map { String(format: "%+.2f", 20 * log10(Double(gains[$0] ?? 1))) }
                Diag.log("prepare \(track.id): done in \(took()), kbps \(Tier.lossy.map { Int(kbps[$0] ?? 0) }), loudness \(String(format: "%.1f", ref0.lufs)) LUFS, gains dB \(db)")
            }
            return PreparedSong(trackID: track.id, dir: dir, files: files, offsets: offsets, gains: gains, peaks: peaks,
                                sampleRate: ref.processingFormat.sampleRate, frames: ref.length, sha256: sha, kbps: kbps,
                                info: Dictionary(uniqueKeysWithValues: try files.map { ($0.key, try trackInfo($0.value)) }),
                                sourceInfo: try trackInfo(source))
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// The rate every version is made at. MPEG-1 Layer III only knows 32, 44.1 and 48 kHz (LAME refuses
    /// anything else as an output rate); other rates go to the nearest family member: 88.2 -> 44.1, 96 -> 48.
    static func mp3Rate(for src: Double) -> Double {
        if [32_000, 44_100, 48_000].contains(src) { return src }
        if src.truncatingRemainder(dividingBy: 11_025) == 0 { return 44_100 }
        return 48_000
    }

    // MARK: downloads (kept between sittings)

    /// Downloaded FLAC files, one per Jamendo track. Kept for later sittings ("Restart with same songs"
    /// needs no new download). tvOS may clear the caches folder when storage runs low; Settings can too.
    static var downloadsRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("downloads")
    }

    static func downloadedFile(for id: String) -> URL { downloadsRoot.appendingPathComponent("\(id).flac") }

    /// Total size of the kept downloads, in bytes.
    static func downloadsSize() -> Int64 {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: downloadsRoot, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    static func clearDownloads() { try? FileManager.default.removeItem(at: downloadsRoot) }

    /// The track's FLAC: from the kept downloads, or fetched now (Jamendo's storage sometimes times out,
    /// so it retries before giving up). Only a complete file is ever kept.
    static func download(_ track: Track) async throws -> URL {
        let fm = FileManager.default
        let dest = downloadedFile(for: track.id)
        if hasFLACHeader(dest) {
            Diag.log("prepare \(track.id): using the kept download")
            return dest
        }
        try? fm.removeItem(at: dest)
        try fm.createDirectory(at: downloadsRoot, withIntermediateDirectories: true)
        let attempts = 3
        for attempt in 1...attempts {
            do {
                let (tmp, resp) = try await URLSession.shared.download(from: track.flacURL)
                defer { try? fm.removeItem(at: tmp) }
                if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw PrepError.download }
                // A connection that closes early can leave a short file without any error.
                let size = (try? fm.attributesOfItem(atPath: tmp.path)[.size] as? NSNumber)?.int64Value ?? -1
                if resp.expectedContentLength > 0, size != resp.expectedContentLength { throw PrepError.download }
                guard hasFLACHeader(tmp) else { throw PrepError.decode("download is not a FLAC file") }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmp, to: dest)
                return dest
            } catch {
                try Task.checkCancellation()
                Diag.error("prepare \(track.id): download attempt \(attempt)/\(attempts) failed: \(error.localizedDescription)")
                if attempt == attempts { throw error }
                try await Task.sleep(for: .seconds(Double(attempt) * 2))
            }
        }
        throw PrepError.download
    }

    static func hasFLACHeader(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 4)) == Data("fLaC".utf8)
    }

    // MARK: loudness (ITU-R BS.1770-4, the measure behind EBU R128 and streaming loudness targets)

    /// Integrated loudness in LUFS (K-weighted, gated over 400 ms blocks) and the highest sample.
    /// Plain RMS is ruled by the bass, where the ear is least sensitive, and by silence; K-weighting
    /// turns the low end down and the presence range up, and gating leaves out quiet passages, so
    /// equal LUFS is much closer to "sounds equally loud".
    static func loudness(of url: URL) throws -> (lufs: Double, peak: Float) {
        let f = try AVAudioFile(forReading: url)
        let fs = f.processingFormat.sampleRate
        let chans = Int(f.processingFormat.channelCount)
        guard let setup = vDSP_biquad_CreateSetupD(kWeighting(rate: fs), 2) else { throw PrepError.decode("filter") }
        defer { vDSP_biquad_DestroySetupD(setup) }
        var delays = [[Double]](repeating: [Double](repeating: 0, count: 2 * 2 + 2), count: chans)
        let cap: AVAudioFrameCount = 65_536
        let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: cap)!
        var x = [Double](repeating: 0, count: Int(cap)), y = x, sq = x, sum = x
        let sub = max(1, Int((fs / 10).rounded()))       // 100 ms
        var subEnergy: [Double] = []
        var carry = 0.0, carried = 0
        var peak: Float = 0
        while f.framePosition < f.length {
            try f.read(into: buf)
            let n = Int(buf.frameLength)
            if n == 0 { break }
            vDSP_vclrD(&sum, 1, vDSP_Length(n))
            for c in 0..<chans {
                let ch = buf.floatChannelData![c]
                var p: Float = 0
                vDSP_maxmgv(ch, 1, &p, vDSP_Length(n)); peak = max(peak, p)
                vDSP_vspdp(ch, 1, &x, 1, vDSP_Length(n))
                vDSP_biquadD(setup, &delays[c], x, 1, &y, 1, vDSP_Length(n))
                vDSP_vsqD(y, 1, &sq, 1, vDSP_Length(n))
                sum.withUnsafeMutableBufferPointer { s in vDSP_vaddD(s.baseAddress!, 1, sq, 1, s.baseAddress!, 1, vDSP_Length(n)) }
            }
            // Sum of the channels' mean squares per 100 ms, carried across buffer edges.
            var i = 0
            while i < n {
                let take = min(sub - carried, n - i)
                var s = 0.0
                sum.withUnsafeBufferPointer { vDSP_sveD($0.baseAddress! + i, 1, &s, vDSP_Length(take)) }
                carry += s; carried += take; i += take
                if carried == sub { subEnergy.append(carry / Double(sub)); carry = 0; carried = 0 }
            }
        }
        return (gatedLoudness(subEnergy), peak)
    }

    /// BS.1770 gating over 100 ms energies: 400 ms blocks with 75% overlap, an absolute gate at
    /// -70 LUFS, then a relative gate 10 LU below the loudness of what passed it.
    static func gatedLoudness(_ sub: [Double]) -> Double {
        func lufs(_ z: Double) -> Double { -0.691 + 10 * log10(max(z, 1e-20)) }
        let blocks: [Double] = sub.count >= 4
            ? (0...(sub.count - 4)).map { (sub[$0] + sub[$0 + 1] + sub[$0 + 2] + sub[$0 + 3]) / 4 }
            : (sub.isEmpty ? [] : [sub.reduce(0, +) / Double(sub.count)])
        let loudEnough = blocks.filter { lufs($0) > -70 }
        guard !loudEnough.isEmpty else { return -.infinity }
        let relative = lufs(loudEnough.reduce(0, +) / Double(loudEnough.count)) - 10
        let gated = loudEnough.filter { lufs($0) > relative }
        return lufs(gated.reduce(0, +) / Double(gated.count))
    }

    /// K-weighting at any sample rate as two biquads [b0, b1, b2, a1, a2]: the head's high-shelf, then
    /// the RLB high-pass. Coefficients from the BS.1770 analog prototypes (as in libebur128).
    static func kWeighting(rate fs: Double) -> [Double] {
        var k = tan(.pi * 1681.974450955533 / fs)
        let q1 = 0.7071752369554196
        let vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q1 + k * k
        let shelf = [(vh + vb * k / q1 + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q1 + k * k) / a0,
                     2 * (k * k - 1) / a0, (1 - k / q1 + k * k) / a0]
        k = tan(.pi * 38.13547087602444 / fs)
        let q2 = 0.5003270373238773
        a0 = 1 + k / q2 + k * k
        let highPass = [1, -2, 1, 2 * (k * k - 1) / a0, (1 - k / q2 + k * k) / a0]
        return shelf + highPass
    }

    /// Gain that brings `measured` to the `reference` loudness (at most +12 dB; 1 if either is silent).
    static func loudnessGain(reference: Double, measured: Double) -> Float {
        guard reference.isFinite, measured.isFinite else { return 1 }
        return Float(min(pow(10, (reference - measured) / 20), 4))
    }

    // MARK: encode

    /// The fixed MP3 profile: LAME, constant bitrate, quality 0 (best), joint stereo, no Xing/LAME tag.
    /// Input is decoded to stereo float at `rate`, exactly like every other version.
    static func encodeMP3(from: URL, to: URL, rate: Double, kbps: Int) throws {
        guard let lame = lame_init() else { throw PrepError.decode("LAME init failed") }
        defer { lame_close(lame) }
        lame_set_in_samplerate(lame, Int32(rate))
        lame_set_out_samplerate(lame, Int32(rate))
        lame_set_num_channels(lame, 2)
        lame_set_mode(lame, JOINT_STEREO)
        lame_set_VBR(lame, vbr_off)
        lame_set_brate(lame, Int32(kbps))
        lame_set_quality(lame, 0)
        lame_set_bWriteVbrTag(lame, 0)
        lame_set_write_id3tag_automatic(lame, 0)
        guard lame_init_params(lame) >= 0 else { throw PrepError.decode("LAME rejected the settings") }

        FileManager.default.createFile(atPath: to.path, contents: nil)
        let out = try FileHandle(forWritingTo: to)
        defer { try? out.close() }
        var mp3 = [UInt8](repeating: 0, count: 1_440_000 + 7200)

        try forEachStereoBuffer(from: from, rate: rate) { buf in
            let n = Int32(buf.frameLength)
            guard n > 0, let ch = buf.floatChannelData else { return }
            let size = Int32(1.25 * Double(n) + 7200)
            let written = lame_encode_buffer_ieee_float(lame, ch[0], ch[1], n, &mp3, size)
            if written < 0 { throw PrepError.decode("MP3 encode error \(written)") }
            if written > 0 { try out.write(contentsOf: mp3[0..<Int(written)]) }
        }
        let tail = lame_encode_flush(lame, &mp3, Int32(mp3.count))
        if tail > 0 { try out.write(contentsOf: mp3[0..<Int(tail)]) }
    }

    /// Decode `from` and hand over stereo float buffers at `rate` (max-quality resampler if needed).
    static func forEachStereoBuffer(from: URL, rate: Double, _ body: (AVAudioPCMBuffer) throws -> Void) throws {
        let inFile = try AVAudioFile(forReading: from)
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
        guard let conv = AVAudioConverter(from: inFile.processingFormat, to: outFormat) else { throw PrepError.decode("converter") }
        conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        // Surround sources: mix every channel in. Without this the converter keeps only the first two
        // (front left and right) and drops the centre channel, where the vocals usually are.
        if inFile.processingFormat.channelCount > 2 { conv.downmix = true }
        let inCap: AVAudioFrameCount = 16_384
        let inBuf = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat, frameCapacity: inCap)!
        let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 32_768)!
        var done = false
        while !done {
            try Task.checkCancellation()
            var err: NSError?
            let status = conv.convert(to: outBuf, error: &err) { _, st in
                if inFile.framePosition >= inFile.length { st.pointee = .endOfStream; return nil }
                do { try inFile.read(into: inBuf, frameCount: inCap) } catch { st.pointee = .endOfStream; return nil }
                if inBuf.frameLength == 0 { st.pointee = .endOfStream; return nil }
                st.pointee = .haveData
                return inBuf
            }
            if let err { throw PrepError.decode(err.localizedDescription) }
            if outBuf.frameLength > 0 { try body(outBuf) }
            if status == .endOfStream || status == .error || status == .inputRanDry { done = true }
        }
    }

    /// Decode `from`, convert to stereo float at `rate`, write with `settings` (used for ALAC).
    static func convert(from: URL, to: URL, rate: Double, settings: [String: Any]) throws {
        let out = try AVAudioFile(forWriting: to, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try forEachStereoBuffer(from: from, rate: rate) { try out.write(from: $0) }
    }

    // MARK: analysis

    /// Bits per sample from the FLAC STREAMINFO block (the system decoder doesn't report it).
    static func flacBitDepth(_ url: URL) -> Int? {
        guard url.pathExtension.lowercased() == "flac",
              let h = try? FileHandle(forReadingFrom: url), let d = try? h.read(upToCount: 22) else { return nil }
        try? h.close()
        guard d.count == 22, d.prefix(4) == Data("fLaC".utf8) else { return nil }
        let b = [UInt8](d)
        return Int(((b[20] & 1) << 4) | (b[21] >> 4)) + 1
    }

    static func trackInfo(_ url: URL) throws -> TrackInfo {
        let f = try AVAudioFile(forReading: url)
        let sd = f.fileFormat.streamDescription.pointee
        let codec: String
        switch sd.mFormatID {
        case kAudioFormatMPEGLayer3: codec = "MP3 (LAME)"
        case kAudioFormatAppleLossless: codec = "Apple Lossless (ALAC)"
        case kAudioFormatFLAC: codec = "FLAC"
        default: codec = "\(sd.mFormatID)"
        }
        let ext = url.pathExtension.lowercased()
        let container = ext == "m4a" ? "MPEG-4 (.m4a)" : (ext == "mp3" ? "MPEG audio (.mp3)" : ext.uppercased())
        let seconds = Double(f.length) / f.fileFormat.sampleRate
        let bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let payload = (try? audioPayloadBytes(url)) ?? Double(bytes)
        return TrackInfo(codec: codec, container: container, sampleRate: f.fileFormat.sampleRate,
                         channels: Int(f.fileFormat.channelCount),
                         bitDepth: flacBitDepth(url) ?? (sd.mBitsPerChannel > 0 ? Int(sd.mBitsPerChannel) : (f.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int)),
                         kbps: payload * 8 / seconds / 1000, bytes: bytes, seconds: seconds)
    }

    /// Encoded audio bytes only, excluding container overhead.
    static func audioPayloadBytes(_ url: URL) throws -> Double {
        var id: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &id) == noErr, let id else { throw PrepError.decode("m4a unreadable") }
        defer { AudioFileClose(id) }
        var bytes: UInt64 = 0
        var size = UInt32(MemoryLayout<UInt64>.size)
        guard AudioFileGetProperty(id, kAudioFilePropertyAudioDataByteCount, &size, &bytes) == noErr else { throw PrepError.decode("size") }
        return Double(bytes)
    }

    static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var hasher = SHA256()
        while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { hasher.update(data: d) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func readMono(_ f: AVAudioFile, start: AVAudioFramePosition, count: Int) throws -> [Float] {
        guard start < f.length else { return [] }
        f.framePosition = max(0, start)
        let n = AVAudioFrameCount(min(Int64(count), f.length - max(0, start)))
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: n) else { return [] }
        try f.read(into: buf, frameCount: n)
        return mono(buf)
    }

    static func mono(_ buf: AVAudioPCMBuffer) -> [Float] {
        let n = Int(buf.frameLength)
        guard n > 0, let ch = buf.floatChannelData else { return [] }
        var out = [Float](repeating: 0, count: n)
        let c = Int(buf.format.channelCount)
        for i in 0..<c { vDSP.add(out, UnsafeBufferPointer(start: ch[i], count: n), result: &out) }
        if c > 1 { vDSP.multiply(1 / Float(c), out, result: &out) }
        return out
    }

    /// Sharp cut-off check: lots of energy at 10-15 kHz but almost none above 16.5 kHz.
    static func looksLossy(_ f: AVAudioFile) -> Bool {
        let n = 8192, log2n = vDSP_Length(13)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return false }
        defer { vDSP_destroy_fftsetup(setup) }
        let rate = f.processingFormat.sampleRate
        let bin = { (hz: Double) in Int(hz / rate * Double(n)) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var mid = 0.0, high = 0.0, used = 0
        for k in 1...6 {
            let start = f.length * Int64(k) / 7
            guard let x = try? readMono(f, start: start, count: n), x.count == n else { continue }
            var w = [Float](repeating: 0, count: n)
            vDSP.multiply(x, window, result: &w)
            var real = [Float](repeating: 0, count: n / 2), imag = [Float](repeating: 0, count: n / 2)
            var power = [Float](repeating: 0, count: n / 2)
            real.withUnsafeMutableBufferPointer { r in imag.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                w.withUnsafeBufferPointer { p in
                    p.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(n / 2))
            } }
            let m = power[bin(10_000)..<bin(15_000)].reduce(0, +) / Float(bin(15_000) - bin(10_000))
            let hiEnd = min(bin(min(20_000, rate / 2 - 500)), n / 2)
            guard hiEnd > bin(16_500) else { return false }
            let h = power[bin(16_500)..<hiEnd].reduce(0, +) / Float(hiEnd - bin(16_500))
            if m > 1e-6 { mid += Double(m); high += Double(h); used += 1 }
        }
        guard used >= 2 else { return false }
        return 10 * log10(mid / max(high, 1e-30)) > 60
    }

    // MARK: alignment

    /// The best lag must beat the best distant lag by at least 5%.
    static let alignMargin: Float = 0.95

    /// The most energetic 1.5 s in the first minute: the clearest stretch to correlate on.
    /// (A fixed loudness threshold misses quiet classical and ambient intros and lands on near-silence.)
    static func alignmentWindow(_ ref: AVAudioFile) throws -> (start: AVAudioFramePosition, samples: [Float]) {
        let rate = Int(ref.processingFormat.sampleRate)
        let len = rate * 3 / 2
        let lag = 8192                                   // room for negative lags (see `align`)
        let probe = try readMono(ref, start: 0, count: rate * 60)
        let block = 4096
        let span = max(1, len / block)                   // blocks per window
        var energy: [Double] = []
        probe.withUnsafeBufferPointer { p in
            var i = 0
            while i + block <= p.count {
                var e: Float = 0
                vDSP_svesq(p.baseAddress! + i, 1, &e, vDSP_Length(block))
                energy.append(Double(e)); i += block
            }
        }
        // The candidate must still hold window + lag after the start.
        let lastStart = Int(ref.length) - len - lag
        var best = lag / block, bestE = -1.0
        if energy.count >= span {
            var run = energy[0..<span].reduce(0, +)
            for b in 0...(energy.count - span) {
                if b > 0 { run += energy[b + span - 1] - energy[b - 1] }
                if b * block >= lag, b * block <= lastStart, run > bestE { bestE = run; best = b }
            }
        }
        let s = best * block
        return (AVAudioFramePosition(s), try readMono(ref, start: AVAudioFramePosition(s), count: len))
    }

    /// Sample offset d so that candidate[i + d] ~= reference[i]. Throws `AlignFailure` unless the
    /// peak is high, sharp and clearly better than every other lag.
    static func align(reference: AVAudioFile, candidate: URL, window: (start: AVAudioFramePosition, samples: [Float])) throws -> Int {
        let lag = 8192
        let cand = try AVAudioFile(forReading: candidate)
        let ref = window.samples
        let region = try readMono(cand, start: window.start - AVAudioFramePosition(lag), count: ref.count + 2 * lag)
        guard !ref.isEmpty, region.count >= ref.count + 2 * lag else { throw AlignFailure.tooShort }
        let results = 2 * lag + 1
        var corr = [Float](repeating: 0, count: results)
        vDSP_conv(region, 1, ref, 1, &corr, 1, vDSP_Length(results), vDSP_Length(ref.count))
        var peak: Float = 0; var idx: vDSP_Length = 0
        vDSP_maxvi(corr, 1, &peak, &idx, vDSP_Length(results))
        var refE: Float = 0; vDSP_svesq(ref, 1, &refE, vDSP_Length(ref.count))
        var candE: Float = 0
        region.withUnsafeBufferPointer { p in vDSP_svesq(p.baseAddress! + Int(idx), 1, &candE, vDSP_Length(ref.count)) }
        let norm = peak / max((refE * candE).squareRoot(), 1e-12)
        guard norm > 0.9 else { throw AlignFailure.weakPeak }
        // peak must be a single clear sample, not a plateau
        let i = Int(idx)
        guard i > 0, i < results - 1, corr[i] > corr[i - 1], corr[i] > corr[i + 1] else { throw AlignFailure.notSharp }
        // and clearly better than any other lag outside its own main lobe
        let guardBand = 16
        var runnerUp: Float = -.infinity
        for k in 0..<results where abs(k - i) > guardBand { runnerUp = max(runnerUp, corr[k]) }
        guard runnerUp < peak * alignMargin else { throw AlignFailure.ambiguous }
        return i - lag
    }
}
