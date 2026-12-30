import Foundation

/// Synthetic inputs only. Never call check(), repair(), the installed launcher or USB.
@main enum DiagnosticsTests {
    private static let fm = FileManager.default
    static func main() throws {
        profiles()
        func busy(_ path: String) -> Bool {
            Diagnostics.runningComponent(path, prefix: "/helper/macport-",
                system: "/apps/Bambu.app/Contents/", user: "/user/apps/Bambu.app/Contents/")
        }
        precondition(busy("/helper/macport-0.1.2-hash/wine/bin/wineserver"))
        precondition(busy("/apps/Bambu.app/Contents/MacOS/BambuScanLauncher"))
        precondition(busy("/user/apps/Bambu.app/Contents/Resources/wine/bin/wine"))
        precondition(busy("/test/s1-session-42/wine/bin/wine"))
        precondition(busy("/anything/bambuscan-engine"))
        precondition(!busy("/other/wine/bin/wineserver") && !busy("/helper/other/bin/wine"))
        print("PASS residual Wine, launcher and engine paths versus unrelated Wine")
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        try connection(in: scratch)
        try transaction(in: scratch)
    }

    private static func profiles() {
        let baseline = Diagnostics.Environment(
            system: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0),
            arm: true, metal: true, rosetta: true, memory: 48, free: 24_000_000_000, mac: .verified,
            exe: .verified, original: true, payload: true, copy: .missing, reserved: false)
        func report(_ env: Diagnostics.Environment, busy: Bool = false) -> DiagnosticReport {
            Diagnostics.report(env, busy: busy, usb: "未检测到有线 S1", link: .idle, failed: false, version: "1.2.0")
        }
        let normal = report(baseline)
        precondition(normal.canRepair && normal.recommended == .tuned && normal.repairTitle.contains("准备"))
        precondition(normal.summary.contains("1.2.0") && normal.summary.contains("0.1.2"))
        precondition(normal.summary.contains("01.00.00.50") && normal.summary.contains("48 GiB"))
        precondition(Set(normal.items.map(\.id)).count == normal.items.count)
        precondition(!report(baseline, busy: true).canRepair)
        for ram in [8, 16, 24, 31, 32, 48, 128] {
            var env = baseline
            env.memory = ram
            precondition(report(env).recommended == (ram >= 32 ? .tuned : .safe))
        }
        let invalid: [(inout Diagnostics.Environment) -> Void] = [
            { $0.arm = false }, { $0.system.majorVersion = 25 }, { $0.metal = false }, { $0.rosetta = false },
            { $0.mac = .missing }, { $0.mac = .mismatch }, { $0.exe = .missing }, { $0.exe = .mismatch },
            { $0.original = false }
        ]
        for apply in invalid {
            var env = baseline
            apply(&env)
            let result = report(env)
            precondition(!result.canRepair && result.recommended == .original)
        }
        let fallback: [(inout Diagnostics.Environment) -> Void] = [
            { $0.payload = false }, { $0.reserved = true }, { $0.free = 999_999_999 },
            { $0.free = -1 }, { $0.copy = .unsafe }
        ]
        for apply in fallback {
            var env = baseline
            apply(&env)
            precondition(!report(env).canRepair && report(env).recommended == .safe)
        }
        var env = baseline
        env.copy = .damaged
        precondition(report(env).canRepair && report(env).repairTitle.contains("修复") && report(env).recommended == .safe)
        env.reserved = true
        precondition(!report(env).canRepair)
        env.copy = .ready
        precondition(!report(env).canRepair && report(env).recommended == .tuned)

        let privateText = "/Users/PRIVATE/serial=SN1234 TOKEN project.bspr\n"
        let wireless = Diagnostics.report(env, busy: true, usb: privateText, link: .online, failed: true, version: privateText)
        precondition(wireless.items.first(where: { $0.id == "link" })?.level == .ok)
        precondition(wireless.summary.contains("无线") && !wireless.summary.contains("2E01"))
        precondition(!wireless.summary.contains("PRIVATE") && !wireless.summary.contains("SN1234"))
        precondition(!wireless.summary.contains("TOKEN") && !wireless.summary.contains("bspr"))
        let failed = Diagnostics.report(env, busy: true, usb: "S1 · USB 480 Mbps", link: .offline, failed: true, version: nil)
        precondition(failed.summary.contains("2E01-0001-0005-0010") && failed.summary.contains("直连"))
        let retry = Diagnostics.report(env, busy: true, usb: "S1 · USB 5 Gbps", link: .offline,
                                       failed: true, version: nil, error: .handshake)
        precondition(retry.summary.contains("4295032886") && !retry.summary.contains("2E01"))
        let waiting = Diagnostics.report(env, busy: true, usb: "未检测到有线 S1", link: .waiting, failed: true, version: nil)
        precondition(waiting.summary.contains("热点") && !waiting.summary.contains("直连"))
        for result in [Diagnostics.Discovery.unavailable, .noScanner, .scanning, .found] {
            let visible = Diagnostics.report(env, busy: true, usb: "未检测到有线 S1", link: .waiting,
                                              failed: false, version: nil, discovery: result)
            let row = visible.items.first { $0.id == "wifi" }
            precondition(row != nil && !visible.summary.contains("29") && !visible.summary.contains("SSID"))
            precondition(row?.level == (result == .found || result == .scanning ? .info : .warning))
            let connected = Diagnostics.report(env, busy: true, usb: "未检测到有线 S1", link: .online,
                                                failed: true, version: nil, discovery: result)
            precondition(!connected.items.contains { $0.id == "wifi" || $0.level == .warning })
        }
        print("PASS compatibility, memory thresholds, repair gates, USB/wireless and redacted report")
    }

    private static func connection(in base: URL) throws {
        try fm.createDirectory(at: base.appendingPathComponent("Logs"), withIntermediateDirectories: false)
        let file = base.appendingPathComponent("Logs/wine.log")
        let launch = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .current,
                                    year: 2024, month: 4, day: 18, hour: 12, minute: 0).date!
        let now = launch.addingTimeInterval(25)
        let stamp = "[2024-04-18 12:00:02.140] [info] "
        let error = stamp + "[Connect] GetLastError = 4295294992\n"
        let hex = stamp + "[Connect] failed 2E01-0001-0005-0010\n"
        let recovered = stamp + "[DeviceHomeSync] toolbar device status changed: status=1, online=true\n"
        let hotspot = stamp + "[36] [WirelessConnectFlowController.cpp:HandleConnectFailure:3813] [WirelessConnect] attempt finished, attempt_id: 1, target_sn: PRIVATE, result: 1, error_code: 4295163932\r\n"
        for (text, expected) in [(hotspot, true), (hotspot + recovered, false),
                                 (stamp + "serial=4295163932\n", false),
                                 (hotspot.replacingOccurrences(of: "3932", with: "39320"), false),
                                 (hotspot.replacingOccurrences(of: "HandleConnectFailure", with: "Other"), false)] {
            try Data(text.utf8).write(to: file)
            let status = Diagnostics.recentHints(base: base, since: launch, now: now)
            precondition((status.error == .hotspot) == expected)
        }
        let cases = [(error, true), (hex, true), (String(hex.dropLast()), false), ("Connect 4295294992\n", false),
                     (error + recovered, false), (recovered + error, true), (stamp + "serial=4295294992\n", false),
                     (stamp + "GetLastError 42952949920\n", false), (error.replacingOccurrences(of: "12:00", with: "11:59"), false),
                     (hex.replacingOccurrences(of: "12:00", with: "12:01"), false)]
        for (text, expected) in cases {
            try Data(text.utf8).write(to: file)
            precondition(Diagnostics.recentFailure(base: base, since: launch, now: now) == expected)
        }
        let retry = stamp + "[KernelDevice.cpp:RunConnectDevice:2817] Failed to connect device PRIVATE, GetLastError(): 4295032886\n"
        for (text, expected) in [(retry, true), (retry+recovered, false), (retry+hex, false),
                                 (retry.replacingOccurrences(of: "2886", with: "28860"), false),
                                 (stamp + "unrelated GetLastError(): 4295032886\n", false)] {
            try Data(text.utf8).write(to: file)
            let status = Diagnostics.recentHints(base: base, since: launch, now: now)
            precondition((status.error == .handshake) == expected)
        }
        let list = stamp + "[1224] [DeviceService.cpp:GetAllWifiList:2010] [WirelessDiscovery] GetAllWifiList total_wifi_count: 29, succeeded: true\r\n"
        let empty = stamp.replacingOccurrences(of: ".140", with: ".168") +
            "[36] [WirelessConnectFlowController.cpp:PopulateNearbyDevices:2427] [WirelessDiscovery] nearby page updated, input_count: 0, delivered_count: 0, dialog_visible: true\r\n"
        let found = empty.replacingOccurrences(of: "count: 0", with: "count: 1")
        let failed = list.replacingOccurrences(of: "true", with: "false")
        let nearby: [(String, Diagnostics.Discovery?)] = [
            (list, .scanning), (list + empty, .noScanner), (list + found, .found), (empty, nil),
            (list.replacingOccurrences(of: "29", with: "0") + empty, .unavailable),
            (failed + empty, .unavailable), (list + empty + failed, .unavailable),
            (failed + list + found, .found), (list + empty + recovered, nil),
            (list + empty.replacingOccurrences(of: "dialog_visible: true", with: "dialog_visible: false"), nil),
            (list + empty.replacingOccurrences(of: "00:02", with: "00:20"), nil),
            (list + empty.replacingOccurrences(of: "delivered_count: 0", with: "delivered_count: 1"), nil),
            (String(list.dropLast()), nil), (list + empty + String(repeating: "log\n", count: 66_000), nil)
        ]
        for (text, expected) in nearby {
            try Data(text.utf8).write(to: file)
            precondition(Diagnostics.recentHints(base: base, since: launch, now: now).discovery == expected)
        }
        try Data((list + empty + error).utf8).write(to: file)
        let hints = Diagnostics.recentHints(base: base, since: launch, now: now)
        precondition(hints.failed && hints.discovery == .noScanner)
        let monitor = LinkMonitor()
        _ = monitor.recent(base: base, since: launch, usbID: 11, now: launch.addingTimeInterval(5))
        let replug = monitor.observation(base: base, since: launch, usbID: 12, now: now, force: true)
        let newHints = Diagnostics.recentHints(base: base, since: replug.since, now: now)
        precondition(!newHints.failed && newHints.discovery == nil)
        try Data(hex.replacingOccurrences(of: "00:02", with: "00:21").utf8).write(to: file)
        precondition(Diagnostics.recentHints(base: base, since: replug.since, now: now).failed)
        try Data((list + empty + error).utf8).write(to: file)
        print("PASS attachment-specific wired failure and wireless hint expiry")
        precondition(Diagnostics.recentHints(base: base, since: launch.addingTimeInterval(4), now: now).discovery == nil)
        precondition(Diagnostics.recentHints(base: base, since: launch, now: launch.addingTimeInterval(150)).discovery == nil)
        print("PASS wireless discovery, no networks, missing scanner, pending handshake, recovery and privacy")
        try Data(hex.utf8).write(to: file)
        precondition(!Diagnostics.recentFailure(base: base, since: nil, now: now))
        precondition(!Diagnostics.recentFailure(base: base, since: launch, now: launch.addingTimeInterval(150)))
        try Data((hex + String(repeating: "log\n", count: 66_000)).utf8).write(to: file)
        precondition(!Diagnostics.recentFailure(base: base, since: launch, now: now))
        let other = base.appendingPathComponent("other")
        try Data(error.utf8).write(to: other)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        precondition(!Diagnostics.recentFailure(base: base, since: launch, now: now))
        print("PASS current-session failure, recovery, expiry, partial lines, bounded tail and link refusal")
    }

    private static func transaction(in scratch: URL) throws {
        func folder(_ url: URL) throws {
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        func put(_ text: String, in url: URL) throws {
            try folder(url)
            try Data(text.utf8).write(to: url.appendingPathComponent("payload"))
        }
        func payload(_ url: URL) -> String? {
            try? String(contentsOf: url.appendingPathComponent("payload"), encoding: .utf8)
        }
        func rejected(_ body: () throws -> Void) {
            do { try body(); fatalError("accepted an unsafe change") } catch {}
        }

        let parent = scratch.appendingPathComponent("private")
        try folder(parent)
        let wine = parent.appendingPathComponent("wine")
        let previous = parent.appendingPathComponent("wine.previous")
        let untouched = scratch.appendingPathComponent("unrelated")
        try put("unrelated", in: untouched)
        func publish(_ value: String, replacing: Bool, allowed: Bool = true) throws {
            try Diagnostics.publish(in: parent, replacing: replacing, prepare: { try put(value, in: $0) },
                                    verify: { payload($0) == value }, allowed: { allowed })
        }
        try publish("first", replacing: false)
        precondition(payload(wine) == "first" && !fm.fileExists(atPath: previous.path))
        rejected { try publish("no-overwrite", replacing: false) }
        try publish("second", replacing: true)
        precondition(payload(wine) == "second" && payload(previous) == "first")
        rejected { try publish("third", replacing: true) }
        precondition(payload(wine) == "second" && payload(previous) == "first")
        try fm.removeItem(at: previous)
        rejected { try publish("busy", replacing: true, allowed: false) }
        precondition(payload(wine) == "second" && payload(previous) == "busy")
        try fm.removeItem(at: previous)
        rejected {
            try Diagnostics.publish(in: parent, replacing: true, prepare: { try put("bad", in: $0) },
                                    verify: { _ in false }, allowed: { true })
        }
        precondition(payload(wine) == "second" && payload(previous) == "bad")
        try fm.removeItem(at: previous)
        // A redirected component inside an otherwise real candidate must
        // fail the same path check used by a direct or command-line launch.
        var state: Diagnostics.CopyState?
        rejected {
            try Diagnostics.publish(in: parent, replacing: true, prepare: { candidate in
                try put("redirect", in: candidate)
                try fm.createSymbolicLink(at: candidate.appendingPathComponent("bin"), withDestinationURL: untouched)
            }, verify: { candidate in
                state = Runtime.copyState(candidate, source: untouched)
                return state == .ready
            }, allowed: { true })
        }
        precondition(state == .unsafe && payload(wine) == "second" && payload(untouched) == "unrelated")
        try fm.removeItem(at: previous)
        try fm.createSymbolicLink(at: previous, withDestinationURL: untouched)
        rejected { try publish("unsafe", replacing: true) }
        try fm.removeItem(at: previous)
        try fm.removeItem(at: wine)
        try fm.createSymbolicLink(at: wine, withDestinationURL: untouched)
        rejected { try publish("unsafe", replacing: true) }
        precondition(payload(untouched) == "unrelated")
        print("PASS atomic preparation and repair, one retained slot, busy veto, invalid candidate and symlinks")
    }
}
