// Offline workload for LinkEvidence. No scanner, account, or real logs required.
// swiftc -O src/LinkEvidence.swift tools/LinkBench.swift -o build/link-bench
import Foundation

@main enum LinkBench {
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let logs = base.appendingPathComponent("Logs")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let stamp = "2025-01-11 12:00:00.015"
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let start = clock.date(from: stamp)!
        let prefix = "[\(stamp)] [info] [36] ["
        let header = prefix + "KernelDevice.cpp:"
        let discovery = header + "OnDeivceStatus:3067] Device online, online type is 9, and the test follows.\r\n"
        let handshake = discovery + header + "LogDeviceOnline:105] \n>>> connected=true\n>>> blocked=false\n" +
            ">>> license_valid=true\n>>> firmware_valid=true\n" + String(repeating: "=", count: 72) + "\r\n"
        let toolbar = prefix + "SubWinTools.cpp:SlotDeviceStatusChange:100] " +
            "[DeviceHomeSync] toolbar device status changed: status=1, online=true\r\n"
        let filler = String(repeating: prefix + "Device.cpp:Update:112] ordinary sample data\n", count: 65_536)
        let battery = header + "LogDeviceBattery:1000] unchanged\r\n"
        let progress = header + "OnDeivceStatus:2952] status: 1\r\n"
        var mixed = ""
        for i in 1...10_000 {
            let time = clock.string(from: start.addingTimeInterval(Double(i) / 20))
            mixed += (i.isMultiple(of: 5) ? battery : progress).replacingOccurrences(of: stamp, with: time)
        }
        let history = handshake + filler + toolbar
        for (name, input) in [
            ("recent", handshake + String(repeating: battery, count: 16_384)),
            ("history", history + String(repeating: battery, count: 1_024)),
            ("dense", history + String(repeating: battery, count: 10_000)),
            ("mixed", history + mixed)
        ] {
            try Data(input.utf8).write(to: logs.appendingPathComponent("wine.log"))
            var samples: [Double] = []
            for i in 0...7 {
                let begin = DispatchTime.now().uptimeNanoseconds
                let evidence = LinkEvidence.read(base: base, since: start, now: start.addingTimeInterval(501),
                                                 includeWirelessHistory: true)
                let elapsed = DispatchTime.now().uptimeNanoseconds - begin
                precondition(evidence.wirelessHandshake && evidence.connected == true)
                if i > 0 { samples.append(Double(elapsed) / 1_000_000) }
            }
            print(name, String(format: "%.3f ms", samples.sorted()[3]))
        }
    }
}
