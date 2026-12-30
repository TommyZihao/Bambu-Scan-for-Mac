// Offline only. No IOKit or application calls.
// swiftc -swift-version 5 src/Metrics.swift src/Device.swift tests/DeviceTests.swift -o "$TMPDIR/device-tests"
// "$TMPDIR/device-tests"
import Foundation

private let launch = Date(timeIntervalSinceReferenceDate: 600_000_000)

private struct Fixture {
    let root: URL
    let file: URL
    let clock: DateFormatter
    let monitor = LinkMonitor()

    init(_ root: URL) throws {
        self.root = root
        file = root.appendingPathComponent("Logs/wine.log")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = .current
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    }

    func event(_ t: TimeInterval, _ online: Bool = true) -> String {
        let stamp = clock.string(from: launch.addingTimeInterval(t))
        return "[\(stamp)] [DeviceHomeSync] toolbar device status changed: status=1, online=\(online)\r\n"
    }

    func write(_ text: String) throws {
        try Data(text.utf8).write(to: file)
    }

    func poll(_ t: TimeInterval, _ id: UInt64?, session: Date? = launch, force: Bool = false) -> LinkState {
        monitor.recent(base: root, since: session, usbID: id, now: launch.addingTimeInterval(t), force: force)
    }
}

@main
private enum DeviceTests {
    private static func test(_ title: String, _ body: (Fixture) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        try body(Fixture(root))
        print("PASS \(title)")
    }

    static func main() throws {
        try test("old online event does not survive unplug, reinsertion or manual refresh") { f in
            let old = f.event(1)
            try f.write(old)
            precondition(f.poll(2, 100) == .online)
            precondition(f.poll(3, nil) == .waiting)
            precondition(f.poll(6, 101) == .waiting)
            try f.write(old + "new battery event\n")
            precondition(f.poll(9, 101, force: true) == .waiting)
            try f.write(old + f.event(8, false))
            precondition(f.poll(12, 101) == .offline)
            try f.write(old + f.event(8, false) + f.event(13))
            precondition(f.poll(15, 101) == .online)
        }
        try test("replacement between polls, including an exact timestamp tie") { f in
            try f.write(f.event(2))
            precondition(f.poll(2, 100) == .online)
            precondition(f.poll(5, 200) == .waiting)
            precondition(f.poll(6, 200, force: true) == .waiting)
            try f.write(f.event(2.001))
            precondition(f.poll(7, 200) == .online)
            try f.write(f.event(8))
            precondition(f.poll(10, 300) == .online)
            precondition(f.poll(13, 300) == .online)
        }
        try test("wireless evidence is allowed without reusing a wired handshake") { f in
            try f.write(f.event(1))
            precondition(f.poll(2, nil) == .online)
            precondition(f.poll(5, 100) == .waiting)
            try f.write(f.event(6))
            precondition(f.poll(8, 100) == .online)
            precondition(f.poll(11, nil) == .waiting)
            try f.write(f.event(10))
            precondition(f.poll(14, nil) == .online)
        }
        try test("app restart resets the attachment boundary without importing the old session") { f in
            try f.write(f.event(1))
            precondition(f.poll(2, 100) == .online)
            precondition(f.poll(5, 200) == .waiting)
            precondition(f.poll(6, 200, session: nil) == .idle)
            let restarted = launch.addingTimeInterval(7)
            precondition(f.poll(8, 200, session: restarted) == .waiting)
            try f.write(f.event(9))
            precondition(f.poll(10, 200, session: restarted) == .online)
            precondition(f.poll(11, 200, session: launch.addingTimeInterval(10)) == .waiting)
        }
        try test("missing, truncated, malformed, future and rolled-back observations") { f in
            precondition(f.poll(1, 100) == .waiting)
            try f.write(f.event(1.5))
            precondition(f.poll(2, 100) == .online)
            let partial = f.event(3).trimmingCharacters(in: .newlines)
            try f.write(f.event(1.5) + partial)
            precondition(f.poll(5, 200) == .waiting)
            try f.write(f.event(1.5) + partial + "\n")
            precondition(f.poll(6, 200) == .online)
            try f.write(f.event(7).replacingOccurrences(of: "online=true", with: "online=bad"))
            precondition(f.poll(8, 200) == .unknown)
            try f.write(f.event(15))
            precondition(f.poll(9, 200) == .unknown)
            precondition(f.poll(7, 300) == .unknown)
            try f.write(f.event(8))
            precondition(f.poll(12, 300) == .waiting)
            try f.write("unrelated activity\n")
            precondition(f.poll(13, 300) == .unknown)
        }
        try test("late disconnect during a replug read supersedes a fast handshake") { f in
            var append = false
            let link = LinkMonitor { _ in
                guard append else { return }
                append = false
                let stream = try! FileHandle(forWritingTo: f.file)
                try! stream.seekToEnd()
                try! stream.write(contentsOf: Data(f.event(4, false).utf8))
                try! stream.close()
            }
            try f.write(f.event(1))
            precondition(link.recent(base: f.root, since: launch, usbID: 1, now: launch.addingTimeInterval(2)) == .online)
            try f.write(f.event(1) + f.event(3))
            append = true
            precondition(link.recent(base: f.root, since: launch, usbID: 2, now: launch.addingTimeInterval(5)) == .offline)
        }
    }
}
