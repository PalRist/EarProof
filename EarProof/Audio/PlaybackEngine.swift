import Foundation
import AVFoundation
import Observation

/// The audio output could not be started, even after a retry.
struct AudioStartError: LocalizedError {
    let underlying: Error
    var errorDescription: String? {
        "The audio output could not be started (\((underlying as NSError).code)). Check the audio output and try again. In the simulator, check the Mac's sound output device."
    }
}

/// Four players (A, B, C, D) always run in step; only one is audible.
@MainActor @Observable
final class PlaybackEngine {
    private let engine = AVAudioEngine()
    let analyzer = SpectrumAnalyzer()
    private var tapInstalled = false
    private var players: [AVAudioPlayerNode] = []
    private var files: [AVAudioFile] = []
    private var offsets: [Int] = []
    private var gains: [Float] = []
    private var rate: Double = 48_000
    private var length: AVAudioFramePosition = 0
    private var startFrame: AVAudioFramePosition = 0
    private var generation = 0
    private var fadeTimer: DispatchSourceTimer?

    private(set) var isPlaying = false
    private(set) var atEnd = false
    private(set) var selectedSlot = 0
    private(set) var duration: Double = 0

    var outputSampleRate: Double { engine.outputNode.outputFormat(forBus: 0).sampleRate }
    var sourceSampleRate: Double { rate }

    /// Gains actually applied: level-matching gains scaled so none boosts above unity.
    static func playbackGains(_ raw: [Float]) -> [Float] {
        let scale = 1 / max(raw.max() ?? 1, 1)
        return raw.map { $0 * scale }
    }

    /// slotTiers: tier played by each of the 4 slots.
    func load(_ song: PreparedSong, slotTiers: [Tier], initialSlot: Int) async throws {
        teardown()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        _ = try? await session.activate()      // async activation: never blocks the main thread

        files = try slotTiers.map { try AVAudioFile(forReading: song.files[$0]!) }
        offsets = slotTiers.map { song.offsets[$0] ?? 0 }
        gains = Self.playbackGains(slotTiers.map { song.gains[$0] ?? 1 })   // level matching is always on
        rate = song.sampleRate
        length = song.frames
        duration = Double(length) / rate
        startFrame = 0; atEnd = false; isPlaying = false

        for (i, f) in files.enumerated() {
            let p = AVAudioPlayerNode()
            engine.attach(p)
            try engine.connectNode(p, to: engine.mainMixerNode, format: f.processingFormat)
            p.volume = i == initialSlot ? gains[i] : 0
            players.append(p)
        }
        selectedSlot = initialSlot
        analyzer.rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let a = analyzer
        try? engine.mainMixerNode.__installTap(onBus: 0, bufferSize: 2048, format: nil, error: ()) { buf, _ in a.process(buf) }
        tapInstalled = true
        engine.prepare()
        do { try engine.start() } catch {
            // The audio device sometimes refuses the first start (route change, device still waking up).
            Diag.error("audio engine start failed (\((error as NSError).code)), retrying")
            engine.stop(); engine.reset()
            try? await Task.sleep(for: .milliseconds(500))
            do { engine.prepare(); try engine.start() } catch {
                Diag.error("audio engine start failed again (\((error as NSError).code))")
                throw AudioStartError(underlying: error)
            }
        }
        Diag.log("audio engine running at \(Int(engine.outputNode.outputFormat(forBus: 0).sampleRate)) Hz")
        seek(to: 0, play: false)
    }

    func teardown() {
        generation += 1
        fadeTimer?.cancel(); fadeTimer = nil
        if tapInstalled { engine.mainMixerNode.removeTap(onBus: 0); tapInstalled = false }
        players.forEach { $0.stop(); engine.detach($0) }
        players.removeAll(); files.removeAll()
        if engine.isRunning { engine.stop() }
        isPlaying = false
    }

    private var frozen: Double?   // position while paused or stopped

    var position: Double {
        if !isPlaying, let frozen { return frozen }
        guard let r = players.first, r.isPlaying,
              let nt = r.lastRenderTime, let pt = r.playerTime(forNodeTime: nt) else { return Double(startFrame) / rate }
        return min(Double(startFrame + pt.sampleTime) / rate, duration)
    }

    // MARK: transport

    func seek(to seconds: Double, play: Bool? = nil) {
        guard !players.isEmpty else { return }
        let shouldPlay = play ?? isPlaying
        generation += 1
        let gen = generation
        players.forEach { $0.stop() }
        let frame = AVAudioFramePosition(max(0, min(seconds, duration)) * rate)
        startFrame = min(frame, length)
        atEnd = false
        frozen = Double(startFrame) / rate
        for i in players.indices { schedule(i, from: startFrame, gen: gen) }
        if shouldPlay { startAll() } else { isPlaying = false }
    }

    func seek(by delta: Double) { seek(to: position + delta) }

    func restart() { seek(to: 0, play: true) }

    func togglePlay() {
        if atEnd { restart(); return }
        if isPlaying {
            let pos = position
            players.forEach { $0.pause() }
            frozen = pos
            isPlaying = false
        } else { startAll(resume: true) }
    }

    private func startAll(resume: Bool = false) {
        let t = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.05))
        players.forEach { try? $0.playAudio(at: t) }
        frozen = nil
        isPlaying = true
    }

    private func schedule(_ i: Int, from frame: AVAudioFramePosition, gen: Int) {
        let p = players[i], f = files[i]
        var src = frame + AVAudioFramePosition(offsets[i])
        if src < 0 {
            let lead = AVAudioFrameCount(-src)
            if let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: lead) {
                b.frameLength = lead
                for c in 0..<Int(f.processingFormat.channelCount) { b.floatChannelData![c].update(repeating: 0, count: Int(lead)) }
                p.scheduleBuffer(b, completionHandler: nil)
            }
            src = 0
        }
        let count = max(0, min(f.length - src, length - frame + AVAudioFramePosition(max(offsets[i], 0))))
        guard count > 0 else { return }
        if i == 0 {   // slot 0 is the clock and end-of-song signal
            p.scheduleSegment(f, startingFrame: src, frameCount: AVAudioFrameCount(count), at: nil,
                              completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in self?.finished(gen) }
            }
        } else {
            p.scheduleSegment(f, startingFrame: src, frameCount: AVAudioFrameCount(count), at: nil, completionHandler: nil)
        }
    }

    private func finished(_ gen: Int) {
        guard gen == generation else { return }
        players.forEach { $0.pause() }
        startFrame = length; frozen = duration
        isPlaying = false; atEnd = true
    }

    // MARK: version switching (5 ms equal-power crossfade, timing untouched)

    func select(slot: Int) {
        guard slot != selectedSlot, players.indices.contains(slot) else { return }
        let old = selectedSlot
        selectedSlot = slot
        fadeTimer?.cancel()
        let steps = 5
        var k = 0
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .microseconds(100))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                k += 1
                let x = Float(k) / Float(steps) * .pi / 2
                self.players[old].volume = self.gains[old] * cos(x)
                self.players[slot].volume = self.gains[slot] * sin(x)
                if k >= steps { self.fadeTimer?.cancel(); self.fadeTimer = nil }
            }
        }
        fadeTimer = t
        t.resume()
    }
}
