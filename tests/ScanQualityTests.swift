// swiftc -swift-version 5 src/Metrics.swift src/ScanQuality.swift tests/ScanQualityTests.swift -o "$TMPDIR/scan-quality-tests"
// "$TMPDIR/scan-quality-tests"
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ ok: @autoclosure () -> Bool, _ message: String, line: Int = #line) throws {
    if !ok() { throw Failure(description: "line \(line): \(message)") }
}

// Synthetic records. Offsets may be slightly negative to exercise lead times.
private func line(_ offset: Int, _ message: String) -> String {
    let ms = offset + 10_000
    let time = String(format: "2032-02-29 15:40:%02d.%03d", ms / 1000, ms % 1000)
    return "[427] [\(time)] [private-example] \(message)\r\n"
}

private func frame(_ ms: Int, _ id: Int) -> String {
    line(ms, "laser3d num(src) = 112233, frame id = \(id)")
}

private func marker(_ ms: Int, _ id: Int, _ count: Int = 6) -> String {
    line(ms, "mark_stitch num = \(count), frame id = \(id)")
}

private func message(_ ms: Int) -> String { line(ms, "mark match fail, code = -34") }
private func pause(_ ms: Int) -> String { line(ms, "Scan status changed from 7 to 8") }

private struct Logs {
    let root: URL
    let laser: URL
    let matches: URL
    let wine: URL

    init(_ root: URL) throws {
        self.root = root
        let dir = root.appendingPathComponent("WinePrefix/drive_c/users")
            .appendingPathComponent(NSUserName())
            .appendingPathComponent("AppData/Local/BambuScan/Log/20320229_154000")
        laser = dir.appendingPathComponent("plugin_identify_reconstruct.log")
        matches = dir.appendingPathComponent("plugin_match.log")
        wine = root.appendingPathComponent("Logs/wine.log")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wine.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func write(_ content: String, to file: URL) throws {
        try Data(content.utf8).write(to: file)
    }

    func review() throws -> (ScanStats, ScanQuality) {
        guard let stats = ScanStats.recent(base: root),
              let report = ScanQuality.recent(base: root, matching: stats) else {
            throw Failure(description: "no matching quality report")
        }
        try check(report.frames == stats.frames && report.complete == stats.complete, "interval changed")
        try check(report.segments.reduce(0) { $0 + $1.frames } == stats.frames, "laser count changed")
        try check(report.matchedMarkers == stats.matchedMarkers && report.zeroMarkers == stats.zeroMarkers &&
                  report.observedFailures == stats.observedFailures, "totals differ")
        if stats.matchedMarkers >= 0 {
            try check(report.segments.reduce(0) { $0 + $1.matchedMarkers } == stats.matchedMarkers, "lost matches")
            try check(report.segments.reduce(0) { $0 + $1.zeroMarkers } == stats.zeroMarkers, "lost zero markers")
            try check(report.segments.reduce(0) { $0 + $1.observedFailures } == stats.observedFailures, "lost messages")
        }
        return (stats, report)
    }
}

@main
private enum ScanQualityTests {
    private static func test(_ title: String, _ body: (Logs) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(Logs(root))
        print("PASS \(title)")
    }

    static func main() throws {
        try test("without input there is no report") { logs in
            try logs.write(pause(10), to: logs.wine)
            try logs.write(message(1), to: logs.matches)
            try check(ScanQuality.recent(base: logs.root) == nil, "failure event became a frame")
            try logs.write(frame(10, 2).trimmingCharacters(in: .newlines), to: logs.laser)
            try check(ScanQuality.recent(base: logs.root) == nil, "incomplete final line accepted")
        }
        try test("unique marker IDs follow laser times and failure messages follow their own times") { logs in
            let times = [0, 500, 999, 1000, 1900, 2500]
            try logs.write(times.enumerated().map { frame($0.element, 884410 + $0.offset) }.joined(), to: logs.laser)
            let rows = [message(-76), message(-50), marker(1, 884410), marker(500, 884411),
                        marker(990, 884413), message(1001), marker(1050, 884412, 0), message(1300),
                        marker(1900, 884414), marker(2500, 884415), message(3000), message(3101)]
            try logs.write(rows.joined(), to: logs.matches)
            try logs.write(pause(3200), to: logs.wine)
            let (s, q) = try logs.review()
            try check(q.complete && q.frames == 6 && q.matchedMarkers == 6, "incomplete join")
            try check(q.segments.map(\.frames) == [3, 2, 1, 0], "attributed late message to a laser frame")
            try check(q.segments.map(\.zeroMarkers) == [1, 0, 0, 0], "marker receipt time used instead of frame ID")
            try check(q.segments.map(\.observedFailures) == [1, 2, 0, 1], "wrong failure window")
            try check(q.hotspots.map(\.second) == [1, 0, 3], "issue order")
            try check(s.recentFPS == 2 && s.trackingWarning?.contains("1 帧") == true, "recent frame window")
            try check(q.text.contains("1–2 秒") && q.advice != nil, "no actionable interval")
            for privateValue in ["private-example", "88441", "112233", "2032", "15:40:", "frame id",
                                 "plugin_match.log", logs.root.path] {
                try check(!q.text.contains(privateValue) && !q.csv.contains(privateValue), "private data in export")
            }
            let csv = q.csv.split(separator: "\n")
            try check(csv.count == 5 && csv[1] == "0,3,3,1,1,1" && csv.last == "3,0,0,0,1,1", "CSV values")
            for row in csv.dropFirst() {
                let columns = row.split(separator: ",")
                try check(columns.count == 6 && columns.allSatisfy { Int($0) != nil }, "non-numeric CSV data")
            }
        }
        try test("missing tracking is unknown, duplicated results are ambiguous") { logs in
            try logs.write(frame(0, 40) + frame(400, 42) + frame(700, 43), to: logs.laser)
            try logs.write(pause(800), to: logs.wine)
            let (missing, unknown) = try logs.review()
            try check(unknown.csv.contains("0,3,-1,-1,-1,0") && unknown.hotspots.isEmpty, "invented evidence")
            try check(unknown.advice != nil && missing.trackingWarning == nil, "invented tracking loss")
            let matches = [marker(0, 40, 0), marker(20, 40), marker(25, 40, 0), marker(300, 41, 0),
                           marker(420, 42), marker(701, 43, 0).trimmingCharacters(in: .newlines)]
            try logs.write(matches.joined(), to: logs.matches)
            let (s, q) = try logs.review()
            try check(!q.complete && q.frames == 3 && q.matchedMarkers == 1, "invented or duplicated frame")
            try check(q.zeroMarkers == 0 && q.observedFailures == 0 && s.failures == -1, "unverified tracking result")
            try check(q.advice?.contains("1/3") == true && s.trackingWarning == nil, "missing evidence caused alarm")
        }
        try test("rapid pause and restart, stale selection") { logs in
            try logs.write(frame(0, 1), to: logs.laser)
            try logs.write(marker(0, 1, 0) + message(20), to: logs.matches)
            try logs.write(pause(40), to: logs.wine)
            let (old, _) = try logs.review()
            try logs.write(frame(0, 1) + frame(90, 2) + frame(200, 3), to: logs.laser)
            try logs.write(marker(0, 1, 0) + message(20) + marker(90, 2) + marker(200, 3), to: logs.matches)
            try logs.write(pause(40) + line(70, "Scan status changed from 8 to 7") + pause(240), to: logs.wine)
            try check(ScanQuality.recent(base: logs.root, matching: old) == nil, "old snapshot matched a new scan")
            let (s, q) = try logs.review()
            try check(q.complete && q.frames == 2 && q.zeroMarkers == 0 && q.observedFailures == 0,
                      "previous scan leaked into report")
            try check(q.hotspots.isEmpty && q.advice == nil && s.trackingWarning == nil, "old alert persisted")
            try check(s.recentFPS == nil, "extrapolated a short burst")
        }
        try test("worker reordering, duplicate laser rows and a backward clock jump") { logs in
            let rows = [frame(3800, 0), frame(0, 1), frame(520, 3), frame(500, 2), frame(500, 2), frame(1010, 4)]
            try logs.write(rows.joined(), to: logs.laser)
            try logs.write(marker(0, 1) + marker(500, 2) + marker(520, 3) + marker(1010, 4), to: logs.matches)
            try logs.write(pause(1150), to: logs.wine)
            let (s, q) = try logs.review()
            try check(q.complete && q.segments.map(\.frames) == [3, 1], "wrong clock boundary")
            try check(abs((s.recentFPS ?? 0) - 3000 / 1010.0) < 0.00001, "input span was not measured")
        }
        try test("recent rate uses the observed span and drops stale risks") { logs in
            let times = [0, 250, 500, 1500, 2000, 2500, 2900]
            try logs.write(times.enumerated().map { frame($0.element, $0.offset) }.joined(), to: logs.laser)
            let matches = times.enumerated().map { marker($0.element, $0.offset, $0.offset == 2 ? 0 : 5) }.joined()
            try logs.write(message(0) + matches, to: logs.matches)
            let (s, q) = try logs.review()
            try check(abs((s.recentFPS ?? 0) - 3000 / 1400.0) < 0.00001, "used a fixed two-second denominator")
            try check(s.trackingWarning == nil && q.hotspots.first?.second == 0, "stale alert")
            try logs.write(matches + message(2950), to: logs.matches)
            let (risk, _) = try logs.review()
            try check(risk.trackingWarning?.contains("1 条匹配失败消息") == true, "failure-only alert")
            try logs.write(frame(0, 1) + frame(0, 2) + frame(499, 3), to: logs.laser)
            let (short, _) = try logs.review()
            try check(short.recentFPS == nil, "short sampling window")
            try logs.write(frame(0, 1) + frame(900, 2), to: logs.laser)
            let (sparse, _) = try logs.review()
            try check(sparse.recentFPS == nil, "insufficient observations")
        }
        try test("a truncated history stays provisional") { logs in
            try logs.write("", to: logs.laser)
            let file = try FileHandle(forWritingTo: logs.laser)
            try file.seek(toOffset: 24 << 20)
            try file.write(contentsOf: Data(("\n" + frame(0, 1) + frame(900, 2)).utf8))
            try file.close()
            try logs.write(marker(0, 1) + marker(900, 2), to: logs.matches)
            try logs.write(pause(1000), to: logs.wine)
            let (s, q) = try logs.review()
            try check(!s.paused && !q.complete && q.frames == 2 && q.summary.contains("不完整"),
                      "truncated sequence presented as complete")
        }
    }
}
