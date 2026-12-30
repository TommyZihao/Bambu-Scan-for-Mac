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

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            bytes = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
        }

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            self.init(info)
        }
    }

    private struct Plugins: Equatable {
        let session: String
        let directory: Stamp
        let laser: Stamp?
        let match: Stamp?

        init?(_ folder: URL) {
            var st = stat()
            guard lstat(folder.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
            session = folder.path
            directory = Stamp(st)
            // Only ENOENT means "no plugin yet". A symlink or failed stat must
            // not compare equal to a missing file and permit reuse.
            func inspect(_ name: String, into result: inout Stamp?) -> Bool {
                if lstat(folder.appendingPathComponent(name).path, &st) != 0 { return errno == ENOENT }
                guard st.st_mode & S_IFMT == S_IFREG else { return false }
                result = Stamp(st)
                return true
            }
            var l: Stamp?, m: Stamp?
            guard inspect("plugin_identify_reconstruct.log", into: &l),
                  inspect("plugin_match.log", into: &m) else { return nil }
            laser = l
            match = m
        }
    }

    private struct Signature: Equatable {
        let plugins: [Plugins]
        let wine: URL
        let stamp: Stamp
        let boundary: Int
        let completeLine: Bool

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
            completeLine = suffix.last == 10
        }

        // Only inspect appended bytes plus a small overlap for split messages.
        // Rotation, truncation, large changes and I/O failures force a fresh parse.
        func matches(_ old: Signature, infraredHistory: Bool = false) -> Bool {
            guard plugins == old.plugins, wine == old.wine else { return false }
            // The next append can finish a pause error line whose prefix is
            // longer than the overlap. Never carry a split record across polls.
            guard completeLine && old.completeLine else { return false }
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
                guard lines.range(of: Data("Scan status changed from ".utf8)) == nil,
                      lines.range(of: Data("PauseScanForDeviceDisconnect:".utf8)) == nil,
                      lines.range(of: Data("Wait scan pause timeout".utf8)) == nil,
                      lines.range(of: Data("Async scan pause".utf8)) == nil else { return false }
                if infraredHistory {
                    return lines.range(of: Data("light_source_mode ".utf8)) == nil
                }
                return lines.range(of: Data("SlotUpdateScanPointCount:".utf8)) == nil
            } catch { return false }
        }
    }

    private var cached: (key: Signature, stats: ScanStats)?
    private struct History {
        let key: Signature
        let stats: ScanStats?
        let start, match, checked: Date
    }
    private var history: History?
    private var launch: Date?
    private let parse: (URL) -> ScanStats?

    init(parse: @escaping (URL) -> ScanStats? = ScanStats.recent(base:)) {
        self.parse = parse
    }

    func recent(base: URL, force: Bool = false) -> ScanStats? {
        sample(base: base, force: force, session: nil, infraredStart: nil, infraredMatch: nil).stats
    }

    /// Pass a start only for verified live IR or combined tracking. Historical
    /// blue-light data is for display; disable the blue backup trigger for it.
    func sample(base: URL, force: Bool = false, session: Date?, infraredStart: String?,
                infraredMatch: String?, now: Date = Date()) -> (stats: ScanStats?, historyOnly: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let reset = force || launch != session
        launch = session
        if reset { cached = nil; history = nil }
        let before = signature(base)
        let prior = history
        history = nil
        if let session, let infraredStart, let infraredMatch,
           let start = Self.date(infraredStart), let match = Self.date(infraredMatch),
           session <= start, start <= match, (0..<8).contains(now.timeIntervalSince(match)) {
            // Point totals now describe infrared input. Cache even incomplete
            // historical intervals separately from ordinary pause snapshots.
            cached = nil
            // During a match-only scan a new installation may have no laser
            // history at all. Retry transient read failures after two polls.
            if let prior, prior.start == start, prior.match <= match,
               prior.stats != nil || (0..<6).contains(now.timeIntervalSince(prior.checked)),
               let before, before.matches(prior.key, infraredHistory: true), signature(base) == before {
                history = History(key: before, stats: prior.stats, start: start, match: match, checked: prior.checked)
                return (prior.stats, true)
            }
            let stats = parse(base)
            if let stats {
                guard let end = Self.date(stats.end), end < start else { return (stats, false) }
            }
            if let before, let after = signature(base), after.matches(before, infraredHistory: true) {
                history = History(key: after, stats: stats, start: start, match: match, checked: now)
            }
            return (stats, true)
        }
        if let cached, let before, before.matches(cached.key) {
            self.cached = (before, cached.stats)
            return (cached.stats, false)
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
        return (stats, false)
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.isLenient = false
        return f
    }()

    static func belongsToLaunch(_ text: String, session: Date?, now: Date) -> Bool {
        guard let session, let stamp = date(text) else { return false }
        return session <= stamp && stamp <= now
    }

    private static func date(_ text: String) -> Date? {
        guard text.utf8.count == 23, let date = clock.date(from: text),
              clock.string(from: date) == text else { return nil }
        return date
    }

    private func signature(_ base: URL) -> Signature? {
        let root = base.resolvingSymlinksInPath()
        let wine = root.appendingPathComponent("Logs/wine.log")
        guard wine.resolvingSymlinksInPath().path == wine.path, let stamp = Stamp(wine) else { return nil }
        var plugins: [Plugins] = []
        for folder in ScanStats.sessions(root: root) {
            guard let plugin = Plugins(folder) else { return nil }
            plugins.append(plugin)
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
        let eligible = stats.complete && stats.paused && !stats.interrupted && !stats.pauseFailed
        // Fixed-width local log timestamps sort chronologically. Ignore older
        // fallback sessions and late corrections to a previously completed scan.
        if let latestStart {
            guard stats.start >= latestStart else { return false }
            if stats.start == latestStart {
                guard !finished, eligible else { return false }
                finished = true
                return true
            }
        }
        let hadBaseline = latestStart != nil
        latestStart = stats.start
        finished = eligible || (!hadBaseline && stats.complete)
        return hadBaseline && eligible
    }
}
