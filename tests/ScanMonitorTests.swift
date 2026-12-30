import Foundation

@main enum ScanMonitorTests {
    private static let a = "2030-06-08 12:00:00.100"
    private static let b = "2030-06-08 12:00:00.120"
    private static let c = "2030-06-08 12:00:00.140"
    private static let d = "2030-06-08 12:00:00.160"

    private static func sample(_ start: String, _ end: String, complete: Bool = true,
                               frames: Int = 4, failures: Int = 1) -> ScanStats {
        ScanStats(start: start, end: end, frames: frames, seconds: 1, fps: 3, markerMax: 4,
                  failures: failures, pointPeak: 30, complete: complete, tailFailures: -1)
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

    static func main() throws {
        testTrigger()
        testRatios()
        try testCache()
    }
}
