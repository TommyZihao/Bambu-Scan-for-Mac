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

    // Only read recent application status messages from the current session.
    static func load(base: URL, since launch: Date?) -> LinkState {
        guard let launch else { return .idle }
        let file = base.appendingPathComponent("Logs/wine.log")
        guard file.path == file.resolvingSymlinksInPath().path,
              let info = try? file.resourceValues(forKeys:[.isRegularFileKey,.contentModificationDateKey]),
              info.isRegularFile == true, let modified = info.contentModificationDate, modified >= launch,
              let handle = try? FileHandle(forReadingFrom:file) else {return .waiting}
        defer {try? handle.close()}
        do {
            let end = try handle.seekToEnd()
            let limit:UInt64 = 4 << 20
            try handle.seek(toOffset: end > limit ? end-limit : 0)
            let data = try handle.read(upToCount:Int(limit)) ?? Data()
            return parse(data)
        } catch {return .unknown}
    }

    static func parse(_ data: Data) -> LinkState {
        let marker = Data("[DeviceHomeSync] toolbar device status changed:".utf8)
        guard let end = data.lastIndex(of:10), end > data.startIndex,
              let match = data.range(of: marker,options:.backwards,in:data.startIndex..<end) else {return .unknown}
        let bytes = data[match.upperBound..<end].prefix(512).prefix(while:{$0 != 10})
        let line = String(decoding:bytes,as:UTF8.self)
        if line.contains("online=false") {return .offline}
        if line.contains("online=true") {return .online}
        return .unknown
    }
}
