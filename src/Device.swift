import Darwin
import Foundation
import IOKit

enum Device {
    // Passive enumeration only. Never claim a USB interface or send scanner commands.
    static func status() -> String { inspect().description }

    /// Registry IDs expire when unplugged. Never store a serial number.
    static func inspect() -> (description: String, attachment: UInt64?) {
        guard let devices = IOServiceMatching("IOUSBHostDevice") else { return ("USB 状态未知", nil) }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, devices, &iterator) == KERN_SUCCESS
            else { return ("USB 状态未知", nil) }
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
            var identifier: UInt64 = 0
            let key = IORegistryEntryGetRegistryEntryID(device,&identifier) == KERN_SUCCESS ? identifier : nil
            guard let rate = number("UsbLinkSpeed"), rate > 0 else { return ("S1 已接入 USB", key) }
            let speed = rate >= 1_000_000_000 ? "S1 · USB \(rate / 1_000_000_000) Gbps" : "S1 · USB \(rate / 1_000_000) Mbps"
            return (speed, key)
        }
        return ("未检测到有线 S1", nil)
    }

    static func advice(status: String, link: LinkState) -> String {
        if link == .online && !status.hasPrefix("S1") {
            return "日志显示已握手，未检测到有线 S1，请核对无线连接。"
        }
        if status.hasPrefix("S1 · USB ") {
            let speed = status.dropFirst("S1 · USB ".count).split(separator: " ")
            if speed.count == 2, let value = Int(speed[0]),
               speed[1] == "Mbps" || (speed[1] == "Gbps" && value < 5) {
                return "USB 速率偏低，请用原装线直连 USB 3 接口。"
            }
        } else if status != "S1 已接入 USB" {
            return "可离线处理。推荐 USB 3 直连，无线连接属实验性功能。"
        }
        switch link {
        case .online: return "软件已握手，请在 Bambu Scan 核对设备和预览。"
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

    fileprivate static let marker = Data("[DeviceHomeSync] toolbar device status changed:".utf8)
    fileprivate static let pauseMarker = Data("Async scan pause finished:".utf8)
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.isLenient = false
        return formatter
    }()

    static func load(base: URL, since launch: Date?) -> LinkState {
        LinkMonitor().recent(base: base, since: launch)
    }

    static func parse(_ data: Data) -> LinkState {
        record(in: data, since: nil) ?? .unknown
    }

    fileprivate static func record(in data: Data, since launch: Date?, through now: Date? = nil) -> LinkState? {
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
            if let now, stamp > now { return .unknown }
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

    // This is a historical UI hint only. Never return .online from a pause.
    // Only inspect complete rows in the bounded, freshly read end of the log.
    fileprivate static func pausedOnline(in data: Data, since: Date, now: Date) -> Date? {
        guard data.last == 10, let hit = data.range(of: pauseMarker, options: .backwards) else { return nil }
        let start = data[..<hit.lowerBound].lastIndex(of: 10).map { $0 + 1 } ?? data.startIndex
        let rows = data[start...].split(separator: 10, omittingEmptySubsequences: false).dropLast()
        let header = #"^\[([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3})\] \[info\] \[[0-9]{1,10}\] \["#
        let callback = header + #"SubWinTools\.cpp:SlotPauseScanTaskFinished:[0-9]{1,6}\] Async scan pause finished: error_code=0, scan_status=8, online=true, home_blocked=false\z"#
        let update = header + #"[A-Za-z0-9_]+\.cpp:[A-Za-z0-9_]+:[0-9]{1,6}\] [^\x00\r\n]+\z"#
        // Normal battery, rendering and project property updates may follow the
        // callback. A connection, scan or project transition ends this hint.
        let invalidator = #"(?i)offline|connect|device[_ ]?online|OnDeivceStatus|DeviceHomeSync|online\s*=|blocked\s*="#
            + #"|fail|error|timeout|scan[_ ](?:status|mode)|SetScanStatus|light_source_mode|Async scan pause"#
            + #"|(?:start|resume|begin|stop|finish|end|reset|cancel|new)[_ ]?scan"#
            + #"|(?:create|new|open|close|load|switch|select|activate|change|remove|import|delete)(?:[_ ]?(?:current|active))?[_ ]?project"#
            + #"|set[_ ]?(?:current|active)[_ ]?project|project[_ ]?(?:chang|switch|clos|open|load|creat|remov|delet)"#
        var pause: Date?
        var last = since
        for row in rows {
            let bytes = row.last == 13 ? row.dropLast() : row
            guard bytes.count <= 4096, let line = String(data: bytes, encoding: .utf8),
                  line.range(of: pause == nil ? callback : update, options: .regularExpression) != nil else { return nil }
            let token = String(line.dropFirst().prefix(23))
            guard let stamp = clock.date(from: token), clock.string(from: stamp) == token,
                  stamp >= last, stamp <= now else { return nil }
            if pause == nil {
                guard now.timeIntervalSince(stamp) <= 30 else { return nil }
                // Reject a delayed older callback logged after a newer event.
                let key = bytes.prefix(24)
                for previous in data[..<start].split(separator: 10)
                    where previous.first == 91 && previous.count >= 25 && previous[previous.startIndex + 24] == 93 {
                    if key.lexicographicallyPrecedes(previous.prefix(24)) { return nil }
                }
                pause = stamp
            } else if line.range(of: invalidator, options: .regularExpression) != nil { return nil }
            last = stamp
        }
        return pause
    }
}

/// Cache only a search with no complete status record. Every online/offline
/// result must come from bytes read this poll, within the original 4 MiB window.
final class LinkMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let onRead: ((Int) -> Void)?
    private var empty: Checkpoint?
    private var attachment: Attachment?

    init(onRead: ((Int) -> Void)? = nil) { self.onRead = onRead }

    private struct Attachment {
        let base: URL
        let launch: Date
        let id: UInt64?
        let checked: Date
        let since: Date
        let pauseSince: Date
    }

    private struct Checkpoint {
        let file: URL
        let launch: Date
        let info: stat
        let fingerprint: Int
        let overlap: Int
        let skips: Int
    }

    private func continuous(_ old: stat, _ new: stat) -> Bool {
        guard old.st_dev == new.st_dev, old.st_ino == new.st_ino else { return false }
        if old.st_size != new.st_size { return new.st_size > old.st_size }
        // Even if the writer restores mtime, an in-place rewrite changes ctime.
        return old.st_mtimespec.tv_sec == new.st_mtimespec.tv_sec &&
            old.st_mtimespec.tv_nsec == new.st_mtimespec.tv_nsec &&
            old.st_ctimespec.tv_sec == new.st_ctimespec.tv_sec &&
            old.st_ctimespec.tv_nsec == new.st_ctimespec.tv_nsec
    }

    private func fingerprint(_ bytes: Data) -> Int {
        var hasher = Hasher()
        bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }

    func recent(base: URL, since launch: Date?, force: Bool = false) -> LinkState {
        lock.lock()
        defer { lock.unlock() }
        return snapshot(base: base, since: launch, through: Date(), force: force, canRetry: true)
    }

    /// Use the last USB observation as a lower bound, not the moment we notice
    /// the change. A handshake can finish between polls. An old online event
    /// must not follow a different USB attachment, even on manual refresh.
    func recent(base: URL, since launch: Date?, usbID: UInt64?, now: Date = Date(),
                force: Bool = false) -> LinkState {
        observation(base: base, since: launch, usbID: usbID, now: now, force: force).state
    }

    // Return the same boundary with the state so a concurrent poll cannot
    // accidentally associate an old connection error with a new attachment.
    func observation(base: URL, since launch: Date?, usbID: UInt64?, now: Date = Date(),
                     force: Bool = false) -> (state: LinkState, since: Date?) {
        let result = observe(base: base, since: launch, usbID: usbID, now: now, force: force, includePause: false)
        return (result.state, result.since)
    }

    /// Only the UI may use pauseOnlineAt, as "online at pause". It identifies
    /// neither a current connection nor its transport. Actions must use state.
    func observationWithPause(base: URL, since launch: Date?, usbID: UInt64?, now: Date = Date(),
                              force: Bool = false) -> (state: LinkState, since: Date?, pauseOnlineAt: Date?) {
        observe(base: base, since: launch, usbID: usbID, now: now, force: force, includePause: true)
    }

    private func observe(base: URL, since launch: Date?, usbID: UInt64?, now: Date, force: Bool,
                         includePause: Bool) -> (state: LinkState, since: Date?, pauseOnlineAt: Date?) {
        lock.lock()
        defer { lock.unlock() }
        guard let launch else {
            attachment = nil
            empty = nil
            return (.idle, nil, nil)
        }
        guard now.timeIntervalSince(launch).isFinite, now >= launch else { return (.unknown, nil, nil) }
        var since = launch
        var pauseSince = launch
        if let previous = attachment, previous.base == base, previous.launch == launch {
            guard now >= previous.checked else { return (.unknown, nil, nil) }
            since = previous.since
            pauseSince = previous.pauseSince
            if previous.id != usbID {
                // Equal timestamps can describe the row already read for the
                // previous attachment. Require a strictly newer status record.
                since = Date(timeIntervalSinceReferenceDate: previous.checked.timeIntervalSinceReferenceDate.nextUp)
                pauseSince = since
            }
        }
        var hint: Date?
        let state = snapshot(base: base, since: since, through: now, force: force, canRetry: true,
                             pauseSince: includePause ? pauseSince : nil) { hint = $0 }
        // Keep a rejection boundary only. Truncating away a disconnect or
        // damaged row must not bring a previously rejected pause back to life.
        pauseSince = hint ?? Date(timeIntervalSinceReferenceDate: now.timeIntervalSinceReferenceDate.nextUp)
        attachment = Attachment(base: base, launch: launch, id: usbID, checked: now, since: since, pauseSince: pauseSince)
        return (state, since, hint)
    }

    private func snapshot(base: URL, since launch: Date?, through now: Date,
                          force: Bool, canRetry: Bool, pauseSince: Date? = nil, onPause: ((Date) -> Void)? = nil) -> LinkState {
        let previous = force ? nil : empty
        empty = nil
        guard let launch else { return .idle }
        let file = base.appendingPathComponent("Logs/wine.log")
        guard file.path == file.resolvingSymlinksInPath().path else { return .waiting }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .waiting }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0 else { return .waiting }
        let mtime = info.st_mtimespec
        let modified = Double(mtime.tv_sec) + Double(mtime.tv_nsec) / 1e9
        guard modified >= launch.timeIntervalSince1970 else { return .waiting }

        var offset = Int(info.st_size)
        var floor = max(0, offset - (4 << 20))
        var boundary: Int?
        let overlap = previous?.overlap ?? 4096
        var nextOverlap = 4096
        var pauseRows = Data()
        // Bound missed records even if a truncate/regrow preserves the exact
        // overlap. At the normal polling interval recheck about once a minute.
        if let previous, previous.file == file, previous.launch == launch, previous.skips < 20,
           continuous(previous.info, info), Int(previous.info.st_size) - overlap > floor {
            boundary = Int(previous.info.st_size) - overlap
        }
        var tail: Int?
        var skips = 0
        var fragment = Data()
        var result: LinkState?
        while offset > floor {
            let remaining = offset - (boundary ?? floor)
            // Keep the entire old anchor in one read, even across a 64 KiB cut.
            let block = 64 << 10
            let count = boundary != nil && remaining <= block + overlap ? remaining : min(block, remaining)
            offset -= count
            var data = Data(count: count)
            let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
            guard n == count else { return .unknown }
            onRead?(n)
            if offset + count == info.st_size {
                if pauseSince != nil {
                    let clip = data.suffix(32 << 10)
                    if clip.range(of: LinkState.pauseMarker) != nil {
                        let begin = clip.count == info.st_size ? clip.startIndex :
                            (clip.firstIndex(of: 10).map { $0 + 1 } ?? clip.endIndex)
                        pauseRows = clip[begin...]
                        // Keep the candidate within the next anchored read.
                        nextOverlap = 32 << 10
                    }
                }
                let suffix = data.suffix(nextOverlap)
                // Re-read at least one newline before any split, unfinished line.
                if suffix.count == nextOverlap && suffix.contains(10) { tail = fingerprint(suffix) }
            }
            if offset == boundary {
                if let previous, fingerprint(data.prefix(overlap)) == previous.fingerprint {
                    floor = offset
                    skips = previous.skips + 1
                }
                boundary = nil
            }
            data.append(fragment)
            // Reassemble split records, discarding partial lines at the search limit.
            let start = offset == 0 ? 0 : (data.firstIndex(of: 10).map { $0 + 1 } ?? data.count)
            result = LinkState.record(in: data[start...], since: launch, through: now)
            if result != nil { break }
            // Allow for the timestamp, marker and up to 4096 field bytes. A
            // damaged, overlong completed record must not expose an older "on".
            fragment = Data(data.prefix(min(start, 8192)))
            if start > fragment.count && data[start - 1] == 10 {
                if data[..<start].range(of: LinkState.marker) != nil { return .unknown }
                fragment.append(10) // A marker split at the seam still sees an overlong row.
            }
        }
        // Revalidate the snapshot after parsing, before publishing any hint.
        var pause: Date?
        if result == nil, let pauseSince, !pauseRows.isEmpty {
            pause = LinkState.pausedOnline(in: pauseRows, since: pauseSince, now: now)
        }
        var current = stat()
        guard file.path == file.resolvingSymlinksInPath().path,
              lstat(file.path, &current) == 0, current.st_mode & S_IFMT == S_IFREG,
              continuous(info, current) else { return .unknown }
        // Battery updates sometimes land mid-read. Read the latest snapshot once,
        // including any newer disconnect, without trusting the previous result.
        if let result {
            if info.st_size == current.st_size { return result }
            guard canRetry else { return .unknown }
            return snapshot(base: base, since: launch, through: now, force: true, canRetry: false)
        }
        if let tail {
            empty = Checkpoint(file: file, launch: launch, info: info, fingerprint: tail, overlap: nextOverlap, skips: skips)
        }
        if info.st_size == current.st_size, let pause { onPause?(pause) }
        return .unknown
    }
}
