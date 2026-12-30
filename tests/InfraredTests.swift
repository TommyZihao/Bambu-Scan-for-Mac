// swiftc -swift-version 5 src/{Metrics,Infrared,ScanRounds}.swift tests/InfraredTests.swift -o "$TMPDIR/infrared-tests"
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
        try check(active.hasConfirmedLiveMatches && active.canReuseBlueHistory, "fresh infrared input")
        try check(active.recentRate == 2 && active.rate == 2, "success message rate")
        try check(active.isActive && !active.complete && window(active) == nil, "active backup")
        try check(stats(7399)?.warning == nil && stats(7400)?.warning?.contains("没有新的匹配结果") == true,
                  "early stall without new results")
        try check(stats(7400)?.silentSeconds == 5 && active.silentSeconds == 0.1, "live silence clock")
        try check(stats(7399)?.flowStatus == nil && stats(7400)?.flowStatus == "未见新匹配", "stale link badge")
        try check(stats(7400)?.warning?.contains("5.0 秒") == true &&
                  stats(9771)?.warning?.contains("7.4 秒") == true, "live silence duration was not updated")
        try check(stats(10400)?.recentRate == nil, "do not repeat stale rates")
        try check(stats(999) == nil, "clock before scan start")
        print("PASS active infrared, missing data, zero progress and stale success detection")

        try append(stopping, wine)
        try check(stats(10549)?.state == .pausing && stats(10549)?.warning == nil, "pause grace period")
        try check(stats(10550)?.warning != nil && stats(10550)?.complete == false, "pause timeout")
        try check(stats(10550)?.pendingPauseSeconds == 8 && stats(10550)?.silentSeconds == 0.15 &&
                  stats(10550)?.warning?.contains("请求暂停前") == false, "normal final frame isn't a stall")
        try write(start + pause(17171), wine)
        let stalled = stats(112171)
        try check(stalled?.state == .pausing && stalled?.pendingPauseSeconds == 95 &&
                  stalled?.silentSeconds == 14.771 && stalled?.warning?.contains("14.8") == true &&
                  stalled?.warning?.contains("95 秒") == true && stalled?.complete == false,
                  "pause callback wait confused with pre-pause gap")
        try check(stats(113171)?.pendingPauseSeconds == 96 && stats(113171)?.silentSeconds == 14.771,
                  "no extra writes needed to advance pause clock")
        try write(start + stopping, wine)
        try append(stop + String(ack.dropLast()), wine)
        try append(match(2700, 3) + match(2800, 3, failure: true), plugin)
        try check(stats()?.state == .pausing && stats()?.complete == false, "partial pause callback")
        try append("\n", wine)
        guard let done = stats() else { throw Failure(description: "missing pause") }
        try check(done.paused && !done.isActive && done.complete && done == stats(force: true), "append vs cold read")
        try check(done.start == stamp(1000) && done.end == stamp(2800) && done.timestamp == stamp(2700), "local timestamps")
        try check(done.index == 3 && done.successes == 4 && done.failures == 2, "include in-flight final matches")
        try cadence(done, 3, 500, 1)
        try check(!done.hasConfirmedLiveMatches && !done.canReuseBlueHistory &&
                  done.cadenceCSV.hasSuffix(",3,500,1\n"), "cadence export after pause")
        try check(done.pointPeak == 42 && done.seconds == 1.55, "peak or scan duration")
        try check(!done.combined && !done.interrupted && done.silentSeconds == nil, "ordinary online pause")
        try check(done.pendingPauseSeconds == nil, "pause timer must stop after acknowledgement")
        try check(done.flowStatus == nil && stalled?.flowStatus == "暂停未确认", "pending link badge")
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

        let offline = line(11500, "[KernelDevice.cpp:OnDeivceStatus:123] Device offline. test")
        let toolbar = line(11600, "[DeviceHomeSync] toolbar device status changed: online=false, scan_status=7")
        let offlineAck = finished(12600).replacingOccurrences(of: "online=true", with: "online=false")
        let offlineStop = status(12100, 7, 8)
        let beforeAck = start + offline + pause(11520) + toolbar + offlineStop
        let failures = match(1500, 0) + match(2600, 0, failure: true) + match(3000, 0, failure: true)
        try write(start, wine)
        try write(failures, plugin)
        try check(stats(6500)?.warning?.contains("连续匹配失败") == true, "failures confused with no output")
        try check(stats(7999)?.silentSeconds == 4.999 && stats(8000)?.silentSeconds == 5, "failed result timing")
        try check(stats(8000)?.warning?.contains("没有新的匹配结果") == true, "no results after failures")
        try append(match(8200, 1, recovered: true, image: 2600), plugin)
        try check(stats(8250)?.silentSeconds == 0.05 && stats(8250)?.warning == nil, "recovery refreshes silence")
        try write(failures, plugin)
        try write(beforeAck, wine)
        try check(stats(13000)?.state == .pausing && stats(13000)?.interrupted == false, "offline status alone")
        try append(String(offlineAck.dropLast()), wine)
        try check(stats(13000)?.interrupted == false, "partial offline acknowledgement")
        try append("\n", wine)
        guard let interrupted = stats(13000) else { throw Failure(description: "missing interrupted scan") }
        try check(interrupted.paused && interrupted.interrupted && !interrupted.isActive &&
                  !interrupted.combined && !interrupted.complete && !interrupted.canReuseBlueHistory,
                  "offline acknowledgement confused with pending or successful pause")
        try check(interrupted.silentSeconds == 8.5 && stats(40000)?.silentSeconds == 8.5,
                  "offline gap must stop at first event and include failures")
        try check(interrupted.warning?.contains("离线") == true && window(interrupted, now: 13000) == nil,
                  "offline pause must not authorize a backup")
        var safeTrigger = InfraredBackupTrigger()
        try check(!safeTrigger.update(active, enabled: true, running: true) &&
                  !safeTrigger.update(interrupted, enabled: true, running: true), "interruption trigger")
        try write(start + pause(11520) + toolbar + offlineStop + offlineAck, wine)
        try check(stats(13000)?.silentSeconds == 8.52, "pause request precedes toolbar offline")
        try write(start + toolbar + offlineStop + offlineAck, wine)
        try check(stats(13000)?.silentSeconds == 8.6, "toolbar fallback")
        let conflict = toolbar.replacingOccurrences(of: "online=false", with: "online=false, online=true")
        try write(start + conflict + offlineStop + offlineAck, wine)
        try check(stats(13000)?.silentSeconds == nil, "ambiguous toolbar event timed the interruption")
        try write(start + offlineStop + offlineAck, wine)
        try check(stats(13000)?.interrupted == true && stats(13000)?.silentSeconds == nil,
                  "inferred unobserved pause time")
        for fault in [
            start + offline + pause(11520) + offlineAck,
            beforeAck + offlineAck.replacingOccurrences(of: "error_code=0", with: "error_code=1"),
            beforeAck + offlineAck.replacingOccurrences(of: "online=false", with: "online=falseish"),
            beforeAck + offlineAck.replacingOccurrences(of: "home_blocked=false", with: "online=true"),
            beforeAck + offlineAck.replacingOccurrences(of: "scan_status=8", with: "scan_status=7"),
            beforeAck + offlineAck.replacingOccurrences(of: "Async scan", with: "not Async scan"),
            beforeAck + offlineAck.replacingOccurrences(of: stamp(12600), with: stamp(12000)),
            beforeAck + finished(12600)
        ] {
            try write(fault, wine)
            try check(stats(13000)?.interrupted == false && stats(13000)?.complete == false,
                      "missing, malformed or contradictory offline callback")
        }
        print("PASS silent output vs failed tracking, explicit offline pause and backup veto")

        let mixed = line(900, "scan_mode 5, curr_regist_mode 4, light_source_mode 2, laser_line_mode 0,")
        let mixedStart = mixed + status(1000, 6, 7) + finished(1300, 7)
        try write(mixedStart, wine)
        try write(match(750, 0), plugin)
        try check(stats() == nil, "prior speckle data leaked into combined mode")
        try append(rows, plugin)
        try check(stats(2399) == nil && stats(2400)?.combined == true,
                  "an explicit replay cutoff must not accept future matches")
        guard let combined = stats(2500) else { throw Failure(description: "missing combined scan") }
        try check(combined.combined && combined.hasConfirmedLiveMatches &&
                  !combined.canReuseBlueHistory && combined.successes == 3 &&
                  combined.state == .scanning, "combined mode must be display-only")
        try write(mixedStart + line(2300, "[DeviceHomeSync] toolbar device status changed: online=false"), wine)
        try check(stats(2500)?.hasConfirmedLiveMatches == false, "disconnected combined scan appeared live")
        try write(mixedStart, wine)
        try check(stats(7500)?.warning?.contains("红外") == false && stats(7500)?.warning?.contains("散斑") == false,
                  "mode-specific stall wording")
        try append(stopping + stop + ack, wine)
        guard let mixedDone = stats() else { throw Failure(description: "missing combined pause") }
        try check(mixedDone.combined && !mixedDone.hasConfirmedLiveMatches &&
                  mixedDone.paused && !mixedDone.interrupted && !mixedDone.complete &&
                  mixedDone.silentSeconds == nil && window(mixedDone) == nil, "combined mode auto-backup")
        var displayOnly = InfraredBackupTrigger()
        try check(!displayOnly.update(combined, enabled: true, running: true) &&
                  !displayOnly.update(mixedDone, enabled: true, running: true), "combined trigger")
        try write(mixedStart + offline + pause(11520) + toolbar + offlineStop + offlineAck, wine)
        try check(stats(13000)?.combined == true && stats(13000)?.interrupted == true &&
                  stats(13000)?.silentSeconds == 9.1, "combined offline result")
        var rounds = ScanRounds()
        rounds.observe(launch: launch, laser: nil, match: combined)
        try check(rounds.rows.isEmpty, "active scan listed in pauses")
        rounds.observe(launch: launch, laser: nil, match: stats(13000))
        rounds.observe(launch: launch, laser: nil, match: mixedDone)
        try check(rounds.rows.count == 1 && rounds.rows[0].mode == .blueCross &&
                  rounds.csv.contains("blue_cross,") && rounds.csv.hasSuffix(",1,9.1\n") &&
                  !rounds.csv.contains("2032") && rounds.rows[0].unit == "次/秒",
                  "disconnect lost in comparison or incorrect unit")
        try check(stats(13000)?.matchingCSV.hasSuffix(",blue_cross,1,9.1\n") == true &&
                  done.matchingCSV.hasSuffix(",infrared,0,\n"), "mode-specific matching export")
        var irRows = ScanRounds()
        irRows.observe(launch: launch, laser: nil, match: done)
        try check(irRows.csv.contains("infrared,1.55,,") && irRows.rows.first?.mode == .infrared,
                  "infrared mode leaked into laser column")
        try append(status(14000, 8, 7) + mode(14100), wine)
        try append(match(14500, 0), plugin)
        try check(stats(15000)?.combined == false && stats(15000)?.interrupted == false &&
                  stats(15000)?.silentSeconds == 0.5, "previous mode or interruption survived rescan")
        try write(rows, plugin)
        for other in [
            mixedStart.replacingOccurrences(of: "scan_mode 5", with: "scan_mode 2"),
            mixedStart.replacingOccurrences(of: "scan_mode 5", with: "old_scan_mode 5"),
            mixedStart.replacingOccurrences(of: "scan_mode 5", with: "scan_mode 5, scan_mode 4"),
            mixedStart.replacingOccurrences(of: "light_source_mode 2", with: "light_source_mode 1"),
            mixedStart.replacingOccurrences(of: "laser_line_mode 0", with: "laser_line_mode -1"),
            mixedStart + mode(2000, infrared: false)
        ] {
            try write(other, wine)
            try check(stats() == nil, "unrelated or ambiguous mode accepted as combined")
        }
        try write(mixedStart, wine)
        try write(line(2200, "laser3d num(src) = 10, frame id = 1"), laser)
        try check(stats() == nil, "combined mode shadowed an active laser scan")
        try fm.removeItem(at: laser)
        try write(mode(1000) + status(5000, 6, 7) + mixed.replacingOccurrences(of: stamp(900), with: stamp(8500)), wine)
        try check(stats(9000) == nil, "late combined setting left stale infrared state visible")
        print("PASS 5/2/0 display-only mode, no old data, normal laser precedence and rescan")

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
            paused.replacingOccurrences(of: "Async scan pause", with: "unrelated Async scan pause"),
            paused.replacingOccurrences(of: "SubWinTools.cpp:SlotPauseScanTaskFinished:", with: "Other.cpp:Note:"),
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

        let block = 256 << 10
        let filler = String(repeating: String(repeating: "x", count: 1023) + "\n", count: 255)
        func splitPrefix(_ bytes: Int) -> String {
            filler + String(repeating: "x", count: block - filler.utf8.count - bytes - 1) + "\n"
        }
        try write(splitPrefix(19) + paused, wine)
        try write(splitPrefix(10) + rows, plugin)
        try write(splitPrefix(5) + line(999, "laser3d num(src) = 9, frame id = 2"), laser)
        try check(stats(force: true)?.successes == 3, "split record lost during cold read")
        let tail = match(2700, 3) + match(2800, 3, failure: true)
        try append(filler + filler + String(tail.dropLast()), plugin)
        try check(stats()?.complete == false && stats()?.successes == 4, "incomplete tail during large append")
        try append("\n", plugin)
        try check(stats() == done && stats(force: true) == done && window(done) != nil,
                  "block boundaries changed counts, pause state or freshness")
        let changed = rows.replacingOccurrences(of: match(1400, 0), with: match(1400, 2))
        try write(splitPrefix(12) + changed + tail, plugin)
        try check(stats()?.complete == false, "rewritten sequence accepted")
        try write(splitPrefix(12) + allRows + "\n", plugin)
        try check(stats() == done, "same-inode regrowth missed an earlier rewrite in the overlap")
        let oversized = String(repeating: "x", count: 2 * block)
        try write(oversized + match(1300, 0) + allRows, plugin)
        try check(stats()?.successes == 4 && stats()?.complete == false,
                  "oversized suffix became a valid row or authorized a backup")
        try write(splitPrefix(3) + line(2000, "laser3d num(src) = 9, frame id = 2"), laser)
        try write(allRows, plugin)
        try check(stats() == nil, "split overlapping laser row failed to block matching history")
        print("PASS multi-block reads, partial appends, boundary rewrites and oversized suffixes")

        try fm.removeItem(at: laser)
        let resume = status(3650, 8, 6) + mode(3900) + status(4000, 6, 7)
        let secondStop = point(4600, 110) + pause(5100) + status(5200, 7, 8) + finished(5400)
        let preJump = match(4100, 4) + match(4350, 4, failure: true) + match(4570, 6)
        let continued = preJump + match(4700, 7)
        try write(paused + resume, wine)
        try write(allRows + preJump, plugin)
        try cadence(stats(), -1, -1, -1)
        try append(match(4700, 7), plugin)
        let liveResume = stats()
        try cadence(liveResume, 2, 250, 1)
        try check(liveResume?.hasConfirmedLiveMatches == false && liveResume?.successes == 3,
                  "an interior sequence skip cannot imply an extra success or verify the stream")
        try append(secondStop, wine)
        guard let second = stats(5700) else { throw Failure(description: "missing resumed pause") }
        try cadence(second, 2, 250, 1)
        try check(second.hasPauseRecord && !second.complete && window(second, now: 5700) == nil,
                  "observed cadence weakened backup evidence")
        var resumeTrigger = InfraredBackupTrigger()
        try check(!resumeTrigger.update(liveResume, enabled: true, running: true) &&
                  !resumeTrigger.update(second, enabled: true, running: true), "index gap triggered backup")
        try check(second.priorRounds.count == 1 && second.priorRounds.first?.start == done.start,
                  "a short but acknowledged pause was lost")
        var recovered = ScanRounds()
        recovered.observe(launch: launch, laser: nil, match: second)
        try check(recovered.rows.map(\.failures) == [2, 1] && recovered.rows.map(\.longGaps) == [3, 2],
                  "cold replay omitted a pause or included a gap between rounds")
        let newMode = mixed.replacingOccurrences(of: stamp(900), with: stamp(5900))
        let third = status(5500, 8, 0) + newMode + status(6000, 6, 7) + point(6500, 18) +
            pause(6800) + status(7100, 7, 8) + finished(7400)
        let thirdMatches = match(6100, 0) + match(6600, 1)
        try append(third, wine)
        try append(thirdMatches, plugin)
        guard let finishedAll = stats(8000) else { throw Failure(description: "missing latest combined pause") }
        try check(finishedAll == stats(8000, force: true) && finishedAll.combined &&
                  !finishedAll.complete && window(finishedAll, now: 8000) == nil, "cold vs incremental mismatch")
        var replay = ScanRounds()
        replay.observe(launch: launch, laser: nil, match: finishedAll)
        replay.observe(launch: launch, laser: nil, match: finishedAll)
        try check(replay.rows.map(\.mode) == [.infrared, .infrared, .blueCross] &&
                  replay.rows.map(\.peak) == [42, 110, 18] && replay.rows.map(\.longestGapMS) == [500, 250, 500] &&
                  replay.rows.map(\.peakFailures) == [1, 1, 0], "wrong mode, duplicate or cross-round counts")
        try check(!replay.csv.contains("2032") && !replay.csv.contains("15:40"), "historical timestamps exported")
        try check(monitor.recent(base: root, since: nil, now: time(8000))?.priorRounds.isEmpty == true,
                  "offline inspection backfilled a live launch")
        try write(line(4850, "laser3d num(src) = 5, frame id = 3"), laser)
        try check(stats(8000)?.priorRounds.isEmpty == true, "history crossed another laser run")
        try fm.removeItem(at: laser)
        print("PASS recovered short pauses, display-only skipped index, new mode and cold replay")

        let failure = line(5500, "Wait scan pause timeout")
        try write(allRows + continued, plugin)
        try write(paused + resume + secondStop + failure, wine)
        let corrected = stats(5900)
        try check(corrected?.hasPauseRecord == false && corrected?.pauseFailed == true &&
                  corrected?.state == .pausing, "late timeout retained a positive pause")
        recovered.observe(launch: launch, laser: nil, match: corrected)
        try check(recovered.rows.map(\.failures) == [2], "failed pause left a stale comparison")
        try write(allRows + continued + thirdMatches, plugin)
        for badStop in [secondStop + failure, secondStop + finished(5500, error: 1),
                        point(4600, 110) + pause(5100) + status(5200, 7, 8) + finished(5199),
                        pause(5100) + status(5200, 7, 8), status(5200, 7, 8) + finished(5400)] {
            try write(paused + resume + badStop + third, wine)
            try check(stats(8000)?.priorRounds.map(\.start) == [done.start],
                      "failed, reversed or unconfirmed pause reappeared in history")
        }
        try write(paused + resume + secondStop + third, wine)
        try write(allRows + continued + match(4900, 7, image: 1) + thirdMatches, plugin)
        try check(stats(8000)?.priorRounds.map(\.start) == [done.start],
                  "ambiguous matching interval became confirmed history")
        print("PASS invalid pause records, late failure correction and ambiguous history exclusion")

        func blue(_ ms: Int, _ lines: Int) -> String {
            line(ms, "scan_mode 5, curr_regist_mode 4, light_source_mode 2, laser_line_mode \(lines),")
        }
        // Two workers can finish adjacent failed images in reverse order.
        let failedPair = match(1400, 0, image: 127) + match(1442, 0, failure: true, image: 129)
        let swapped = match(1455, 0, failure: true, image: 128)
        let afterPair = match(1589, 1, image: 131)
        try write(mixedStart, wine)
        try write(failedPair, plugin)
        try check(stats(1450)?.failures == 1, "missing first worker result")
        try append(swapped + afterPair, plugin)
        guard let livePair = stats(1700) else { throw Failure(description: "lost hybrid display after worker inversion") }
        try check(livePair.successes == 2 && livePair.failures == 2 && livePair.peakFailures == 2 &&
                  livePair.longestGapMS == 134 && livePair == stats(1700, force: true),
                  "adjacent failures changed counts or timing")
        try append(stopping + stop + ack, wine)
        guard let pairPause = stats() else { throw Failure(description: "lost pause after worker inversion") }
        try check(pairPause.hasPauseRecord && !pairPause.complete && window(pairPause) == nil,
                  "display-only inversion authorized a backup")
        try append(blue(3550, 1) + status(4000, 8, 6) + status(4500, 6, 7), wine)
        try append(match(4600, 2), plugin)
        try check(stats(4700)?.priorRounds.first?.failures == 2, "lost earlier hybrid segment")
        try write(paused, wine)
        try write(failedPair + swapped + afterPair, plugin)
        try check(stats()?.complete == false && stats()?.longestGapMS == -1,
                  "infrared evidence allowed reordered frames")
        try write(mixedStart, wine)
        for invalid in [swapped + match(1500, 1, image: 129), swapped + swapped,
                        match(1455, 0, failure: true, image: 127), match(1455, 1, image: 128),
                        match(1455, 1, failure: true, image: 128), match(1442, 0, failure: true, image: 128)] {
            try write(failedPair + invalid, plugin)
            try check(stats(1700) == nil, "ambiguous worker sequence accepted")
        }
        print("PASS adjacent failed worker inversion in hybrid display only, with strict backup veto")

        try write(mixedStart + stopping + stop + ack + blue(3550, 1), wine)
        try write(allRows, plugin)
        guard let cross = stats(3600) else { throw Failure(description: "line switch hid the preceding pause") }
        try check(cross.paused && cross.combined && !cross.alternateLines && cross.hasPauseRecord &&
                  cross.matchingCSV.contains("blue_cross,"), "next selection relabeled a completed scan")
        try append(status(4000, 8, 6) + status(4500, 6, 7), wine)
        try check(stats(4599) == nil, "a setting without current matching evidence qualified")
        try append(match(4600, 4), plugin)
        guard let hybrid = stats(4700) else { throw Failure(description: "missing hybrid continuation") }
        try check(hybrid.combined && hybrid.alternateLines && hybrid.hasConfirmedLiveMatches &&
                  !hybrid.canReuseBlueHistory, "hybrid readiness or ordinary infrared history flag")
        try append(blue(8000, 2), wine)
        try append(match(8200, 4, failure: true), plugin)
        try check(stats(8300)?.hasConfirmedLiveMatches == true && stats(8300)?.start == hybrid.start,
                  "a late change between verified hybrid line settings reset the run")
        try append(blue(8500, 0) + point(8650, 51), wine)
        try append(match(8700, 5), plugin)
        let switched = stats(8800)
        try check(switched?.hasConfirmedLiveMatches == true && switched?.alternateLines == true &&
                  switched?.successes == 2 && switched?.failures == 1, "switching back lost hybrid evidence")
        try append(pause(8900) + status(9000, 7, 8) + finished(9200), wine)
        guard let final = stats(9400) else { throw Failure(description: "missing hybrid pause") }
        try check(final == stats(9400, force: true) && final.hasPauseRecord && !final.complete &&
                  !final.hasConfirmedLiveMatches && final.matchingCSV.contains("blue_hybrid,") &&
                  window(final, now: 9400) == nil, "hybrid run was lost or approved for backup")
        var switchedRounds = ScanRounds()
        switchedRounds.observe(launch: launch, laser: nil, match: final)
        try check(switchedRounds.rows.map(\.mode) == [.blueCross, .blueHybrid] &&
                  switchedRounds.rows.map(\.label) == ["蓝光混合", "蓝光混合"] &&
                  switchedRounds.rows.map(\.peak) == [42, 51] &&
                  switchedRounds.csv.contains("blue_cross,") && switchedRounds.csv.contains("blue_hybrid,"),
                  "short pause was missed or line changes produced spurious rounds")
        var hybridTrigger = InfraredBackupTrigger()
        try check(!hybridTrigger.update(hybrid, enabled: true, running: true) &&
                  !hybridTrigger.update(final, enabled: true, running: true), "hybrid triggered backup")
        try write(blue(900, 2) + status(1000, 6, 7), wine)
        try write(rows, plugin)
        try check(stats()?.hasConfirmedLiveMatches == true, "line setting 2 can also start a hybrid run")
        try write(line(1700, "laser3d num(src) = 8, frame id = 2"), laser)
        try check(stats() == nil, "hybrid overrode ordinary laser evidence")
        try fm.removeItem(at: laser)
        for other in [
            blue(900, 3), blue(900, -1),
            blue(900, 1).replacingOccurrences(of: "curr_regist_mode 4", with: "curr_regist_mode 3"),
            blue(900, 2).replacingOccurrences(of: "curr_regist_mode 4,", with: ""),
            blue(900, 2).replacingOccurrences(of: "curr_regist_mode 4,", with: "curr_regist_mode 4, curr_regist_mode 3,"),
            blue(900, 1).replacingOccurrences(of: "scan_mode 5", with: "scan_mode 4")
        ] {
            try write(other + status(1000, 6, 7), wine)
            try check(stats() == nil, "unsupported or ambiguous line setting was accepted")
        }
        try write(start + blue(1800, 1) + stopping + stop + ack, wine)
        try check(stats() == nil && window(done) == nil, "infrared-to-hybrid mode conflict authorized a backup")
        print("PASS hybrid line changes while paused and running, live diagnostics, export and backup veto")
    }
}
