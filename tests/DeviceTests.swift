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

    func row(_ t: TimeInterval, _ message: String) -> String {
        "[\(clock.string(from: launch.addingTimeInterval(t)))] [info] [36] \(message)\r\n"
    }

    func pause(_ t: TimeInterval) -> String {
        row(t, "[SubWinTools.cpp:SlotPauseScanTaskFinished:4143] Async scan pause finished: " +
            "error_code=0, scan_status=8, online=true, home_blocked=false")
    }

    func sample(_ t: TimeInterval, _ id: UInt64? = nil, session: Date? = launch, force: Bool = false)
        -> (state: LinkState, since: Date?, pauseOnlineAt: Date?) {
        monitor.observationWithPause(base: root, since: session, usbID: id, now: launch.addingTimeInterval(t), force: force)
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
        try test("long scan pause is fresh display evidence only, including incremental and forced polls") { f in
            let longScan = String(repeating: "unrelated\n", count: 420_000)
            let updates = String(repeating: f.row(4, "[SubWinHomeDeviceStatus.cpp:UpdateBatteryEta:20] updated"), count: 75)
                + f.row(4, "[ProjectService.cpp:SetProjectProperty:12] updated")
                + f.row(5, "[RenderTool.cpp:ReplaceSpecklePointDataInRenderNodesEx:123] updated")
            try f.write(f.event(1) + longScan + f.pause(3) + updates)
            let stamp = launch.addingTimeInterval(3)
            for t in [5.0, 8, 11, 33] {
                let result = f.sample(t, force: t == 11)
                precondition(result.state == .unknown && result.since == launch && result.pauseOnlineAt == stamp)
            }
            precondition(f.sample(33.001).pauseOnlineAt == nil)
            precondition(f.poll(34, nil) == .unknown)
            precondition(LinkState.load(base: f.root, since: launch) == .unknown)
        }
        try test("any toolbar record takes precedence, including offline and malformed status") { f in
            for (event, state) in [(f.event(1), LinkState.online), (f.event(2, false), .offline),
                                   (f.event(-1), .waiting), (f.event(2).replacingOccurrences(of: "true", with: "x"), .unknown)] {
                try f.write(event + f.pause(3))
                let result = LinkMonitor().observationWithPause(base: f.root, since: launch, usbID: nil, now: launch.addingTimeInterval(5))
                precondition(result.state == state && result.pauseOnlineAt == nil)
            }
            try f.write(f.pause(3) + f.event(4, false))
            let offline = f.sample(5)
            precondition(offline.state == .offline && offline.pauseOnlineAt == nil)
        }
        try test("pause does not cross a USB replacement, a clock rollback or a new app session") { f in
            try f.write(f.pause(2))
            precondition(f.sample(2, 10).pauseOnlineAt != nil)
            precondition(f.sample(3, 11, force: true).pauseOnlineAt == nil)
            try f.write(f.pause(4))
            precondition(f.sample(5, 11).pauseOnlineAt != nil)
            precondition(f.sample(4, 11).pauseOnlineAt == nil)
            precondition(f.sample(6).pauseOnlineAt == nil)
            try f.write(f.pause(7))
            precondition(f.sample(8).pauseOnlineAt != nil)
            precondition(f.sample(9, session: nil).pauseOnlineAt == nil)
            precondition(f.sample(11, session: launch.addingTimeInterval(10)).pauseOnlineAt == nil)
            try f.write(f.pause(15))
            precondition(f.sample(14, session: launch.addingTimeInterval(10)).pauseOnlineAt == nil)
        }
        try test("pause rejects incomplete, forged, duplicate, malformed and negative fields") { f in
            let valid = f.pause(3)
            let stamp = f.clock.string(from: launch.addingTimeInterval(3))
            let bad = [("SubWinTools.cpp", "Other.cpp"), ("SlotPauseScanTaskFinished", "Other"),
                       ("4143", "not-a-line"), ("[info]", "[error]"), ("[36]", "[-1]"),
                       ("error_code=0", "error_code=1"), ("scan_status=8", "scan_status=7"),
                       ("online=true", "online=false"), ("online=true", "not_online=true"),
                       ("online=true", "online=false, online=true"), ("home_blocked=false", "home_blocked=true"),
                       (", home_blocked=false", ""), ("home_blocked=false", "home_blocked=false trailing"),
                       (stamp, "2026-02-31 01:02:03.456"), (stamp, stamp + "0"), ("\r\n", "")]
            for (key, replacement) in bad {
                try f.write(f.pause(2) + valid.replacingOccurrences(of: key, with: replacement))
                let result = LinkMonitor().observationWithPause(base: f.root, since: launch, usbID: nil, now: launch.addingTimeInterval(4))
                precondition(result.state == .unknown && result.pauseOnlineAt == nil, key)
            }
        }
        try test("later disconnect, failure, new scan or project, truncation and time reversal cancel the hint") { f in
            let valid = f.pause(3)
            let invalidators = ["[KernelDevice.cpp:OnDeivceStatus:132] Device offline.",
                                "[KernelDevice.cpp:LogDeviceOnlineFailed:111] failed",
                                "[WirelessConnectFlowController.cpp:HandleConnectFailure:12] retry",
                                "[SubWinTools.cpp:PauseScanForDeviceDisconnect:12] lost",
                                "[WorkScan.cpp:SetScanStatus:1571] Scan status changed from 8 to 7",
                                "[Scan.cpp:StartScan:10] started", "[Scan.cpp:Configure:10] scan_mode 4",
                                "[ProjectService.cpp:SwitchProject:12] switched",
                                "[ProjectService.cpp:LoadProject:13] updated", "[Scan.cpp:Wait:4] Wait scan pause timeout"]
            let battery = "[SubWinHomeDeviceStatus.cpp:UpdateBatteryEta:12] updated"
            let damaged = [valid + "partial", valid + "broken\n", valid + f.row(2, battery),
                           f.row(4, battery) + valid, valid + f.row(6, battery),
                           valid + f.row(4, battery).replacingOccurrences(of: "[info]", with: "[error]")]
            for text in damaged + invalidators.map({ valid + f.row(4, $0) }) {
                try f.write(text)
                let result = LinkMonitor().observationWithPause(base: f.root, since: launch, usbID: nil, now: launch.addingTimeInterval(5))
                precondition(result.state == .unknown && result.pauseOnlineAt == nil)
            }
            try f.write(valid)
            precondition(f.sample(3).pauseOnlineAt != nil)
            try f.write(valid + f.row(4, invalidators[0]))
            precondition(f.sample(5).pauseOnlineAt == nil)
            try f.write(valid)
            precondition(f.sample(6, force: true).pauseOnlineAt == nil)
        }
        try test("growth during the hint read never publishes a stale pause") { f in
            try f.write(f.pause(3))
            var append = true
            let monitor = LinkMonitor { _ in
                guard append else { return }
                append = false
                let stream = try! FileHandle(forWritingTo: f.file)
                try! stream.seekToEnd()
                try! stream.write(contentsOf: Data(f.event(4, false).utf8))
                try! stream.close()
            }
            let result = monitor.observationWithPause(base: f.root, since: launch, usbID: nil, now: launch.addingTimeInterval(5))
            precondition(result.pauseOnlineAt == nil)
            let next = monitor.observationWithPause(base: f.root, since: launch, usbID: nil, now: launch.addingTimeInterval(6))
            precondition(next.state == .offline && next.pauseOnlineAt == nil)
        }
        try test("an appended pause survives a short anchor, but an older pause cannot return after truncation") { f in
            let prefix = String(repeating: "unrelated\n", count: 5000)
            try f.write(prefix)
            precondition(f.sample(1).pauseOnlineAt == nil)
            let stream = try FileHandle(forWritingTo: f.file)
            try stream.seekToEnd()
            try stream.write(contentsOf: Data((f.pause(2) + f.pause(3)).utf8))
            try stream.close()
            precondition(f.sample(4).pauseOnlineAt == launch.addingTimeInterval(3))
            precondition(f.sample(5).pauseOnlineAt == launch.addingTimeInterval(3))
            try f.write(prefix + f.pause(2))
            precondition(f.sample(6, force: true).pauseOnlineAt == nil)
            try f.write(f.pause(7) + String(repeating: f.row(8, "[KernelDevice.cpp:LogDeviceBattery:100] ok"), count: 500))
            precondition(f.sample(9).pauseOnlineAt == nil)
        }
    }
}
