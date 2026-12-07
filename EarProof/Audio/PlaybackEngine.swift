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

    private(set) var isPlaying = false
    private(set) var atEnd = false
    private(set) var selectedSlot = 0
    private(set) var duration: Double = 0

    /// A song is loaded and the versions can be switched.
    var isLoaded: Bool { !players.isEmpty }
    var outputSampleRate: Double { engine.outputNode.outputFormat(forBus: 0).sampleRate }
    var sourceSampleRate: Double { rate }

    /// Last position seen while playing: after the system stops the engine the players no longer know it.
    @ObservationIgnored private var lastPosition: Double = 0
    @ObservationIgnored private var resumeAfterInterruption = false

    init() {
        let nc = NotificationCenter.default
        // HDMI or receiver change, new output rate, AirPods...: the system stops the engine and the
        // players with it. Start again where we were.
        _ = nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.configurationChanged() }
        }
        // Siri, another app taking the audio, going to the background.
        _ = nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let opts = (n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init) ?? []
            let began = type == .began, resume = opts.contains(.shouldResume)
            MainActor.assumeIsolated { self?.interrupted(began: began, shouldResume: resume) }
        }
    }

    private func configurationChanged() {
        guard isLoaded else { return }
        let wasPlaying = isPlaying
        let pos = wasPlaying ? lastPosition : position
        Diag.log("audio output changed (\(Int(outputSampleRate)) Hz): restarting at \(String(format: "%.1f", pos)) s")
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        analyzer.rate = outputSampleRate
        do { engine.prepare(); try engine.start() } catch {
            Diag.error("audio engine restart failed (\((error as NSError).code))")
            players.forEach { $0.stop() }
            frozen = pos; isPlaying = false
            return
        }
        seek(to: pos, play: wasPlaying)
    }

    private func interrupted(began: Bool, shouldResume: Bool) {
        guard isLoaded else { return }
        if began {
            resumeAfterInterruption = isPlaying
            if isPlaying { players.forEach { $0.pause() }; frozen = lastPosition; isPlaying = false }
            return
        }
        let pos = frozen ?? lastPosition
        let play = resumeAfterInterruption && shouldResume
        resumeAfterInterruption = false
        let gen = generation
        Task {
            _ = try? await AVAudioSession.sharedInstance().activate()
            guard gen == generation, isLoaded else { return }
            if !engine.isRunning { engine.prepare(); try? engine.start() }
            seek(to: pos, play: play)       // fresh schedule: the engine may have been stopped meanwhile
        }
    }

    /// Gains actually applied: level-matching gains scaled so none boosts above unity.
    static func playbackGains(_ raw: [Float]) -> [Float] {
        let scale = 1 / max(raw.max() ?? 1, 1)
        return raw.map { $0 * scale }
    }

    /// slotTiers: tier played by each of the 4 slots.
    func load(_ song: PreparedSong, slotTiers: [Tier], initialSlot: Int) async throws {
        teardown()
        // Another load or a teardown during an await below makes this one stale: stop, touch nothing.
        let mine = generation
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        _ = try? await session.activate()      // async activation: never blocks the main thread
        guard generation == mine else { throw CancellationError() }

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
            guard generation == mine else { throw CancellationError() }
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
              let nt = r.lastRenderTime, let pt = r.playerTime(forNodeTime: nt) else { return isPlaying ? lastPosition : Double(startFrame) / rate }
        let p = max(0, min(Double(startFrame + pt.sampleTime) / rate, duration))
        lastPosition = p
        return p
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
        var lead: AVAudioFramePosition = 0
        if src < 0 {
            lead = -src
            if let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(lead)) {
                b.frameLength = AVAudioFrameCount(lead)
                for c in 0..<Int(f.processingFormat.channelCount) { b.floatChannelData![c].update(repeating: 0, count: Int(lead)) }
                p.scheduleBuffer(b, completionHandler: nil)
            }
            src = 0
        }
        // Every slot covers the same stretch of the lossless timeline: from `frame` to the end of the song.
        let count = max(0, min(f.length - src, length - frame - lead))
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

    // MARK: version switching (instant cut, timing untouched)

    /// Hard cut: the new version takes over at the next render cycle. Every slot is set, so a quick
    /// run across A-D can never leave two versions playing at once. The versions are sample-aligned,
    /// so the cut keeps the waveform continuous apart from the (small) coding difference.
    func select(slot: Int) {
        guard slot != selectedSlot, players.indices.contains(slot) else { return }
        selectedSlot = slot
        for (i, p) in players.enumerated() { p.volume = i == slot ? gains[i] : 0 }
    }
}
