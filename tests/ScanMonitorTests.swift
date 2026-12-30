import Foundation

@main enum ScanMonitorTests {
    private static let a = "2030-06-08 12:00:00.100"
    private static let b = "2030-06-08 12:00:00.120"
    private static let c = "2030-06-08 12:00:00.140"
    private static let d = "2030-06-08 12:00:00.160"

    private static func sample(_ start: String, _ end: String, complete: Bool = true,
                               frames: Int = 4, failures: Int = 1) -> ScanStats {
        ScanStats(start: start, end: end, frames: frames, seconds: 1, fps: 3, markerMax: 4,
                  failures: failures, pointPeak: 30, complete: complete, tailFailures: -1, paused: complete)
    }

    private static func testTrigger() {
        let old = sample(a, a)
        let active = sample(b, c, complete: false)
        let finished = sample(b, c)
        let next = sample(d, d)
        var trigger = BackupTrigger()
        func update(_ value: ScanStats?, enabled: Bool = true, running: Bool = true) -> Bool {
            trigger.update(value, enabled: enabled, running: running)
        }
        precondition(!update(nil) && !update(old) && !update(old))
        precondition(!update(active) && !update(nil) && !update(old))
        precondition(update(finished) && !update(finished))
        precondition(!update(active) && !update(finished) && !update(sample(b, d)))
        precondition(update(next) && !update(next))
        precondition(!update(finished) && !update(next))
        precondition(!update(old, enabled: false) && !update(finished) && update(next))
        precondition(!update(old, running: false) && !update(next))
        precondition(!update(next, enabled: false) && !update(active) && update(finished))
        precondition(!update(next, running: false) && !update(nil) && !update(old))
        precondition(update(finished) && update(next))
        print("PASS backup baseline, completion edge, repeated polls, old logs, restarts and consecutive scans")
    }

    private static func testRatios() {
        precondition(sample(a, b).identity == a + "/" + b)
        precondition(sample(a, b).failureRatio == 0.25)
        precondition(sample(a, b, failures: 0).failureRatio == 0)
        precondition(sample(a, b, failures: 4).failureRatio == 1)
        for (frames, failures) in [(0, 0), (-1, 0), (4, -1), (4, 5)] {
            precondition(sample(a, b, frames: frames, failures: failures).failureRatio == nil)
        }
        print("PASS stable segment identity and validated failure ratios")
    }

    private static func testCache() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let sessions = base.appendingPathComponent("WinePrefix/drive_c/users")
            .appendingPathComponent(NSUserName()).appendingPathComponent("AppData/Local/BambuScan/Log")
        let folder = sessions.appendingPathComponent("20300608_120000")
        let laser = folder.appendingPathComponent("plugin_identify_reconstruct.log")
        let match = folder.appendingPathComponent("plugin_match.log")
        let wine = base.appendingPathComponent("Logs/wine.log")
        var parses = 0
        let monitor = ScanMonitor { url in
            parses += 1
            return ScanStats.recent(base: url)
        }
        func read(_ force: Bool = false) -> ScanStats? { monitor.recent(base: base, force: force) }
        func put(_ value: String, _ url: URL, _ time: TimeInterval = 1_000_000) throws {
            try Data(value.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
        }
        func append(_ text: String) throws {
            let file = try FileHandle(forWritingTo: wine)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: Data(text.utf8))
        }
        func point(_ value: Int) -> String {
            "[" + b + "] [SlotUpdateScanPointCount:1704] count=" + String(value) + "\n"
        }
        let stop = "[" + d + "] Scan status changed from 7 to 8\n"
        let frame1 = "[" + a + "] laser3d num(src) = 10, frame id = 1\n"
        let frame2 = "[" + b + "] laser3d num(src) = 10, frame id = 2\n"
        let mark1 = "[" + a + "] mark_stitch num = 2, frame id = 1\n"
        let mark2 = "[" + b + "] mark_stitch num = 3, frame id = 2\n"
        precondition(read() == nil)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: wine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try put(frame1, laser)
        try put(mark1, match)
        try put(point(12), wine)
        precondition(read()?.complete == false)
        try put(point(12) + stop, wine)
        precondition(read()?.complete == true && read()?.pointPeak == 12)
        let initial = parses
        for _ in 0..<3 {
            try append("device heartbeat\n")
            precondition(read()?.pointPeak == 12 && parses == initial)
        }
        precondition(read(true)?.pointPeak == 12 && parses == initial + 1)
        try append(point(24))
        precondition(read()?.pointPeak == 24 && parses == initial + 2)
        try append("[" + d + "] Scan status ch")
        precondition(read()?.complete == true)
        try append("anged from 8 to 7\n")
        precondition(read()?.complete == false)
        try put(point(24) + stop, wine)
        precondition(read()?.complete == true)
        try put(point(36), wine)
        precondition(read()?.pointPeak == 36 && read()?.complete == false)
        try put(point(42) + stop, wine)
        precondition(read()?.complete == true && read()?.pointPeak == 42)
        try Data((point(51) + stop).utf8).write(to: wine, options: .atomic)
        precondition(read()?.pointPeak == 51)
        try put(String(repeating: "restarted\n", count: 64), wine)
        precondition(read()?.complete == false)
        try put(point(51) + stop, wine)
        precondition(read()?.complete == true)
        try fm.removeItem(at: wine)
        precondition(read()?.complete == false)
        try put(point(42) + stop, wine)
        precondition(read()?.complete == true && read()?.pointPeak == 42)
        print("PASS device-only append, forced refresh, late points, split status, rotation and truncation")

        var pauseTrigger = BackupTrigger()
        func triggered(_ sample: ScanStats?) -> Bool {
            pauseTrigger.update(sample, enabled: true, running: true)
        }
        precondition(!triggered(sample("2029", "2029")))
        let later = "2030-06-08 12:00:00.200"
        let timeout = "[\(later)] Wait scan pause timeout\n"
        let failure = "[\(later)] Async scan pause finished: error_code=2, scan_status=8, online=true\n"
        try append(timeout)
        precondition(read()?.pauseFailed == true && !triggered(read()))
        try put(point(42) + stop, wine)
        precondition(read()?.complete == true)
        try append(failure)
        precondition(read()?.pauseFailed == true && !triggered(read()))
        try put(point(42) + stop, wine)
        precondition(read()?.complete == true)
        // The marker lies outside the 128-byte overlap when the last LF arrives.
        try append(String(failure.dropLast()) + String(repeating: " ", count: 160))
        precondition(read()?.paused == false && !triggered(read()))
        try append("\n")
        precondition(read()?.pauseFailed == true && !triggered(read()))
        try put(point(42) + stop, wine)
        precondition(read()?.complete == true)
        try append("[\(later)] Scan status changed from 8 to 7\n" +
                   "[2030-06-08 12:00:00.250] Scan status changed from 7 to 8\n")
        precondition(read()?.complete == false && read()?.paused == false && !triggered(read()))
        try put(point(42) + stop + "[\(later)] Scan status changed from 8 to 0\n", wine)
        precondition(read()?.complete == true && read()?.paused == false && !triggered(read()))
        try put(point(42) + stop, wine)
        precondition(read()?.complete == true && triggered(read()) && !triggered(read()))
        print("PASS late pause errors, timeouts, split callbacks, empty resume and historical backup veto")

        try put(frame1 + frame2, laser) // Same mtime, changed size.
        precondition(read()?.frames == 2 && read()?.complete == false)
        let pausedCount = parses
        var trigger = BackupTrigger()
        precondition(!trigger.update(sample("2029", "2029"), enabled: true, running: true))
        for _ in 0..<3 {
            try append("device heartbeat\n")
            let partial = read()
            precondition(partial?.paused == true && partial?.matchedMarkers == 1)
            precondition(partial?.failureRatio == nil && partial?.coverageAdvice != nil)
            precondition(!trigger.update(partial, enabled: true, running: true))
            precondition(parses == pausedCount)
        }
        try append("[" + d + "] Scan status changed from 8 to 7\n")
        precondition(read()?.paused == false && parses == pausedCount + 1)
        precondition(read()?.paused == false && parses == pausedCount + 2)
        try put(point(42) + stop, wine)
        precondition(read()?.paused == true && read()?.complete == false)
        try put(mark1 + mark2, match)
        precondition(read()?.complete == true && read()?.markerMax == 3)
        precondition(trigger.update(read(), enabled: true, running: true))
        precondition(!trigger.update(read(), enabled: true, running: true))
        print("PASS paused marker gaps, late results, resume and unchanged backup requirements")
        try put(mark1 + mark2.replacingOccurrences(of: "= 3,", with: "= 7,"), match, 1_000_002)
        precondition(read()?.markerMax == 7)
        try put(frame1 + frame2.replacingOccurrences(of: b, with: c), laser, 1_000_004)
        precondition(read()?.end == c && read()?.complete == true)
        try put(mark1, match, 1_000_002)
        precondition(read()?.complete == false)
        try put(mark1 + mark2, match)
        precondition(read()?.complete == true)
        print("PASS independent size and modification time changes in both plugin files")

        let newer = sessions.appendingPathComponent("20300608_120001")
        try fm.createDirectory(at: newer, withIntermediateDirectories: true)
        precondition(read()?.frames == 2)
        try put("plugin started\n", newer.appendingPathComponent(laser.lastPathComponent))
        try put("plugin started\n", newer.appendingPathComponent(match.lastPathComponent))
        precondition(read()?.frames == 2 && read()?.markerMax == 3)
        try put(mark1 + mark2.replacingOccurrences(of: "= 3,", with: "= 8,"), match, 1_000_007)
        precondition(read()?.markerMax == 8)
        try put(frame1, newer.appendingPathComponent(laser.lastPathComponent))
        precondition(read()?.frames == 1 && read()?.complete == false)
        try put(mark1, newer.appendingPathComponent(match.lastPathComponent))
        precondition(read()?.frames == 1 && read()?.complete == true)
        try fm.removeItem(at: newer)
        precondition(read()?.frames == 2)
        try fm.removeItem(at: match)
        precondition(read()?.complete == false)
        try fm.removeItem(at: laser)
        precondition(read() == nil)
        print("PASS empty, newer, incomplete, removed and fallback sessions")
    }

    private static func testInfraredHistory() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logs = base.appendingPathComponent("Logs")
        let sessions = base.appendingPathComponent("WinePrefix/drive_c/users")
            .appendingPathComponent(NSUserName()).appendingPathComponent("AppData/Local/BambuScan/Log")
        let folder = sessions.appendingPathComponent("20300608_120000")
        let laser = folder.appendingPathComponent("plugin_identify_reconstruct.log")
        let marker = folder.appendingPathComponent("plugin_match.log")
        let speckle = folder.appendingPathComponent("plugin_match_speckle.log")
        let wine = logs.appendingPathComponent("wine.log")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("header\n".utf8).write(to: wine)
        try Data("marker\n".utf8).write(to: marker)
        try Data("first\n".utf8).write(to: speckle)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let now = clock.date(from: d)!
        let launch = now.addingTimeInterval(-2)
        var parses = 0
        var value = sample(a, b, complete: false)
        let monitor = ScanMonitor { _ in parses += 1; return value }
        func poll(_ reparse: Bool, start: String? = c, last: String? = d, force: Bool = false,
                  launchOffset: Double = 0, nowOffset: Double = 0, history: Bool = true,
                  line: UInt = #line) -> ScanStats? {
            let count = parses
            let result = monitor.sample(base: base, force: force, session: launch.addingTimeInterval(launchOffset),
                                        infraredStart: start, infraredMatch: last,
                                        now: now.addingTimeInterval(nowOffset))
            precondition(parses == count + (reparse ? 1 : 0), "Unexpected parse count", line: line)
            precondition(result.historyOnly == history && result.stats?.identity == value.identity,
                         "Incorrect display-only flag or interval", line: line)
            return result.stats
        }
        func append(_ text: String, to file: URL) throws {
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            try writer.seekToEnd()
            try writer.write(contentsOf: Data(text.utf8))
        }
        let point = "[" + d + "] [SlotUpdateScanPointCount:1704] count=28\n"
        precondition(ScanMonitor.belongsToLaunch(c, session: launch, now: now))
        precondition(!ScanMonitor.belongsToLaunch(c, session: now, now: now))
        precondition(!ScanMonitor.belongsToLaunch(d, session: launch, now: launch))
        precondition(!ScanMonitor.belongsToLaunch(d, session: nil, now: now))
        precondition(!ScanMonitor.belongsToLaunch("invalid", session: launch, now: now))
        var reads = 0
        let blank = ScanMonitor { _ in reads += 1; return nil }
        func noFrames(_ elapsed: Double, start: String? = c) {
            let snapshot = blank.sample(base: base, session: launch, infraredStart: start,
                                        infraredMatch: d, now: now.addingTimeInterval(elapsed))
            precondition(snapshot.stats == nil && snapshot.historyOnly == (start != nil))
        }
        noFrames(0)
        try append(point, to: wine)
        noFrames(3)
        precondition(reads == 1)
        noFrames(6)
        precondition(reads == 2)
        try append("new laser data\n", to: marker)
        noFrames(7)
        noFrames(7, start: nil)
        precondition(reads == 4)
        print("PASS session boundaries, bounded retry of empty laser history and live data invalidation")
        _ = poll(true, last: c)
        for _ in 0..<42 {
            try append(point, to: wine)
            try append("more matches\n", to: speckle)
            _ = poll(false)
        }
        precondition(parses == 1)
        _ = poll(true, force: true)
        _ = poll(true, start: nil, history: false) // Pause or mode exit.
        _ = poll(true)
        _ = poll(true, launchOffset: 1)
        _ = poll(true)
        _ = poll(true, last: c) // Match timestamp went backwards.
        _ = poll(true, start: d)
        _ = poll(true, last: nil, history: false)
        _ = poll(true, last: b, history: false)
        _ = poll(true, last: "unverified", history: false)
        _ = poll(true, nowOffset: -0.01, history: false)
        _ = poll(true, nowOffset: 8, history: false)
        _ = poll(true, launchOffset: 2, history: false)
        _ = poll(true)
        value = sample(a, c)
        _ = poll(true, force: true, history: false) // A simultaneous blue result is not history.
        _ = poll(true, history: false)
        value = sample(a, b)
        _ = poll(true)
        _ = poll(false)
        for update in ["Scan status changed from 7 to 8\n", "light_source_mode 1\n",
                       "Async scan pause finished\n", "Wait scan pause timeout\n", "Scan status ch", "anged from 8 to 7\n",
                       String(repeating: "x", count: 256 << 10) + "\n"] {
            try append(update, to: wine)
            _ = poll(true)
        }
        try Data("truncated\n".utf8).write(to: wine)
        _ = poll(true)
        try Data("rotated\n".utf8).write(to: wine, options: .atomic)
        _ = poll(true)
        try Data("restarted with new header\n".utf8).write(to: wine)
        _ = poll(true) // Same inode, larger size, different boundary.
        try Data("change\n".utf8).write(to: marker, options: .atomic)
        _ = poll(true)
        try Data("frame\n".utf8).write(to: laser)
        _ = poll(true)
        try append("next\n", to: laser)
        _ = poll(true)
        try fm.removeItem(at: laser)
        _ = poll(true)
        try fm.createSymbolicLink(at: laser, withDestinationURL: marker)
        _ = poll(true)
        _ = poll(true)
        try fm.removeItem(at: laser)
        let next = sessions.appendingPathComponent("20300608_120001")
        _ = poll(true)
        try fm.createDirectory(at: next, withIntermediateDirectories: false)
        _ = poll(true)
        try fm.removeItem(at: next)
        _ = poll(true)

        var trigger = BackupTrigger()
        precondition(!trigger.update(sample("2029", "2029"), enabled: true, running: true))
        let result = monitor.sample(base: base, session: launch, infraredStart: c, infraredMatch: d, now: now)
        precondition(result.historyOnly && result.stats?.complete == true)
        precondition(!trigger.update(result.stats, enabled: !result.historyOnly, running: true))
        let resumed = poll(true, start: nil, history: false)
        precondition(!trigger.update(resumed, enabled: true, running: true))
        precondition(trigger.update(sample(c, d), enabled: true, running: true))
        print("PASS infrared display-only blue history, 42 point updates without reparse, invalidation and backup baseline")
    }

    static func main() throws {
        testTrigger()
        testRatios()
        try testCache()
        try testInfraredHistory()
    }
}
