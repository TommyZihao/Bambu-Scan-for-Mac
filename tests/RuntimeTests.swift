import Foundation

@main enum RuntimeTests {
    static func main() throws {
        precondition(Profile.recommended(memory: 16) == .safe)
        precondition(Profile.recommended(memory: 31) == .safe)
        precondition(Profile.recommended(memory: 32) == .tuned)
        precondition(Profile.recommended(memory: 48) == .tuned)
        let root = URL(fileURLWithPath:"/test space/独立目录")
        precondition(Runtime.environment(.original,memory:48,path:root).isEmpty)
        precondition(Runtime.environment(.safe,memory:48,path:root) == ["BAMBUSCAN_ASSUME_RAM_GB":"16"])
        precondition(Runtime.environment(.safe,memory:8,path:root) == ["BAMBUSCAN_ASSUME_RAM_GB":"8"])
        precondition(Runtime.environment(.tuned,memory:48,path:root) == [
            "BAMBUSCAN_ASSUME_RAM_GB":"16", "BAMBUSCAN_WINE_ROOT":root.path])
        // Regression against macport 0.1.2's admission formula for a pair of 10 MiB units.
        let unit = 10 * (1 << 20) * 717
        precondition(unit * 2 < (48 << 30) / 3 && unit > (16 << 30) / 3)
        print("PASS three launch profiles and compile budget")

        let on = "[DeviceHomeSync] toolbar device status changed: status=1, online=true, scan_status=0\r\n"
        let off = "[DeviceHomeSync] toolbar device status changed: status=-1, online=false, scan_status=0\r\n"
        precondition(LinkState.parse(Data((off+on).utf8)) == .online)
        precondition(LinkState.parse(Data((on+off+"online=true\n").utf8)) == .offline)
        precondition(LinkState.parse(Data((off+on.dropLast(2)).utf8)) == .offline)
        precondition(LinkState.parse(Data("connected=true\n".utf8)) == .unknown)
        for field in ["not_online=true", "is_online=false", "online=trueish", "online=false0",
                      "note=online=true", "online=true, online=false", "online=1", "online=true other"] {
            let line = on.replacingOccurrences(of: "online=true", with: field)
            precondition(LinkState.parse(Data(line.utf8)) == .unknown)
        }
        let exact = on.replacingOccurrences(of: "online=true", with: "not_online=false, online=true")
        precondition(LinkState.parse(Data(exact.utf8)) == .online)
        precondition(LinkState.load(base:root,since:nil) == .idle)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at:scratch.appendingPathComponent("Logs"),withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:scratch)}
        let log = scratch.appendingPathComponent("Logs/wine.log")
        let launch = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .current,
                                    year: 2024, month: 2, day: 29, hour: 13, minute: 12, second: 34,
                                    nanosecond: 500_000_000).date!
        func record(_ ms: String, _ status: String) -> String {
            "[2024-02-29 13:12:34." + ms + "] [info] [36] [SubWinTools.cpp:SlotDeviceStatusChange:3298] " +
                status.dropLast(2) + ", home_block\r\n"
        }
        func state(_ contents: String) throws -> LinkState {
            try Data(contents.utf8).write(to: log)
            return LinkState.load(base: scratch, since: launch)
        }
        let fresh = record("500", on)
        let stale = record("499", on)
        let left = record("501", off)
        let tests: [(String, LinkState)] = [
            (fresh, .online), (fresh + left, .offline), (stale + "new log message\n", .waiting),
            (stale + left, .offline), (on, .unknown), (fresh + String(left.dropLast(2)), .online),
            ("[2024-02-29 13:12:34.501] [info] unrelated\n" + on, .unknown),
            (fresh.replacingOccurrences(of: "02-29", with: "02-30"), .unknown),
            (fresh.replacingOccurrences(of: "online=true", with: "other_online=true"), .unknown),
            ("[123] " + fresh, .online),
            (fresh + String(repeating: "x", count: 65_480) + "\n", .online),
            (fresh + String(repeating: "log\n", count: 50_000), .online),
            (fresh + String(repeating: "log\n", count: 1 << 20), .unknown)
        ]
        for (contents, expected) in tests {
            let actual = try state(contents)
            precondition(actual == expected, "Device state expected \\(expected), got \\(actual)")
        }
        precondition(LinkState.load(base:scratch,since:Date.distantFuture) == .waiting)
        try fm.moveItem(at: log, to: scratch.appendingPathComponent("other.log"))
        try fm.createSymbolicLink(at: log, withDestinationURL: scratch.appendingPathComponent("other.log"))
        precondition(LinkState.load(base: scratch, since: launch) == .waiting)
        print("PASS exact device fields, launch time, chunk boundaries, read cap and symlink rejection")

        let wired = "S1 · USB 5 Gbps"
        let absent = "未检测到有线 S1"
        precondition(Device.advice(status: absent, link: .idle).contains("离线"))
        precondition(Device.advice(status: absent, link: .online).contains("已握手"))
        precondition(Device.advice(status: wired, link: .waiting).contains("等待"))
        precondition(Device.advice(status: wired, link: .idle).contains("启动"))
        precondition(Device.advice(status: wired, link: .offline).contains("开机"))
        precondition(Device.advice(status: "S1 · USB 480 Mbps", link: .offline).contains("直连"))
        for usb in [wired, absent, "S1 · USB 480 Mbps", "USB 状态未知", "S1 已接入 USB"] {
            for link in [LinkState.idle, .offline, .waiting, .unknown, .online] {
                let text = Device.advice(status: usb, link: link)
                precondition(!text.isEmpty && text.count <= 35 && !text.contains("\n"))
            }
        }
        print("PASS USB speed, offline use and handshake guidance")

        let dummy = ScanStats(start:"PRIVATE",end:"PRIVATE",frames:19,seconds:1.0,fps:18.0,markerMax:0,
                              failures:19,pointPeak:0,complete:true,tailFailures:-1)
        precondition(!dummy.csv.contains("PRIVATE") && dummy.csv.hasSuffix("\n1,19,1.0,18.0,0,19,0\n"))
        precondition(dummy.advice != nil)
        let badURL = scratch.appendingPathComponent("Unknown.app")
        try fm.createDirectory(at:badURL,withIntermediateDirectories:true)
        precondition(!S1Install.verifiedMac(badURL))
        precondition(!Runtime.verifiedBridge(in:badURL))
        do {
            try Runtime.prepare(mac:badURL,at:scratch.appendingPathComponent("forbidden"))
            fatalError("unexpected acceptance of unsigned application")
        } catch is HelperFailure {}
        precondition(!fm.fileExists(atPath:scratch.appendingPathComponent("forbidden").path))
        print("PASS CSV privacy and rejection of unexpected runtime")
    }
}
