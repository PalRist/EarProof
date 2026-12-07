import Foundation
import Observation

/// The step that turns a track into four playable versions. A protocol so the queue can be tested
/// without audio files or a network.
protocol SongPreparing: Sendable {
    func prepare(_ track: Track, priority: TaskPriority,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedSong
    /// Delete the prepared files of every song whose id is not in `ids`.
    func evict(keeping ids: Set<String>)
}

struct LivePreparer: SongPreparing {
    func prepare(_ track: Track, priority: TaskPriority,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedSong {
        try await SongPreparer.prepare(track, priority: priority, progress: progress)
    }
    func evict(keeping ids: Set<String>) { SongPreparer.evict(keeping: ids) }
}

/// Preparation of a sitting's songs: the one playing and the next one, ahead of time.
/// One entry per song. Each run carries its own id, so a run that was cancelled or replaced can
/// never mark a song ready or move its progress.
@MainActor @Observable
final class SongQueue {
    private struct Entry {
        let id: UUID
        let task: Task<PreparedSong, Error>
        var progress = 0.0
        var ready = false
    }

    @ObservationIgnored private let preparer: any SongPreparing
    private(set) var tracks: [Track] = []
    private var entries: [Int: Entry] = [:]

    init(preparer: any SongPreparing = LivePreparer()) { self.preparer = preparer }

    /// Fully prepared, files on disk.
    func isReady(_ i: Int) -> Bool { entries[i]?.ready ?? false }
    /// 0...1 for song i.
    func progress(_ i: Int) -> Double { entries[i]?.progress ?? 0 }
    /// Songs with a run (finished or not).
    var active: Set<Int> { Set(entries.keys) }

    /// A new sitting: stop everything left from the last one.
    func reset(_ tracks: [Track]) {
        cancelAll()
        self.tracks = tracks
    }

    /// The preparation of song i, started if there is none. `background`: the song after the one
    /// playing, at low priority so encoding never competes with playback. Awaiting it raises it.
    @discardableResult
    func task(_ i: Int, background: Bool = false) -> Task<PreparedSong, Error>? {
        guard tracks.indices.contains(i) else { return nil }
        if let e = entries[i] { return e.task }
        let track = tracks[i]
        let priority: TaskPriority = background ? .utility : .userInitiated
        let preparer = self.preparer
        let id = UUID()
        let task = Task(priority: priority) { [weak self] in
            let song = try await preparer.prepare(track, priority: priority) { p in
                Task { @MainActor in self?.reportProgress(i, id, p) }
            }
            self?.markReady(i, id)
            return song
        }
        entries[i] = Entry(id: id, task: task)
        return task
    }

    /// Is `task` still the live run for song i?
    func isCurrent(_ task: Task<PreparedSong, Error>, for i: Int) -> Bool { entries[i]?.task == task }

    /// Moving to song i: keep i and i+1, stop the rest and delete their files.
    func focus(on i: Int) {
        for k in entries.keys where k != i && k != i + 1 {
            entries[k]?.task.cancel()
            entries[k] = nil
        }
        let keep = [i, i + 1].filter { tracks.indices.contains($0) }.map { tracks[$0].id }
        preparer.evict(keeping: Set(keep))
    }

    /// Song i failed: drop its run so a later visit starts afresh.
    func forget(_ i: Int) {
        entries[i]?.task.cancel()
        entries[i] = nil
    }

    func cancelAll(evict: Bool = false) {
        entries.values.forEach { $0.task.cancel() }
        entries = [:]
        if evict { preparer.evict(keeping: []) }
    }

    private func reportProgress(_ i: Int, _ id: UUID, _ p: Double) {
        guard let e = entries[i], e.id == id else { return }
        entries[i]?.progress = max(p, e.progress)       // updates can arrive out of order
    }

    private func markReady(_ i: Int, _ id: UUID) {
        guard entries[i]?.id == id else { return }      // cancelled or replaced meanwhile
        entries[i]?.ready = true
    }
}
