// swiftc -swift-version 5 src/Metrics.swift src/Infrared.swift tests/InfraredTests.swift -o "$TMPDIR/infrared-tests"
// "$TMPDIR/infrared-tests"
import Foundation

private func stamp(_ ms: Int) -> String {
    String(format: "2032-02-29 15:40:%02d.%03d", ms / 1000, ms % 1000)
}
private func line(_ ms: Int, _ message: String) -> String {
    "[\(stamp(ms))] [info] [100] " + message + "\r\n"
}
private func status(_ ms: Int, _ before: Int, _ after: Int) -> String {
    line(ms, "[WorkScan.cpp:SetScanStatus:100] Scan status changed from \(before) to \(after)")
}
private func mode(_ ms: Int, infrared: Bool = true) -> String {
    let light = infrared ? 0 : 1, laser = infrared ? -1 : 0
    return line(ms, "scan_mode 2, curr_regist_mode 4, light_source_mode \(light), laser_line_mode \(laser),")
}
private func pause(_ ms: Int) -> String {
    line(ms, "[WorkScan.cpp:PauseScan:101] Pause scan.")
}
private func finished(_ ms: Int, _ state: Int = 8, error: Int = 0) -> String {
    line(ms, "[SubWinTools.cpp:SlotPauseScanTaskFinished:102] Async scan pause finished: " +
         "error_code=\(error), scan_status=\(state), online=true, home_blocked=false")
}
private func point(_ ms: Int, _ n: Int) -> String {
    line(ms, "[SubWinScanInfoPanel.cpp:SlotUpdateScanPointCount:1704] [ScanPointCount] count=\(n)")
}
private func match(_ ms: Int, _ index: Int, failure: Bool = false, recovered: Bool = false,
                   image: Int? = nil) -> String {
    let source = recovered ? "find back" : "main"
    let result = failure ? "Don't save frame data , match result=false," :
        "save frame data with \(source) thread, match result=true,"
    return "[42] [\(stamp(ms))] [plugin_match_speckle] [info] [plugin_match_speckle.cpp:123] " +
        result + " color_image_frame_id:\(image ?? ms), alg_success_frame_index:\(index),save_color_image_index:-1\r\n"
}

private struct Failure: Error, CustomStringConvertible { let description: String }
private func check(_ condition: Bool, _ reason: String, line: Int = #line) throws {
    if !condition { throw Failure(description: "InfraredTests \(line) \(reason)") }
}

@main private enum InfraredTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let logs = root.appendingPathComponent("WinePrefix/drive_c/users").appendingPathComponent(NSUserName())
            .appendingPathComponent("AppData/Local/BambuScan/Log")
        let session = logs.appendingPathComponent("20320229_154000")
        let wine = root.appendingPathComponent("Logs/wine.log")
        let plugin = session.appendingPathComponent("plugin_match_speckle.log")
        let laser = session.appendingPathComponent("plugin_identify_reconstruct.log")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let origin = formatter.date(from: stamp(0))!
        func time(_ ms: Int) -> Date { origin.addingTimeInterval(Double(ms) / 1000) }
        let launch = time(-1000)
        let monitor = InfraredMonitor()
        func stats(_ ms: Int = 5000, force: Bool = false) -> InfraredStats? {
            monitor.recent(base: root, since: launch, now: time(ms), force: force)
        }
        func window(_ s: InfraredStats, now: Int = 5000) -> ClosedRange<Date>? {
            s.backupWindow(base: root, since: launch, now: time(now))
        }
        func cadence(_ s: InfraredStats?, _ gaps: Int, _ longest: Int, _ peak: Int, line: Int = #line) throws {
            try check(s?.longGaps == gaps && s?.longestGapMS == longest && s?.peakFailures == peak,
                      "main-thread intervals or failure streak", line: line)
        }
        func write(_ text: String, _ file: URL) throws {
            try Data(text.utf8).write(to: file)
        }
        func append(_ text: String, _ file: URL) throws {
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            _ = try writer.seekToEnd()
            try writer.write(contentsOf: Data(text.utf8))
        }
        let start = point(100, 9000) + mode(900) + status(1000, 6, 7) + finished(1300, 7)
        let rows = match(1400, 0) + match(1900, 1) + match(2200, 1, failure: true) + match(2400, 2, recovered: true)
        let stopping = point(2450, 42) + pause(2550) + point(2600, 17)
        let stop = status(3100, 7, 8)
        let ack = finished(3400)
        let paused = start + stopping + stop + ack
        let allRows = rows + match(2700, 3) + match(2800, 3, failure: true)

        try check(stats() == nil, "no files")
        try fm.createDirectory(at: wine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: session, withIntermediateDirectories: true)
        try write(start, wine)
        try check(stats()?.successes == -1 && stats()?.state == .scanning, "missing plugin must remain unknown")
        try cadence(stats(), -1, -1, -1)
        try write("", plugin)
        try cadence(stats(), -1, -1, -1)
        try check(stats(8999)?.warning == nil && stats(9000)?.warning != nil, "zero successes grace period")
        try check(stats()?.successes == 0 && stats()?.pointPeak == -1, "empty log or stale point")
        try check(stats()?.index == -1 && stats()?.end == stamp(1000), "unknown index or wrong endpoint")
        try append(rows, plugin)
        guard let active = stats(2500) else { throw Failure(description: "missing active scan") }
        try check(active.successes == 3 && active.failures == 1 && active.index == 2, "count messages, not indices")
        try cadence(active, 2, 500, 1)
        try check(active.canReuseBlueHistory, "fresh infrared input")
        try check(active.recentRate == 2 && active.rate == 2, "success message rate")
        try check(active.isActive && !active.complete && window(active) == nil, "active backup")
        try check(stats(10399)?.warning == nil && stats(10400)?.warning != nil, "stalled log without appends")
        try check(stats(10400)?.recentRate == nil, "do not repeat stale rates")
        try check(stats(999) == nil, "clock before scan start")
        print("PASS active infrared, missing data, zero progress and stale success detection")

        try append(stopping, wine)
        try check(stats(10549)?.state == .pausing && stats(10549)?.warning == nil, "pause grace period")
        try check(stats(10550)?.warning != nil && stats(10550)?.complete == false, "pause timeout")
        try append(stop + String(ack.dropLast()), wine)
        try append(match(2700, 3) + match(2800, 3, failure: true), plugin)
        try check(stats()?.state == .pausing && stats()?.complete == false, "partial pause callback")
        try append("\n", wine)
        guard let done = stats() else { throw Failure(description: "missing pause") }
        try check(done.paused && !done.isActive && done.complete && done == stats(force: true), "append vs cold read")
        try check(done.start == stamp(1000) && done.end == stamp(2800) && done.timestamp == stamp(2700), "local timestamps")
        try check(done.index == 3 && done.successes == 4 && done.failures == 2, "include in-flight final matches")
        try cadence(done, 3, 500, 1)
        try check(!done.canReuseBlueHistory && done.cadenceCSV.hasSuffix(",3,500,1\n"), "cadence export after pause")
        try check(done.pointPeak == 42 && done.seconds == 1.55, "peak or scan duration")
        guard let interval = window(done) else { throw Failure(description: "missing backup window") }
        try check(interval.lowerBound == time(1000) &&
                  abs(interval.upperBound.timeIntervalSince(time(18400))) < 0.0001, "backup window")
        try check(window(done, now: 93401) == nil && window(done, now: 3399) == nil, "pause freshness")
        let history = monitor.recent(base: root, since: nil, now: time(5000))
        try check(history?.state == .ended && history?.warning == nil && history?.complete == false, "offline scan")
        try check(monitor.recent(base: root, since: time(1500), now: time(5000)) == nil, "prelaunch record")
        let csv = done.csv
        try check(csv.split(separator: "\n").count == 2 && csv.contains("paused,1,1.55,4,2,") &&
                  csv.hasPrefix("state,interval_complete,seconds,success_messages,failure_messages,success_messages_per_second,peak_points\n") &&
                  csv.split(separator: "\n").last?.split(separator: ",").count == 7, "CSV fields")
        for token in ["2032", "15:40", "plugin", "frame_id", "index", "42]", NSUserName() + "/"] {
            try check(!csv.contains(token) && !done.cadenceCSV.contains(token), "sensitive CSV field")
        }
        print("PASS pause acknowledgement, split writes, cold recheck, aggregate CSV and time boundaries")

        var trigger = InfraredBackupTrigger()
        try check(!trigger.update(done, enabled: true, running: true), "old pause on first observation")
        try check(!trigger.update(nil, enabled: false, running: true), "disabled trigger")
        try check(!trigger.update(active, enabled: true, running: true), "active trigger")
        try check(!trigger.update(nil, enabled: true, running: true), "temporary missing stats")
        try check(trigger.update(done, enabled: true, running: true), "new pause")
        try check(!trigger.update(done, enabled: true, running: true), "duplicate pause")
        try append(status(4000, 8, 7) + mode(4010), wine)
        try check(window(done) == nil && stats()?.successes == 0 && stats()?.state == .scanning, "immediate resume")
        try append(match(4150, 4) + match(4350, 5), plugin)
        try append(pause(4400) + status(4500, 7, 8) + finished(4600), wine)
        guard let resumed = stats() else { throw Failure(description: "missing resumed scan") }
        try check(resumed.complete && resumed.successes == 2 && resumed.index == 5, "continued index after resume")
        try cadence(resumed, 0, 200, 0)
        try check(trigger.update(resumed, enabled: true, running: true), "new scan not observed while active")
        try check(!trigger.update(done, enabled: true, running: true), "stale fallback observation")
        try check(!trigger.update(resumed, enabled: true, running: false), "app exited")
        try append(status(4800, 8, 9), wine)
        try check(stats()?.state == .ended && window(resumed) == nil, "project departed paused state")
        print("PASS one-shot trigger, immediate resume, retained indices and departed project")

        try write(start, wine)
        try write(match(1100, 0, image: 10), plugin)
        try cadence(stats(), -1, -1, 0)
        try append(match(1300, 0, failure: true, image: 11), plugin)
        try cadence(stats(), 0, 200, 1)
        try append(match(1501, 0, failure: true, image: 14), plugin)
        try cadence(stats(), 1, 201, 2)
        try append(match(1701, 1, recovered: true, image: 11), plugin)
        try cadence(stats(), 1, 201, 2)
        let next = match(1901, 1, failure: true, image: 15)
        try append(String(next.dropLast()), plugin)
        try cadence(stats(), -1, -1, -1)
        try append("\n", plugin)
        try cadence(stats(), 2, 400, 2)
        try append(match(2001, 1, failure: true, image: 16) + match(2051, 1, failure: true, image: 17), plugin)
        try cadence(stats(), 2, 400, 3)
        try check(stats() == stats(force: true), "failure streak or gap changed on cold read")
        try write(match(1200, -1, failure: true) + match(1401, -1, failure: true), plugin)
        try cadence(stats(), 1, 201, 2)
        try write(match(1300, 0, recovered: true), plugin)
        try cadence(stats(), -1, -1, -1)
        for bad in [match(1100, 1, image: 11), match(1099, 1, image: 11),
                    match(1600, 1, image: 10), match(1600, 0, failure: true, image: 9),
                    match(1600, 2, image: 11), match(1600, 0, image: 11),
                    match(1600, 1, image: 11) + "match result=false,\n"] {
            try write(match(1100, 0, image: 10) + bad, plugin)
            try cadence(stats(), -1, -1, -1)
        }
        try write(match(1100, 0) + match(10000, 1), plugin)
        try cadence(stats(5000), -1, -1, -1)
        try cadence(stats(10100), 1, 8900, 0)
        try write(paused, wine)
        try cadence(stats(10100), -1, -1, -1)
        print("PASS main-thread gaps including failures, recovery, exact threshold, invalid order and split appends")

        try write(allRows, plugin)
        for broken in [
            start + stop + ack, start + stopping + ack, start + stopping + stop,
            start + stopping + stop + finished(3400, error: 1),
            start + stopping + stop + finished(3000),
            start + stopping + stop + finished(19500),
            start + stopping + stop + line(3200, "Wait scan pause timeout") + ack,
            paused + status(3500, 8, 9), paused + "unfinished",
            paused + line(3700, "Scan status changed from 8 to !"),
            paused + line(3700, "[DeviceHomeSync] toolbar device status changed: online=false"),
            paused.replacingOccurrences(of: "online=true", with: "online=false"),
            paused.replacingOccurrences(of: "home_blocked=false", with: "home_blocked=true"),
            paused.replacingOccurrences(of: "home_blocked=false", with: "home_blocked=false, error_code=1"),
            paused.replacingOccurrences(of: stamp(3400), with: "2032-02-30 15:40:03.400")
        ] {
            try write(broken, wine)
            try check(stats(20000)?.complete != true && window(done, now: 20000) == nil, "invalid pause accepted")
        }
        try write(paused + mode(3500, infrared: false), wine)
        try check(stats() == nil && window(done) == nil, "newer laser mode")
        try write(paused.replacingOccurrences(of: mode(900), with: ""), wine)
        try check(stats() == nil, "unknown mode")
        try write(paused, wine)
        try write(line(999, "laser3d num(src) = 99, frame id = 11"), laser)
        try check(stats()?.complete == true, "older laser mode should not exclude infrared")
        try append(line(2800, "laser3d num(src) = 5, frame id = 1"), laser)
        try check(stats() == nil && window(done) == nil, "laser event during scan")
        try write("unfinished laser row", laser)
        try check(stats()?.complete != true, "incomplete laser evidence")
        try fm.removeItem(at: laser)
        print("PASS strict pause sequence, errors, newer mode and overlapping laser input")

        for broken in [
            "", match(2000, -1, failure: true), match(1400, 1),
            match(1400, 0) + match(1500, 0), match(1400, 0) + match(1800, 2),
            match(1800, 0) + match(1400, 1), allRows + match(3200, 4),
            allRows + "unterminated", allRows + "match result=false,\n",
            rows.replacingOccurrences(of: "index:1,", with: "index:1x,"),
            rows.replacingOccurrences(of: "index:2,", with: "index:9999999999999999999999,"),
            rows.replacingOccurrences(of: "save_color_image_index:-1", with: "save_color_image_index:-1junk")
        ] {
            try write(broken, plugin)
            try check(stats()?.complete != true && window(done) == nil, "malformed or incomplete coverage")
        }
        try write("", plugin)
        try check(stats()?.warning != nil, "paused with zero successful observations")
        try write(start + pause(15000) + status(15500, 7, 8) + finished(15800), wine)
        for broken in [rows, match(14000, 0), match(1500, 0) + match(14000, 1)] {
            try write(broken, plugin)
            try check(stats(17000)?.complete != true, "uncovered start, gap or end")
        }
        try write(paused, wine)
        try write(allRows, plugin)
        try check(stats() == done, "failed to recover after rewrites")
        try append(match(2950, 4), plugin)
        try check(stats()?.successes == 5 && window(done) == nil, "stale count during backup")
        print("PASS malformed observations, index discontinuity, missing coverage and stale backup guard")

        let extra = logs.appendingPathComponent("20320229_154001")
        try fm.createDirectory(at: extra, withIntermediateDirectories: true)
        try check(stats()?.complete != true && window(done) == nil, "fallback to old session")
        try fm.removeItem(at: extra)
        let outside = root.appendingPathComponent("outside")
        try fm.moveItem(at: plugin, to: outside)
        try fm.createSymbolicLink(at: plugin, withDestinationURL: outside)
        try check(stats()?.successes == -1 && window(done) == nil, "followed linked plugin")
        try fm.removeItem(at: plugin)
        try write(allRows, plugin)
        try fm.createSymbolicLink(at: laser, withDestinationURL: outside)
        try check(stats()?.complete != true && window(done) == nil, "linked laser treated as absent")
        try fm.removeItem(at: laser)
        try fm.moveItem(at: session, to: extra)
        let moved = root.appendingPathComponent("moved")
        try fm.moveItem(at: extra, to: moved)
        try fm.createSymbolicLink(at: session, withDestinationURL: moved)
        try check(stats() == nil && window(done) == nil, "followed linked directory")
        try fm.removeItem(at: session)
        try fm.moveItem(at: moved, to: session)
        try write(String(repeating: ".", count: 16385) + "\n" + allRows, plugin)
        try check(stats()?.complete == false, "overlong record")
        try cadence(stats(), -1, -1, -1)
        try write(allRows, plugin)
        try write(String(repeating: "filler\n", count: (4 << 20) / 7 + 2), laser)
        try check(stats()?.complete == false && window(done) == nil, "bounded tail used for backup")
        try fm.removeItem(at: laser)
        try check(stats() == done && window(done) != nil, "failed to recover after rotation")
        print("PASS newest session, symlink rejection, size limits and file rotation")
    }
}
