import Darwin
import Foundation

/// Poll on a background queue. The lock serializes cache access and the parser.
final class ScanMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let bytes: off_t
        let seconds: Int
        let nanoseconds: Int
        let changed: Int
        let changeNanos: Int

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            bytes = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
        }
    }

    private struct Plugins: Equatable {
        let session: String
        let laser: Stamp?
        let match: Stamp?
    }

    private struct Signature {
        let plugins: [Plugins]
        let wine: URL
        let stamp: Stamp
        let boundary: Int

        init?(plugins: [Plugins], wine: URL, stamp: Stamp) {
            // A restart can truncate and regrow the same inode between polls.
            // Keep a short in-memory fingerprint, never the log text itself.
            guard let reader = try? FileHandle(forReadingFrom: wine) else { return nil }
            defer { try? reader.close() }
            let count = min(128, stamp.bytes)
            guard count > 0, (try? reader.seek(toOffset: UInt64(stamp.bytes - count))) != nil,
                  let suffix = try? reader.read(upToCount: Int(count)), suffix.count == count else { return nil }
            self.plugins = plugins
            self.wine = wine
            self.stamp = stamp
            boundary = suffix.hashValue
        }

        // Only inspect appended bytes plus a small overlap for split messages.
        // Rotation, truncation, large changes and I/O failures force a fresh parse.
        func matches(_ old: Signature) -> Bool {
            guard plugins == old.plugins, wine == old.wine else { return false }
            if stamp == old.stamp { return boundary == old.boundary }
            let delta = stamp.bytes - old.stamp.bytes
            guard stamp.device == old.stamp.device, stamp.inode == old.stamp.inode,
                  delta > 0, delta <= 256 * 1024, let reader = try? FileHandle(forReadingFrom: wine) else {
                return false
            }
            defer { try? reader.close() }
            let overlap = min(128, old.stamp.bytes)
            let count = Int(delta + overlap)
            do {
                try reader.seek(toOffset: UInt64(old.stamp.bytes - overlap))
                guard let bytes = try reader.read(upToCount: count), bytes.count == count else { return false }
                let prior = bytes.prefix(Int(overlap))
                guard prior.hashValue == old.boundary else { return false }
                let start = prior.lastIndex(of: 10).map { $0 + 1 } ?? 0
                let lines = bytes[start...]
                return lines.range(of: Data("Scan status changed from ".utf8)) == nil &&
                    lines.range(of: Data("SlotUpdateScanPointCount:".utf8)) == nil
            } catch { return false }
        }
    }

    private var cached: (key: Signature, stats: ScanStats)?
    private let parse: (URL) -> ScanStats?

    init(parse: @escaping (URL) -> ScanStats? = ScanStats.recent(base:)) {
        self.parse = parse
    }

    func recent(base: URL, force: Bool = false) -> ScanStats? {
        lock.lock()
        defer { lock.unlock() }
        let before = signature(base)
        if !force, let cached, let before, before.matches(cached.key) {
            self.cached = (before, cached.stats)
            return cached.stats
        }

        cached = nil
        let stats = parse(base)
        // A confirmed pause can have gaps in the marker log. Cache that
        // snapshot for display only. Late plugin writes or status transitions
        // invalidate it, and BackupTrigger still requires a complete scan.
        if let stats, stats.complete || (stats.paused && stats.matchedMarkers >= 0 &&
                                         stats.matchedMarkers < stats.frames),
           let before, let after = signature(base), after.matches(before) {
            cached = (after, stats)
        }
        return stats
    }

    private func signature(_ base: URL) -> Signature? {
        let root = base.resolvingSymlinksInPath()
        let wine = root.appendingPathComponent("Logs/wine.log")
        guard wine.resolvingSymlinksInPath().path == wine.path, let stamp = Stamp(wine) else { return nil }
        var plugins: [Plugins] = []
        for folder in ScanStats.sessions(root: root) {
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            plugins.append(Plugins(session: folder.path,
                                   laser: Stamp(folder.appendingPathComponent("plugin_identify_reconstruct.log")),
                                   match: Stamp(folder.appendingPathComponent("plugin_match.log"))))
        }
        return plugins.isEmpty ? nil : Signature(plugins: plugins, wine: wine, stamp: stamp)
    }
}

extension ScanStats {
    var failureRatio: Double? {
        guard frames > 0, failures >= 0, failures <= frames else { return nil }
        return Double(failures) / Double(frames)
    }

    var identity: String { start + "/" + end }
}

struct BackupTrigger {
    private var latestStart: String?
    private var finished = false

    /// The first completed record on launch or re-enable is a baseline. A scan
    /// already in progress can still finish, even if the final frame time is unchanged.
    mutating func update(_ stats: ScanStats?, enabled: Bool, running: Bool) -> Bool {
        guard enabled && running else {
            self = Self()
            return false
        }
        guard let stats, !stats.start.isEmpty, stats.end >= stats.start else { return false }
        // Fixed-width local log timestamps sort chronologically. Ignore older
        // fallback sessions and late corrections to a previously completed scan.
        if let latestStart {
            guard stats.start >= latestStart else { return false }
            if stats.start == latestStart {
                guard !finished, stats.complete else { return false }
                finished = true
                return true
            }
        }
        let hadBaseline = latestStart != nil
        latestStart = stats.start
        finished = stats.complete
        return hadBaseline && stats.complete
    }
}
