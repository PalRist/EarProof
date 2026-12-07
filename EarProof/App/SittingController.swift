import Foundation
import AVFoundation
import Observation

enum Phase { case setup, pick, preparing, listening, reveal }

@MainActor @Observable
final class SittingController {
    let settings = AppSettings()
    let engine = PlaybackEngine()
    let local = LocalLibrary()

    var phase: Phase
    var errorMessage: String?
    var showBluetoothWarning = false

    // pick
    var selected: [Track] = []
    // sitting
    private(set) var tracks: [Track] = []
    private(set) var trials: [SongTrial] = []
    private(set) var index = 0
    private(set) var current: PreparedSong?
    var prepareProgress: Double = 0
    private(set) var finished: Sitting?
    private var tasks: [Int: Task<PreparedSong, Error>] = [:]
    private var progressByIndex: [Int: Double] = [:]
    /// Songs fully prepared (in the background or not) and still on disk.
    private(set) var ready: Set<Int> = []
    var nextIsReady: Bool { ready.contains(index + 1) }
    private var outputNote: String?
    private var tick: Task<Void, Never>?

    /// Currently focused version slot (0...3 = A...D).
    var focusSlot = 0
    /// Live analyser panel on the Listen screen (hidden by default).
    private(set) var showNerd = false
    /// Encoding details visible for this song. Still scored, but flagged on the results.
    private(set) var showDetails = false

    init() {
        phase = settings.effectiveClientID == nil ? .setup : .pick
        let info = Bundle.main.infoDictionary
        Diag.log("EarProof \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")), \(ProcessInfo.processInfo.operatingSystemVersionString)")
    }

    var client: JamendoClient? { settings.effectiveClientID.map(JamendoClient.init) }
    var trial: SongTrial { trials[index] }

    // MARK: setup / pick

    func finishSetup() { phase = settings.effectiveClientID == nil ? .setup : .pick }

    static let maxSongs = 200
    /// Shown only once the selection reaches the maximum.
    var maxReached: Bool { selected.count >= Self.maxSongs }

    func toggle(_ t: Track) {
        if let i = selected.firstIndex(of: t) { selected.remove(at: i) }
        else if selected.count < Self.maxSongs { selected.append(t) }
    }

    func requestStart() {
        guard !selected.isEmpty else { return }
        if bluetoothOutput() { showBluetoothWarning = true } else { start(selected) }
    }

    func bluetoothOutput() -> Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP].contains($0.portType)
        }
    }

    private func routeDescription() -> String {
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs
        let names = outs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        return names.isEmpty ? "unknown output" : names
    }

    // MARK: sitting

    func start(_ chosen: [Track]) {
        tracks = chosen
        trials = chosen.map { SongTrial(song: $0.ref, mapping: Self.shuffledTiers()) }
        index = 0
        finished = nil
        tasks.values.forEach { $0.cancel() }      // a restart must not leave the old run writing into the cache
        tasks = [:]; progressByIndex = [:]; ready = []
        outputNote = "Output: " + routeDescription()
        Diag.log("sitting start: \(chosen.count) songs, \(outputNote ?? "output unknown")")
        errorMessage = nil
        go(to: 0)
    }

    func sameSongsAgain() { start(tracks) }

    func newSitting() {
        engine.teardown()
        selected = []; tracks = []; trials = []
        phase = .pick
    }

    /// Fisher–Yates with the system RNG.
    static func shuffledTiers() -> [Tier] {
        var a = Tier.allCases
        var g = SystemRandomNumberGenerator()
        for i in stride(from: a.count - 1, to: 0, by: -1) { a.swapAt(i, Int.random(in: 0...i, using: &g)) }
        return a
    }

    /// `background`: prepared ahead while another song plays, at low priority.
    private func prepareTask(_ i: Int, background: Bool = false) -> Task<PreparedSong, Error>? {
        guard tracks.indices.contains(i) else { return nil }
        if let t = tasks[i] { return t }
        let track = tracks[i]
        let priority: TaskPriority = background ? .utility : .userInitiated
        let t = Task(priority: priority) { [weak self] in
            let song = try await SongPreparer.prepare(track, priority: priority) { p in
                Task { @MainActor in
                    guard let self else { return }
                    let p = max(p, self.progressByIndex[i] ?? 0)      // updates can arrive out of order
                    self.progressByIndex[i] = p
                    if self.index == i { self.prepareProgress = p }
                }
            }
            // A cancelled run's files may already be evicted: don't mark it ready.
            try Task.checkCancellation()
            await MainActor.run { _ = self?.ready.insert(i) }
            return song
        }
        tasks[i] = t
        return t
    }

    func go(to i: Int) {
        guard trials.indices.contains(i) else { return }
        index = i
        focusSlot = 0                    // every song starts on A (the Listen screen moves the cursor there)
        tick?.cancel()
        engine.teardown()
        current = nil
        prepareProgress = progressByIndex[i] ?? 0
        // Already prepared in the background: go straight to the song, no Preparing screen.
        if !ready.contains(i) { phase = .preparing }
        let neighbours = Set([i, i + 1].filter { tracks.indices.contains($0) }.map { tracks[$0].id })
        SongPreparer.evict(keeping: neighbours)
        ready = ready.filter { $0 == i || $0 == i + 1 }
        for k in tasks.keys where !(k == i || k == i + 1) { tasks[k]?.cancel(); tasks[k] = nil }

        guard let task = prepareTask(i) else { return }
        Task {
            do {
                let song = try await task.value
                guard self.index == i else { return }
                do {
                    try await self.begin(song)
                } catch is CancellationError {
                    return
                } catch {
                    // Not about this song (audio output, files): stop and say so.
                    Diag.error("song \(i + 1): playback could not start: \(error.localizedDescription)")
                    self.abort("Song \(i + 1) (\(self.tracks[i].name)): \(error.localizedDescription)")
                    return
                }
                _ = self.prepareTask(i + 1, background: true)     // prepare the next one at low priority
            } catch PrepError.lossySource {
                self.trials[i].skipped = true
                self.trials[i].note = "Flagged: source looks lossy, skipped"
                self.tasks[i] = nil
                if i + 1 < self.trials.count { self.go(to: i + 1) } else { self.finish() }
            } catch is CancellationError {
                // A cancelled run that is still the current one would otherwise sit on "Preparing" forever.
                if self.tasks[i] == task, self.index == i, self.phase == .preparing {
                    Diag.error("song \(i + 1): preparation was cancelled unexpectedly")
                    self.abort("Song \(i + 1) (\(self.tracks[i].name)): preparation was interrupted. Try again.")
                }
            } catch {
                self.skipAfterFailure(i, error)
            }
        }
    }

    /// A song that cannot be prepared (download, decode, alignment...) is skipped and flagged so the
    /// rest of the sitting carries on. If nothing at all can be shown, say why instead.
    private func skipAfterFailure(_ i: Int, _ error: Error) {
        guard index == i else { return }
        let why = error.localizedDescription
        Diag.error("song \(i + 1) (\(tracks[i].name)) skipped: \(why)")
        trials[i].skipped = true
        trials[i].note = "Skipped: \(why)"
        tasks[i] = nil
        if i + 1 < trials.count {
            go(to: i + 1)
        } else if trials.contains(where: { !$0.skipped }) {
            finish()
        } else {
            abort("Song \(i + 1) (\(tracks[i].name)): \(why)")
        }
    }

    private func begin(_ song: PreparedSong) async throws {
        current = song
        trials[index].song.flacSHA256 = song.sha256
        trials[index].note = nil        // an earlier failure (now retried via Previous) no longer applies
        showDetails = false
        if showNerd { trials[index].nerdInfoViewed = true }
        trials[index].measuredKbps = trial.mapping.map { Int((song.kbps[$0] ?? 0).rounded()) }
        let played = PlaybackEngine.playbackGains(trial.mapping.map { song.gains[$0] ?? 1 })
        trials[index].gainDB = played.map { 20 * log10(Double($0)) }
        let slotTiers = trial.mapping            // slots 0...3 = versions A...D
        let mine = index
        try await engine.load(song, slotTiers: slotTiers, initialSlot: focusSlot)
        // You may have moved on, exited or skipped while the audio session was starting.
        guard index == mine, phase != .reveal, phase != .pick else { engine.teardown(); return }
        // The cursor may have moved while the audio started: play what it is on.
        if engine.selectedSlot != focusSlot { engine.select(slot: focusSlot) }
        phase = .listening
        engine.seek(to: 0, play: true)
        startTick()
    }

    private func startTick() {
        tick?.cancel()
        let i = index
        tick = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.index == i, self.phase == .listening else { return }
                if self.engine.isPlaying { self.trials[i].listenSeconds += 1 }
            }
        }
    }

    /// Leave the session without results. Your song selection is kept.
    func discardSession() {
        showNerd = false; engine.analyzer.enabled = false
        tick?.cancel(); engine.teardown()
        tasks.values.forEach { $0.cancel() }; tasks = [:]
        SongPreparer.evict(keeping: [])
        errorMessage = nil
        phase = .pick
    }

    func abort(_ message: String) {
        showNerd = false; engine.analyzer.enabled = false
        tick?.cancel(); engine.teardown()
        tasks.values.forEach { $0.cancel() }; tasks = [:]
        Diag.error("session aborted: \(message)")
        errorMessage = message
        phase = .pick
    }

    // MARK: listen actions

    /// The cursor is on a version tile. While the next song's audio is still starting there is
    /// nothing to switch: remember the tile so playback starts there, and count no switch.
    func focused(slot: Int) {
        guard phase == .listening else { return }
        focusSlot = slot
        guard engine.isLoaded, slot != engine.selectedSlot else { return }
        engine.select(slot: slot)
        trials[index].switches += 1
    }

    func revealDetails() {
        showDetails = true
        trials[index].answerRevealed = true
    }

    func toggleNerd() {
        showNerd.toggle()
        engine.analyzer.enabled = showNerd
        if showNerd { trials[index].nerdInfoViewed = true }
    }

    func outputRoute() -> String { routeDescription() }

    /// Rank button under a tile: next quality not used by another tile
    /// (Lossless -> 320 -> 256 -> 128 -> unlabelled). Never changes the sound.
    func cycleLabel(tile: Int) {
        let order: [Tier?] = [.lossless, .mp3_320, .mp3_256, .mp3_128, nil]
        let used = Set(trials[index].labels.enumerated().filter { $0.offset != tile }.compactMap { $0.element })
        var pos = order.firstIndex { $0 == trials[index].labels[tile] } ?? 4
        for _ in 0..<5 {
            pos = (pos + 1) % 5
            if let t = order[pos], used.contains(t) { continue }
            trials[index].labels[tile] = order[pos]
            break
        }
    }

    var canNext: Bool { phase == .listening && trial.isLabelled }
    var hasPrevious: Bool { index > 0 }

    func next() {
        guard canNext else { return }
        advance()
    }

    func skip() {
        trials[index].skipped = true
        advance()
    }

    private func advance() {
        if index + 1 < trials.count { go(to: index + 1) } else { finish() }
    }

    func previous() {
        guard index > 0 else { return }
        trials[index - 1].skipped = false
        go(to: index - 1)
    }

    func finish() {
        showNerd = false; engine.analyzer.enabled = false
        tick?.cancel(); engine.teardown()
        tasks.values.forEach { $0.cancel() }; tasks = [:]
        SongPreparer.evict(keeping: [])
        // Songs left unlabelled count as skipped.
        for i in trials.indices where !trials[i].isLabelled { trials[i].skipped = true }
        let sitting = Sitting(id: UUID(), date: Date(), encoderProfile: encoderProfileVersion, songs: trials, outputNote: outputNote)
        finished = sitting
        if !sitting.ranked.isEmpty { HistoryStore.append(sitting) }
        phase = .reveal
    }
}
