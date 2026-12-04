import Foundation
import os

/// Small diagnostics log: every line goes to the unified log (Xcode console / Console.app) and to a
/// short on-disk history that Settings > Diagnostics shows, so a problem on an Apple TV can be
/// understood afterwards without a Mac attached. Thread-safe; never logs song contents.
enum Diag {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "earproof", category: "app")
    private static let lock = NSLock()
    private static let limit = 400
    nonisolated(unsafe) private static var lines: [String]?

    private static var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("diagnostics.log")
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss.SSS"; return f
    }()

    static func log(_ message: String) { add(message, error: false) }
    static func error(_ message: String) { add(message, error: true) }

    /// Newest last.
    static var recent: [String] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        lines = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static func add(_ message: String, error: Bool) {
        if error { logger.error("\(message, privacy: .public)") } else { logger.info("\(message, privacy: .public)") }
        lock.lock(); defer { lock.unlock() }
        var all = load()
        all.append("\(stamp.string(from: Date())) \(error ? "ERROR " : "")\(message)")
        if all.count > limit { all.removeFirst(all.count - limit) }
        lines = all
        // Rewriting <= 400 short lines at human speed is cheap and keeps the file trimmed.
        try? all.joined(separator: "\n").write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Caller holds the lock.
    private static func load() -> [String] {
        if let lines { return lines }
        let saved = (try? String(contentsOf: fileURL, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        lines = saved
        return saved
    }
}
