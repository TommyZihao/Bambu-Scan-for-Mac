import Foundation
import IOKit

enum Device {
    // Passive enumeration only. Never claim a USB interface or send scanner commands.
    static func status() -> String {
        guard let devices = IOServiceMatching("IOUSBHostDevice") else { return "USB 状态未知" }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, devices, &iterator) == KERN_SUCCESS
            else { return "USB 状态未知" }
        defer { IOObjectRelease(iterator) }
        while true {
            let device = IOIteratorNext(iterator)
            if device == 0 { break }
            defer { IOObjectRelease(device) }
            func number(_ key: String) -> Int64? {
                (IORegistryEntryCreateCFProperty(device, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? NSNumber)?.int64Value
            }
            guard number("idVendor") == 0x39ed, number("idProduct") == 4 else { continue }
            guard let rate = number("UsbLinkSpeed"), rate > 0 else { return "S1 已接入 USB" }
            return rate >= 1_000_000_000 ? "S1 · USB \(rate / 1_000_000_000) Gbps" : "S1 · USB \(rate / 1_000_000) Mbps"
        }
        return "未检测到有线 S1"
    }

    static func advice(status: String, link: LinkState) -> String {
        if link == .online && !status.hasPrefix("S1") {
            return "日志显示已握手，当前未检测到有线 S1，请在软件中核对。"
        }
        if status.hasPrefix("S1 · USB ") {
            let speed = status.dropFirst("S1 · USB ".count).split(separator: " ")
            if speed.count == 2, let value = Int(speed[0]),
               speed[1] == "Mbps" || (speed[1] == "Gbps" && value < 5) {
                return "USB 速率偏低，请用原装线直连 USB 3 接口。"
            }
        } else if status != "S1 已接入 USB" {
            return "可离线处理已有项目，扫描前请连接 S1。"
        }
        switch link {
        case .online: return "设备已握手，可以开始扫描。"
        case .idle: return "已接入 USB，请启动 Bambu Scan。"
        case .offline: return "请确认 S1 已开机，并检查数据线。"
        default: return "已接入 USB，正在等待设备握手。"
        }
    }
}

extension ScanStats {
    var csv: String {
        func value(_ number: Int) -> String { number < 0 ? "" : String(number) }
        let header = "interval_complete,laser_frames,seconds,laser_frames_per_second,peak_markers,match_failure_events,peak_points"
        let row = [complete ? "1" : "0", value(frames), seconds >= 0 ? String(seconds) : "", fps >= 0 ? String(fps) : "",
                   value(markerMax), value(failures), value(pointPeak)]
        return header + "\n" + row.joined(separator:",") + "\n"
    }
}

enum LinkState: String {
    case idle = "尚未启动"
    case waiting = "等待设备握手"
    case online = "设备已在线"
    case offline = "设备未上线"
    case unknown = "等待状态更新"

    private static let marker = Data("[DeviceHomeSync] toolbar device status changed:".utf8)
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.isLenient = false
        return formatter
    }()

    // Read the tail in reverse, normally stopping after the first 64 KiB.
    // A fresh mtime alone does not make a previous session's status current.
    static func load(base: URL, since launch: Date?) -> LinkState {
        guard let launch else { return .idle }
        let file = base.appendingPathComponent("Logs/wine.log")
        guard file.path == file.resolvingSymlinksInPath().path,
              let info = try? file.resourceValues(forKeys:[.isRegularFileKey,.contentModificationDateKey]),
              info.isRegularFile == true, let modified = info.contentModificationDate, modified >= launch,
              let handle = try? FileHandle(forReadingFrom:file) else {return .waiting}
        defer {try? handle.close()}
        do {
            var offset = try handle.seekToEnd()
            let limit: UInt64 = 4 << 20
            let floor = offset > limit ? offset - limit : 0
            var fragment = Data()
            while offset > floor {
                let count = Int(min(64 << 10, offset - floor))
                offset -= UInt64(count)
                try handle.seek(toOffset: offset)
                guard var data = try handle.read(upToCount: count), data.count == count else { return .unknown }
                data.append(fragment)
                // Reassemble a line straddling two reads. Discard unterminated
                // lines and never accept a partial record at the search limit.
                let start = offset == 0 ? 0 : (data.firstIndex(of: 10).map { $0 + 1 } ?? data.count)
                if let state = record(in: data[start...], since: launch) { return state }
                fragment = Data(data.prefix(min(start, 4096)))
            }
            return .unknown
        } catch {return .unknown}
    }

    static func parse(_ data: Data) -> LinkState {
        record(in: data, since: nil) ?? .unknown
    }

    private static func record(in data: Data, since launch: Date?) -> LinkState? {
        guard let end = data.lastIndex(of: 10),
              let match = data.range(of: marker, options: .backwards, in: data.startIndex..<end) else { return nil }
        if let launch {
            let prefix = data[..<match.lowerBound].suffix(512)
            let start = prefix.lastIndex(of: 10).map { $0 + 1 } ?? prefix.startIndex
            let header = String(decoding: prefix[start...], as: UTF8.self)
            guard let range = header.range(of: #"\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}\]"#,
                                           options: .regularExpression),
                  let stamp = clock.date(from: String(header[range].dropFirst().dropLast())) else { return .unknown }
            guard stamp >= launch else { return .waiting }
        }
        let bytes = data[match.upperBound...].prefix(4096)
        guard let lf = bytes.firstIndex(of: 10) else { return .unknown }
        let fields = String(decoding: bytes[..<lf], as: UTF8.self).split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("online=") }
        guard fields.count == 1 else { return .unknown }
        switch fields[0] {
        case "online=true": return .online
        case "online=false": return .offline
        default: return .unknown
        }
    }
}
