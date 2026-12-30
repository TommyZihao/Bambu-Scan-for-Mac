import Foundation

@main enum LinkEvidenceTests {
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let logs = base.appendingPathComponent("Logs")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let file = logs.appendingPathComponent("wine.log")
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let stamp = "2025-01-11 12:00:00.015"
        let when = clock.date(from: stamp)!
        func read(_ text: String, since: Date? = nil, now: Date? = nil) -> LinkEvidence {
            try! Data(text.utf8).write(to: file)
            return LinkEvidence.read(base: base, since: since ?? when, now: now ?? when)
        }
        let header = "[\(stamp)] [info] [36] [KernelDevice.cpp:"
        let online = header + "OnDeivceStatus:3067] Device online, online type is 1\r\n"
        let offline = header + "OnDeivceStatus:3070] Device offline.\r\n"
        let end = String(repeating: "=", count: 72) + "\r\n"
        let details = "   ██╗ ██╗\n>>> connected=true\n>>> device_model=test\n>>> blocked=false\n>>> license_valid=true\n>>> firmware_version=test\n>>> firmware_valid=true\n"
        let ok = header + "LogDeviceOnline:105] \n" + details + end
        let fail = header.replacingOccurrences(of: "[info]", with: "[warning]") +
            "LogDeviceOnlineFailed:111] \n>>> reason=test\n>>> connected=false\n>>> blocked=false\n>>> license_valid=false\n>>> firmware_valid=false\n" + end
        let empty = LinkEvidence()
        let success = LinkEvidence(firmware: true, license: true, blocked: false, connected: true, discovered: true)
        precondition(read(online) == LinkEvidence(discovered: true))
        precondition(read(online + ok) == success)
        precondition(read(online + fail) == LinkEvidence(failedAttempts: 1, connected: false, discovered: true))
        var retried = success
        retried.failedAttempts = 2
        precondition(read(online + fail + offline + online + fail + online + ok) == retried)
        precondition(read(fail + ok + offline + online + ok) == success)
        precondition(read(ok + offline) == LinkEvidence(connected: false))
        precondition(read(ok + online) == LinkEvidence(discovered: true))
        precondition(read(ok + fail).firmware == nil)
        precondition(read(ok + fail).license == nil)
        precondition(read(ok.replacingOccurrences(of: "blocked=false", with: "blocked=true")).blocked == true)
        precondition(read(ok.replacingOccurrences(of: "license_valid=true", with: "license_valid=false")).license == false)
        precondition(read(ok.replacingOccurrences(of: "firmware_valid=true", with: "firmware_valid=false")).firmware == false)
        precondition(read(ok, since: when.addingTimeInterval(1), now: when.addingTimeInterval(3)) == empty)
        precondition(read(ok, since: when.addingTimeInterval(-2), now: when.addingTimeInterval(-1)) == empty)
        precondition(LinkEvidence.read(base: base, since: nil) == empty)
        for invalid in [
            String(ok.dropLast()), String(ok.dropLast(end.count)), String(ok.dropLast(end.count + 5)),
            ok.replacingOccurrences(of: end, with: "=" + end),
            ok.replacingOccurrences(of: "valid=true", with: "valid=truex"),
            ok.replacingOccurrences(of: "blocked=false", with: "blocked=0"),
            ok.replacingOccurrences(of: "connected=true", with: "connected=false"),
            ok.replacingOccurrences(of: "firmware_valid=true", with: "unrelated_firmware_valid=true"),
            ok.replacingOccurrences(of: "license_valid=true", with: "license_valid=true\n>>> license_valid=false"),
            ok.replacingOccurrences(of: ">>> firmware_valid=true", with: ""),
            ok.replacingOccurrences(of: ">>> license_valid=true", with: ">>> reason=license_valid=true"),
            ok.replacingOccurrences(of: stamp, with: "2025-02-30 09:01:02.000"),
            ok.replacingOccurrences(of: "Online:105", with: "Online:999"),
            "forged " + ok, ok.replacingOccurrences(of: ">>> blocked", with: "[not a field] >>> blocked"),
            String(offline.dropLast()), String(offline.dropLast(5)), header + "LogDev",
            ok.replacingOccurrences(of: "[info]", with: "[error]")
        ] {
            let state = read(ok + invalid)
            precondition(state.connected != true && state.firmware == nil && state.license == nil && state.blocked == nil)
        }
        let padding = String(repeating: "x", count: 4 << 20) + "\n"
        precondition(read(ok + padding) == empty)
        precondition(read(padding + ok) == success)
        let telemetry = String(repeating: header + "LogDeviceBattery:1000] unchanged\r\n", count: 16_384)
        precondition(read(online + fail + telemetry + ok + telemetry) ==
                     LinkEvidence(firmware: true, license: true, blocked: false,
                                  failedAttempts: 1, connected: true, discovered: true))
        precondition(read(ok + telemetry + offline + telemetry) == LinkEvidence(connected: false))
        precondition(read(ok + telemetry + header + "LogDev") == empty)
        let moved = logs.appendingPathComponent("original")
        try fm.moveItem(at: file, to: moved)
        try fm.createSymbolicLink(at: file, withDestinationURL: moved)
        precondition(LinkEvidence.read(base: base, since: when, now: when) == empty)
        print("LinkEvidenceTests passed")
    }
}
