// swiftc -swift-version 5 src/Metrics.swift tests/SpeckleTests.swift -o "$TMPDIR/speckle-tests"
// "$TMPDIR/speckle-tests"
import Foundation

private let first = "2032-02-29 12:00:00.008"
private let last = "2032-02-29 12:00:02.942"

private func record(_ time: String, index: String, result: String = "true") -> String {
    "[28] [\(time)] [plugin_match_speckle] [info] [plugin_match_speckle.cpp:701] " +
    "save frame data with main thread, match result=\(result), color_image_frame_id:184, " +
    "alg_success_frame_index:\(index),save_color_image_index:-1\r\n"
}

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

@main
private enum SpeckleTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let logs = root.appendingPathComponent("WinePrefix/drive_c/users")
            .appendingPathComponent(NSUserName()).appendingPathComponent("AppData/Local/BambuScan/Log")
        let session = logs.appendingPathComponent("20320229_120000")
        let file = session.appendingPathComponent("plugin_match_speckle.log")
        let hit = record(first, index: "0")
        let zero = SpeckleStatus(timestamp: first, index: 0)
        let next = record(last, index: "37")
        let latest = SpeckleStatus(timestamp: last, index: 37)
        func write(_ text: String, to target: URL? = nil) throws {
            try Data(text.utf8).write(to: target ?? file)
        }
        func expect(_ expected: SpeckleStatus?, _ reason: String, line: Int = #line) throws {
            guard SpeckleStatus.recent(base: root) == expected else {
                throw Failure(description: "SpeckleTests line \(line): \(reason)")
            }
        }

        try expect(nil, "empty root")
        try fm.createDirectory(at: session, withIntermediateDirectories: true)
        try write(hit, to: session.appendingPathComponent("plugin_match.log"))
        try expect(nil, "blue laser log treated as speckle data")
        try write("")
        try expect(nil, "empty input")
        try write(record(first, index: "0", result: "false"))
        try expect(nil, "failed match")
        try write(hit)
        try expect(zero, "first index changed to frame count")
        print("PASS empty input, separate plugin logs and zero index")

        try write(hit + next.trimmingCharacters(in: .newlines))
        try expect(zero, "unterminated last record")
        try write(hit + next + record(last, index: "38", result: "false"))
        try expect(latest, "latest failure hid the preceding success")
        try write(record(first, index: "70") + next.replacingOccurrences(of: "\r\n", with: "\n"))
        try expect(latest, "returned maximum index rather than latest record")
        try write(hit + next.replacingOccurrences(of: ",save_color_image_index:-1", with: ",save_color_image_index:"))
        try expect(zero, "truncated payload accepted")
        print("PASS incomplete writes, failed tail and latest successful index")

        for token in ["", "-1", "+2", "12bad", "2.5", String(repeating: "9", count: 40)] {
            try write(record(last, index: token))
            try expect(nil, "malformed or negative algorithm index")
        }
        try write([record("2032-02-30 12:00:00.001", index: "1"),
                   record(last, index: "1", result: "trueish"),
                   next.replacingOccurrences(of: "[plugin_match_speckle]", with: "[plugin_match]"),
                   next.replacingOccurrences(of: "alg_success_frame_index:", with: "other_index:"),
                   next.replacingOccurrences(of: "save frame data with main thread", with: "status"),
                   String(repeating: "v", count: 4200) + next].joined())
        try expect(nil, "invalid date, source, result, field or long line")
        try write(hit + String(repeating: "unrelated row\n", count: 3000))
        try expect(nil, "exceeded the bounded tail")
        print("PASS malformed rows and bounded input")

        try write(hit)
        let recent = logs.appendingPathComponent("20320229_120002")
        try fm.createDirectory(at: recent, withIntermediateDirectories: true)
        let newLog = recent.appendingPathComponent(file.lastPathComponent)
        try write(record(last, index: "1", result: "false"), to: newLog)
        try expect(zero, "earlier successful session missed")
        try write(next, to: newLog)
        try expect(latest, "newer session ignored")
        let external = root.appendingPathComponent("fixture")
        try fm.moveItem(at: newLog, to: external)
        try fm.createSymbolicLink(at: newLog, withDestinationURL: external)
        try expect(zero, "followed a linked file")
        try fm.removeItem(at: recent)
        let alternate = root.appendingPathComponent("alternate")
        try fm.createDirectory(at: alternate, withIntermediateDirectories: true)
        try write(next, to: alternate.appendingPathComponent(file.lastPathComponent))
        try fm.createSymbolicLink(at: recent, withDestinationURL: alternate)
        try expect(zero, "followed a linked directory")
        print("PASS session fallback and linked file or directory rejection")
    }
}
