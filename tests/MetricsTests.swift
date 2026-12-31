// Offline tests. Run from the checkout with
// swiftc -swift-version 5 src/Metrics.swift tests/MetricsTests.swift -o "$TMPDIR/metrics-tests"
// "$TMPDIR/metrics-tests"
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String,
                   line: Int = #line) throws {
    if !condition() { throw Failure(description: "line \(line): \(message)") }
}

private let a = "2028-02-29 10:00:01.000"
private let b = "2028-02-29 10:00:01.050"
private let c = "2028-02-29 10:00:01.100"
private let stop = "2028-02-29 10:00:02.150"

private func frame(_ time: String, _ id: Int) -> String {
    "[2027] [\(time)] [info] laser3d num(src) = 200, frame id = \(id)\r\n"
}

private func marker(_ time: String, _ id: Int, _ count: Int) -> String {
    "[40] [\(time)] [info] mark_stitch num = \(count), frame id = \(id)\n"
}

private func miss(_ time: String) -> String {
    "[40] [\(time)] [error] mark match fail, code = -3, description = example\n"
}

private func point(_ time: String, _ count: Int) -> String {
    "prefix [\(time)] [SubWinScanInfoPanel.cpp:SlotUpdateScanPointCount:1704] [ScanPointCount] source=panel count=\(count)\n"
}

private func pause(_ time: String) -> String {
    "[\(time)] [WorkScan.cpp:SetScanStatus:1571] Scan status changed from 7 to 8\n"
}

private func status(_ time: String, _ change: String) -> String {
    "[\(time)] [info] [101] [WorkScan.cpp:SetScanStatus:1571] Scan status changed from \(change)\r\n"
}

private struct Fixture {
    let base: URL
    private let logs: URL
    let laser: URL
    let matches: URL
    let wine: URL

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("S1 metrics test \(UUID().uuidString)")
        logs = base.appendingPathComponent("WinePrefix/drive_c/users")
            .appendingPathComponent(NSUserName()).appendingPathComponent("AppData/Local/BambuScan/Log")
        let session = logs.appendingPathComponent("20280229_100000")
        laser = session.appendingPathComponent("plugin_identify_reconstruct.log")
        matches = session.appendingPathComponent("plugin_match.log")
        wine = base.appendingPathComponent("Logs/wine.log")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wine.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func write(_ text: String, to path: URL) throws {
        try Data(text.utf8).write(to: path)
    }

    func otherSession(_ name: String, _ text: String) throws {
        let dir = logs.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try write(text, to: dir.appendingPathComponent(laser.lastPathComponent))
    }

    func stats() throws -> ScanStats {
        guard let sample = ScanStats.recent(base: base) else {
            throw Failure(description: "a laser segment was expected")
        }
        return sample
    }
}

@main
private enum MetricsTests {
    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("MetricsTests failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func test(_ name: String, _ body: (Fixture) throws -> Void) throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        try body(f)
        print("PASS \(name)")
    }

    private static func run() throws {
        try test("low marker warnings require repeated distinct observations") { f in
            try f.write(frame(a, 1) + frame(b, 2) + frame(c, 3), to: f.laser)
            try f.write(point(c, 120), to: f.wine)
            let limited = marker(a, 1, 2) + marker(b, 2, 1)
            try f.write(limited + marker(b, 2, 1), to: f.matches)
            let partial = try f.stats()
            try check(partial.trackingWarning == nil, "duplicate or missing marker treated as low")
            try f.write(limited + marker(c, 3, 2), to: f.matches)
            let low = try f.stats()
            try check(low.trackingWarning?.contains("至少 3 个") == true && low.zeroMarkers == 0,
                      "repeated low observations not distinguished from zero")
            try f.write(limited + marker(c, 3, 3), to: f.matches)
            let enough = try f.stats()
            try check(enough.trackingWarning == nil, "three visible markers treated as low")
        }
        try test("existing initializer has no assumed marker or pause data") { _ in
            let old = ScanStats(start: a, end: b, frames: 2, seconds: 0.05, fps: 20, markerMax: 1,
                                failures: -1, pointPeak: 8, complete: false, tailFailures: -1)
            try check(old.matchedMarkers == -1 && old.zeroMarkers == -1 && old.observedFailures == -1,
                      "missing diagnostic fields were treated as observations")
            try check(!old.paused && !old.pauseFailed && old.coverageAdvice == nil, "old initializer implied a current pause")
        }
        try test("empty folder, non-laser data and incomplete input") { f in
            try check(ScanStats.recent(base: f.base) == nil, "empty folder became a scan")
            try f.write("[\(a)] laser3d num(filter) = 2, frame id = 12\n" +
                        "[\(b)] frame rate = 60\n" + frame(c, 1).trimmingCharacters(in: .newlines), to: f.laser)
            try check(ScanStats.recent(base: f.base) == nil, "partial or unrelated row counted")
        }
        try test("timestamps, skipped IDs, matching window and delayed point updates") { f in
            try f.write(frame(a, 7) + frame(b, 8) + frame(c, 10), to: f.laser)
            try f.write(marker(a, 7, 2) + miss(a) + marker(b, 8, 6) + marker(b, 9, 90) +
                        marker(c, 10, 5) + marker(stop, 10, 40) + miss(stop), to: f.matches)
            try f.write(point("2028-02-29 10:00:00.200", 700) + point(b, 20) +
                        point("2028-02-29 10:00:01.500", 60) + pause(stop) +
                        point("2028-02-29 10:00:03.000", 900), to: f.wine)
            let s = try f.stats()
            try check(s.start == a && s.end == c && s.frames == 3, "wrong sequence")
            try check(abs(s.seconds - 0.1) < 0.0001 && abs(s.fps - 20) < 0.0001, "invented a skipped frame")
            try check(s.markerMax == 6 && s.failures == 1 && s.pointPeak == 60 && s.complete, "wrong join")
            try check(s.paused && s.matchedMarkers == 3 && s.zeroMarkers == 0 && s.observedFailures == 1,
                      "unrelated rows counted as diagnostics")
            try check(s.coverageAdvice == nil, "fully aligned markers triggered an incomplete warning")
        }
        try test("failed marker tracking still has reconstruction frames") { f in
            try f.write(frame(a, 1) + frame(b, 2), to: f.laser)
            try f.write(marker(a, 1, 0) + miss(a) + marker(b, 2, 1) + miss(b), to: f.matches)
            try f.write(point("2028-02-29 10:00:00.300", 0) + pause(stop), to: f.wine)
            let s = try f.stats()
            try check(s.complete && s.frames == 2 && s.failures == 2 && s.markerMax == 1 && s.pointPeak == 0,
                      "zero points must be distinguishable from missing point data")
            try check(s.matchedMarkers == 2 && s.zeroMarkers == 1 && s.observedFailures == 2,
                      "zero marker rows were treated as missing")
        }
        try test("three missing initial markers retain partial observations at pause") { f in
            try f.write(frame(a, 1) + frame(a, 2) + frame(b, 3) + frame(b, 4) + frame(c, 5), to: f.laser)
            try f.write(marker(b, 4, 6) + marker(c, 5, 2), to: f.matches)
            try f.write(pause(stop), to: f.wine)
            let s = try f.stats()
            try check(s.paused && !s.complete && s.frames == 5, "pause and alignment were conflated")
            try check(s.matchedMarkers == 2 && s.zeroMarkers == 0 && s.observedFailures == 0,
                      "partial marker coverage was discarded")
            try check(s.failures == -1 && s.tailFailures == -1 && s.advice == nil, "partial data implied success")
            try check(s.coverageAdvice == "已暂停，2/5 帧能核对标记点。请手动备份并保存项目。", "missing pause advice")
            try f.write(point(b, 3), to: f.wine)
            let active = try f.stats()
            try check(!active.paused && active.coverageAdvice == nil, "partial active scan triggered a warning")
        }
        try test("missing tracking and failure-only evidence stay distinct") { f in
            try f.write(frame(a, 4) + frame(b, 5), to: f.laser)
            try f.write(pause(stop), to: f.wine)
            let absent = try f.stats()
            try check(absent.paused && !absent.complete && absent.matchedMarkers == -1 &&
                      absent.zeroMarkers == -1 && absent.observedFailures == -1, "missing file yielded zero")
            try check(absent.coverageAdvice?.contains("缺少") == true, "missing records need separate advice")
            try f.write(miss(stop) + marker(stop, 4, 0), to: f.matches)
            let outside = try f.stats()
            try check(outside.matchedMarkers == -1 && outside.zeroMarkers == -1 && outside.observedFailures == -1,
                      "outside evidence contaminated a scan")
            try f.write(miss(b) + miss(c), to: f.matches)
            let errors = try f.stats()
            try check(errors.matchedMarkers == 0 && errors.zeroMarkers == 0 && errors.observedFailures == 2 &&
                      errors.failures == -1 && !errors.complete, "failure lines became verified frame results")
        }
        try test("all repeated marker IDs are excluded from coverage and zero totals") { f in
            try f.write(frame(a, 1) + frame(b, 2) + frame(c, 3), to: f.laser)
            try f.write(marker(a, 1, 0) + marker(a, 1, 9) + marker(b, 2, 0) +
                        String(repeating: marker(c, 3, 0), count: 3) + miss(c), to: f.matches)
            try f.write(pause(stop), to: f.wine)
            let s = try f.stats()
            try check(s.matchedMarkers == 1 && s.zeroMarkers == 1 && s.observedFailures == 1,
                      "duplicate marker ID was counted")
            try check(s.markerMax == 9 && s.failures == -1 && !s.complete && s.paused,
                      "historical peak or strict alignment changed")
        }
        try test("a pause requires both laser and status window coverage") { f in
            func sparseTail(_ url: URL, capMiB: UInt64, _ rows: String) throws {
                try f.write("", to: url)
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                try file.seek(toOffset: capMiB << 20)
                try file.write(contentsOf: Data(("\n" + rows).utf8))
            }
            let frames = frame(a, 1) + frame(b, 2)
            try f.write(marker(a, 1, 4), to: f.matches)
            try f.write(pause(stop), to: f.wine)
            try sparseTail(f.laser, capMiB: 24, frames)
            let cutLaser = try f.stats()
            try check(!cutLaser.paused && cutLaser.coverageAdvice == nil, "truncated laser window gave pause advice")
            try f.write(frames, to: f.laser)
            try sparseTail(f.wine, capMiB: 12, pause(stop))
            let cutStatus = try f.stats()
            try check(!cutStatus.paused && cutStatus.coverageAdvice == nil, "truncated status window gave pause advice")
            try f.write(pause(stop), to: f.wine)
            try sparseTail(f.matches, capMiB: 32, marker(a, 1, 0) + miss(b))
            let cutMatches = try f.stats()
            try check(cutMatches.paused && !cutMatches.complete && cutMatches.failures == -1,
                      "partial tracking file determined pause or verified outcomes")
            try check(cutMatches.matchedMarkers == 1 && cutMatches.zeroMarkers == 1 &&
                      cutMatches.observedFailures == 1, "visible observations were discarded")
        }
        try test("live update, duplicate laser row, missing companion files") { f in
            try f.write(frame(a, 4) + frame(a, 4) + frame(b, 5).trimmingCharacters(in: .newlines), to: f.laser)
            let s = try f.stats()
            try check(s.frames == 1 && s.seconds == -1 && s.fps == -1, "incomplete last frame")
            try check(s.markerMax == -1 && s.failures == -1 && s.pointPeak == -1 && !s.complete, "false success")
            try f.write(frame(a, 4) + frame(a, 4) + frame(b, 5), to: f.laser)
            try f.write(marker(a, 4, 2) + marker(b, 5, 3), to: f.matches)
            try f.write(point(a, 4) + "[\(stop)] Scan status changed from 7 to 7\n", to: f.wine)
            let updated = try f.stats()
            try check(updated.frames == 2 && updated.failures == 0 && !updated.complete, "false stop while running")
        }
        try test("missing and duplicate match IDs cannot cancel each other") { f in
            try f.write(frame(a, 2) + frame(b, 3), to: f.laser)
            try f.write(marker(a, 2, 5) + marker(a, 2, 5), to: f.matches)
            try f.write(pause(stop), to: f.wine)
            let s = try f.stats()
            try check(!s.complete && s.failures == -1, "match counters concealed a missing ID")
            try f.write(marker(a, 2, 5) + marker(b, 3, 1) + miss(b) + miss(b) + miss(b), to: f.matches)
            let irregular = try f.stats()
            try check(!irregular.complete && irregular.failures == -1, "more failures than frames")
            try check(irregular.matchedMarkers == 2 && irregular.observedFailures == 3 &&
                      irregular.coverageAdvice == nil, "excess failure lines implied missing marker rows")
        }
        try test("frame sequence reset, inactivity gap and session fallback") { f in
            try f.write(frame(a, 55) + frame(b, 0) + frame(c, 1), to: f.laser)
            try f.otherSession("20280301_000000", "")
            try f.otherSession("99999999_manual", frame(stop, 1))
            let s = try f.stats()
            try check(s.start == b && s.frames == 2, "old frame carried over")
            try f.write(frame(a, 55) + frame(b, 56) + frame(stop, 57), to: f.laser)
            let newest = try f.stats()
            try check(newest.frames == 1 && newest.start == stop, "a gap over one second must split the scan")
            try f.otherSession("20280301_000000", frame("2028-03-01 00:00:00.020", 3))
            let other = try f.stats()
            try check(other.start.hasPrefix("2028-03-01"), "older session took priority")
        }
        try test("workers log neighboring frame IDs in reverse order") { f in
            try f.write(frame(a, 10) + frame(b, 12) + frame(b, 11) + frame(c, 13), to: f.laser)
            try f.write(marker(a, 10, 1) + marker(b, 12, 3) + marker(b, 11, 6) + miss(b) + marker(c, 13, 4), to: f.matches)
            try f.write(point(c, 50) + pause(stop), to: f.wine)
            let s = try f.stats()
            try check(s.complete && s.frames == 4 && s.failures == 1 && s.markerMax == 6, "worker reorder split a scan")
            try check(abs(s.fps - 30) < 0.0001 && s.pointPeak == 50, "wrong rate or peak")
        }
        try test("rapid pause and resume separate sequential frame IDs") { f in
            try f.write(frame(a, 7) + frame(c, 8), to: f.laser)
            try f.write(marker(a, 7, 20) + miss(a) + marker(c, 8, 6), to: f.matches)
            let first = point(a, 80) + pause("2028-02-29 10:00:01.020")
            let second = status(b, "8 to 7") + point(c, 10) + status(stop, "7 to 8")
            try f.write(first + second, to: f.wine)
            let s = try f.stats()
            try check(s.start == c && s.frames == 1 && s.complete, "two scans were merged")
            try check(s.markerMax == 6 && s.pointPeak == 10 && s.failures == 0, "prior scan contaminated totals")
            try check(s.paused && s.matchedMarkers == 1 && s.observedFailures == 0, "prior scan diagnostics carried over")
            try f.write(first + second + status("2028-02-29 10:00:02.200", "8 to 7"), to: f.wine)
            let resumed = try f.stats()
            try check(!resumed.complete && !resumed.paused, "resumed scan retained a stale pause")
            let emptyRun = status("2028-02-29 10:00:02.200", "8 to 7") +
                pause("2028-02-29 10:00:02.250")
            try f.write(first + second + emptyRun, to: f.wine)
            let empty = try f.stats()
            try check(!empty.complete && !empty.paused && !empty.pauseFailed,
                      "a rapid second pause with no frames re-completed old data")
            try f.write(first + second + "[\(a)] Wait scan pause timeout\n", to: f.wine)
            let late = try f.stats()
            try check(late.complete && late.paused && !late.pauseFailed, "late callback from the prior scan")
        }
        try test("backup window requires a current and still paused segment") { f in
            try f.write(frame(a, 1) + frame(b, 2), to: f.laser)
            try f.write(marker(a, 1, 3) + marker(b, 2, 4), to: f.matches)
            let paused = status(stop, "7 to 8")
            try f.write(paused + "device heartbeat\n", to: f.wine)
            let stats = try f.stats()
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            let first = formatter.date(from: a)!
            let stopped = formatter.date(from: stop)!
            let since = first.addingTimeInterval(-60)
            let now = stopped.addingTimeInterval(5)
            let expected = first...stopped.addingTimeInterval(15)
            let window = stats.backupWindow(base: f.base, since: since, now: now)
            try check(window == expected, "wrong project modification interval")
            try check(stats.backupWindow(base: f.base, since: first, now: stopped.addingTimeInterval(90)) == expected,
                      "exact time limits excluded")
            try check(stats.backupWindow(base: f.base, since: first.addingTimeInterval(0.1), now: now) == nil,
                      "previous launch was accepted")
            try check(stats.backupWindow(base: f.base, since: since, now: stopped.addingTimeInterval(90.01)) == nil,
                      "stale pause was accepted")
            try check(stats.backupWindow(base: f.base, since: since, now: stopped.addingTimeInterval(-0.5)) == nil,
                      "future pause was accepted")
            let later = "2028-02-29 10:00:02.250"
            let callback = "[SubWinTools.cpp:SlotPauseScanTaskFinished:4143] Async scan pause finished:"
            let failed = "[\(later)] \(callback) error_code=1, scan_status=8, online=true, home_blocked=false\r\n"
            let timeout = "[\(later)] [WorkScan.cpp:PauseScan:100] Wait scan pause timeout\n"
            for text in [paused + failed, paused + timeout, timeout,
                         paused + failed.replacingOccurrences(of: "error_code=1", with: "error_code=-2"),
                         timeout.replacingOccurrences(of: later, with: c) + paused,
                         paused + timeout.replacingOccurrences(of: later, with: "2028-02-29 10:00:21.000")] {
                try f.write(text, to: f.wine)
                let problem = try f.stats()
                try check(problem.pauseFailed && !problem.paused && !problem.complete && !problem.interrupted,
                          "pause error or timeout accepted as success")
                try check(problem.coverageAdvice != nil &&
                          problem.backupWindow(base: f.base, since: since, now: now) == nil,
                          "failed pause published a backup window")
                try check(stats.backupWindow(base: f.base, since: since, now: now) == nil,
                          "stale cached pause ignored a delayed error")
            }
            let started = "[\(a)] \(callback) error_code=0, scan_status=7, online=true, home_blocked=false\n"
            let confirmed = failed.replacingOccurrences(of: "error_code=1", with: "error_code=0")
            for text in [started + paused + confirmed, paused + timeout.replacingOccurrences(of: later, with: "2028-02-29 09:59:59.900"),
                         paused + confirmed.replacingOccurrences(of: "error_code=0", with: "other_error_code=1")] {
                try f.write(text, to: f.wine)
                let normal = try f.stats()
                try check(!normal.pauseFailed && normal.complete && normal.paused &&
                          normal.backupWindow(base: f.base, since: since, now: now) == expected,
                          "unrelated error, start or successful callback blocked a normal pause")
            }
            let offline = "[\(later)] [SubWinTools.cpp:SlotPauseScanTaskFinished:4143] Async scan pause finished: error_code=0, scan_status=8, online=false, home_blocked=false\n"
            let disconnect = "[\(c)] [SubWinTools.cpp:PauseScanForDeviceDisconnect:3409] disconnect\n"
            for text in [paused + offline, disconnect + paused, disconnect + paused + offline] {
                try f.write(text, to:f.wine)
                let interrupted = try f.stats()
                try check(interrupted.interrupted && !interrupted.complete && interrupted.coverageAdvice != nil, "offline pause misclassified")
                try check(stats.backupWindow(base:f.base,since:since,now:now) == nil, "late disconnect allowed a backup")
            }
            let delayed = status("2028-02-29 10:00:12.150", "7 to 8")
            try f.write(delayed + offline.replacingOccurrences(of:later,with:"2028-02-29 10:00:12.500"), to:f.wine)
            let lost = try f.stats()
            try check(lost.paused && lost.interrupted && !lost.complete, "delayed disconnect was missed")
            try f.write(delayed, to:f.wine)
            let unknown = try f.stats()
            try check(!unknown.paused && !unknown.complete, "unconfirmed long gap relaxed pause rules")
            try f.write(paused + "[\(later)] [SubWinTools.cpp:PauseScanForDeviceDisconnect:3418] no disconnect pause needed for scan_status=8\n", to:f.wine)
            let noAction = try f.stats()
            try check(noAction.complete && !noAction.interrupted, "idle device event marked as interruption")
            try f.write(offline.replacingOccurrences(of:later,with:"2028-02-29 09:59:59.000") + paused, to:f.wine)
            let laterScan = try f.stats()
            try check(!laterScan.interrupted && laterScan.complete, "previous disconnect carried into a new scan")
            try check(stats.backupWindow(base:f.base,since:since,now:now) == expected, "old callback blocked new backup")
            try f.write(paused + status(later, "8 to 0"), to: f.wine)
            let historical = try f.stats()
            try check(historical.complete, "exit erased a finished scan")
            try check(!historical.paused && historical.coverageAdvice == nil, "exit left a current pause")
            try check(historical.backupWindow(base: f.base, since: since, now: now) == nil,
                      "exited project was backed up")
            try f.write(paused + status(later, "8 to 0") +
                        timeout.replacingOccurrences(of: later, with: "2028-02-29 10:00:04.000"), to: f.wine)
            let exited = try f.stats()
            try check(exited.complete && !exited.paused && !exited.pauseFailed,
                      "an unrelated timeout after project exit erased prior history")
            try f.write(paused + failed + status("2028-02-29 10:00:04.000", "8 to 0"), to: f.wine)
            let exitedFailure = try f.stats()
            try check(!exitedFailure.complete && exitedFailure.pauseFailed,
                      "project exit erased a real pause failure")
            let resumed = status(later, "8 to 7")
            for invalid in [
                "", status(a, "7 to 8"), status(stop, "7 to 9"), status(stop, "9 to 8"),
                status("2028-02-29 10:00:06.500", "7 to 8"), paused + resumed,
                paused + status(later, "8 to 9"), paused + status(later, "8 to invalid"),
                paused + resumed + status("2028-02-29 10:00:02.300", "7 to 8"),
                paused + resumed.trimmingCharacters(in: .newlines),
                paused + status("2028-02-30 12:00:00.000", "7 to 8")
            ] {
                try f.write(invalid, to: f.wine)
                let updated = try f.stats()
                try check(!updated.paused && updated.coverageAdvice == nil, "invalid or superseded pause indicated")
                try check(stats.backupWindow(base: f.base, since: since, now: now) == nil,
                          "invalid or superseded pause was accepted")
            }
            try FileManager.default.removeItem(at: f.wine)
            try check(stats.backupWindow(base: f.base, since: since, now: now) == nil, "missing log accepted")
        }
        try test("report failures inside last ten seconds only") { f in
            var laser = "", markers = ""
            for n in 0...12 {
                let t = String(format:"2028-02-29 10:00:%02d.000", n)
                laser += frame(t,n)
                markers += marker(t,n,7)
                if n == 0 || n == 10 || n == 12 {markers += miss(t)}
            }
            try f.write(laser, to:f.laser)
            try f.write(markers, to:f.matches)
            try f.write(point(b,10) + pause("2028-02-29 10:00:13.000"), to:f.wine)
            let s = try f.stats()
            try check(s.complete && s.failures == 3 && s.tailFailures == 2 && s.advice != nil, "incorrect tail")
        }
        try test("leap day, year transition and malformed numbers") { f in
            for (before, after) in [("2028-02-29", "2028-03-01"), ("2028-12-31", "2029-01-01")] {
                try f.write(frame(before + " 23:59:59.990", 0) + frame(after + " 00:00:00.010", 1) +
                            frame("2029-02-29 00:00:00.015", 2) + frame("2029-04-31 00:00:00.020", 3) +
                            frame("2029-05-01 24:00:00.020", 4) + frame(a, -1) + frame(b, Int.max) +
                            "[\(c)] laser3d num(src) = 4, frame id = 0bad\n", to: f.laser)
                let s = try f.stats()
                try check(s.frames == 2 && abs(s.fps - 50) < 0.0001, "invalid calendar/time or ID accepted")
                try check(s.start == before + " 23:59:59.990" && s.end == after + " 00:00:00.010",
                          "endpoint date or fractional digits changed across midnight")
            }
        }
        try test("word boundaries, repeated anchors and CRLF") { f in
            for pad in 0..<32 {
                let prefix = String(repeating: "S", count: pad) + " == = 23 = "
                let first = prefix + frame(a, 1).replacingOccurrences(of: "\n", with: "\r\n")
                let second = prefix + frame(b, 2)
                try f.write("\n" + first + "\n" + second + String(repeating: "=", count: pad) + "\n", to: f.laser)
                try f.write(prefix + marker(a, 1, 0) + prefix + miss(a) + prefix + marker(b, 2, 3), to: f.matches)
                try f.write(prefix + point(b, 123) + prefix + pause(stop), to: f.wine)
                let s = try f.stats()
                try check(s.complete && s.paused && s.frames == 2 && s.failures == 1 && s.zeroMarkers == 1 &&
                          s.pointPeak == 123 && s.markerMax == 3, "field or LF moved across a word boundary")
            }
        }
        try test("chunk-crossing records, oversized lines and malformed bytes") { f in
            // First timestamp crosses the backwards reader's 256 KiB boundary.
            let second = frame(b, 2)
            let pad = 256 * 1024 - second.utf8.count - frame(a, 1).utf8.count + 13
            var data = Data((frame(a, 1) + second).utf8)
            data.append(Data(repeating: 0xff, count: pad - 1))
            data.append(10)
            try data.write(to: f.laser)
            let s = try f.stats()
            try check(s.frames == 2 && s.end == b, "split line lost at boundary")
        }
        try test("several reverse blocks and short final fragment keep an exact join") { f in
            let block = 256 * 1024
            let line = String(repeating: "x", count: 1023) + "\n"
            let noise = String(repeating: line, count: 255)
            func fillAfter(_ row: String, split: Int) -> String {
                let bytes = block - noise.utf8.count - row.utf8.count + split
                return row + noise + String(repeating: "x", count: bytes - 1) + "\n"
            }
            // The first record starts only five bytes before a block boundary.
            try f.write(fillAfter(frame(a, 100), split: 5) + fillAfter(frame(b, 101), split: 0) +
                        fillAfter(frame(c, 102), split: 0), to: f.laser)
            try f.write(fillAfter(marker(a, 100, 0), split: 5) + fillAfter(marker(b, 101, 2), split: 0) +
                        fillAfter(marker(c, 102, 8), split: 0), to: f.matches)
            try f.write(fillAfter(point(b, 40), split: 5) + fillAfter(pause(stop), split: 0), to: f.wine)
            let s = try f.stats()
            try check(s.complete && s.paused && s.frames == 3 && s.matchedMarkers == 3 &&
                      s.markerMax == 8 && s.zeroMarkers == 1 && s.pointPeak == 40 &&
                      s.start == a && s.end == c, "short final read corrupted a joined record")
        }
        try test("symlinked logs are not followed") { f in
            let dummy = f.base.appendingPathComponent("not-a-log")
            try f.write(frame(a, 1), to: dummy)
            try FileManager.default.createSymbolicLink(at: f.laser, withDestinationURL: dummy)
            try check(ScanStats.recent(base: f.base) == nil, "symlink was followed")
        }
    }
}
