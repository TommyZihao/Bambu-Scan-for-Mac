import Darwin
import Foundation

/// Fixed-offset reads of a live, potentially rotating file. Never map a file
/// that another process may truncate. The caller reuses one bounded buffer.
func readLogBytes(_ fd: Int32, offset: Int, into bytes: UnsafeMutableRawBufferPointer) -> Bool {
    var pos = 0
    while pos < bytes.count {
        let n = pread(fd, bytes.baseAddress! + pos, bytes.count - pos, off_t(offset + pos))
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        pos += n
    }
    return true
}

/// Snapshot of one contiguous laser sequence. Times are local log timestamps.
/// The rate describes reconstruction input, not aligned frames or display FPS.
/// Unknown numeric values are -1. A complete interval need not be saved to disk.
struct ScanStats: Sendable {
    let start: String
    let end: String
    let frames: Int
    let seconds: Double
    let fps: Double
    let markerMax: Int
    let failures: Int
    let pointPeak: Int
    let complete: Bool
    let tailFailures: Int
    // Partial evidence only. A missing marker row must never imply success.
    private(set) var matchedMarkers = -1
    private(set) var zeroMarkers = -1
    private(set) var observedFailures = -1
    private(set) var paused = false
    private(set) var interrupted = false
    private(set) var pauseFailed = false
    private(set) var recentFPS: Double? = nil
    private(set) var trackingWarning: String? = nil

    var coverageAdvice: String? {
        if pauseFailed { return "暂停操作报错或等待超时。本段不会自动备份，请先在 Bambu Scan 核对扫描与保存状态。" }
        if interrupted { return "设备断开时触发了暂停。请先核对点云并保存项目，助手不会自动备份这段扫描。" }
        guard paused, !complete, frames > 0, matchedMarkers < frames else { return nil }
        if matchedMarkers < 0 {
            return "已暂停，缺少可核对的标记记录。请手动备份并保存项目。"
        }
        return "已暂停，\(matchedMarkers)/\(frames) 帧能核对标记点。请手动备份并保存项目。"
    }

    var advice: String? {
        guard complete, failures > 0 else {return nil}
        if pointPeak == 0 { return "尚未形成点云。请让多个标记点同时入镜，稳定识别后再移动。" }
        if tailFailures > 0 {
            return "末 10 秒有 " + String(tailFailures) + " 次匹配失败。若丢失跟踪，请回到已扫位置，让多个标记点同时入镜。"
        }
        return nil
    }

    /// The monitor must check the same fallback sessions as the parser. A newly
    /// opened session can already have plugin headers but no reconstruction frames.
    static func sessions(root: URL) -> [URL] {
        let fm = FileManager.default
        let logs = root.appendingPathComponent("WinePrefix/drive_c/users")
            .appendingPathComponent(NSUserName()).appendingPathComponent("AppData/Local/BambuScan/Log")
        guard logs.resolvingSymlinksInPath().path == logs.path,
              let children = try? fm.contentsOfDirectory(atPath: logs.path) else { return [] }
        let names = children.filter {
            $0.utf8.count == 15 && $0.utf8.enumerated().allSatisfy { i, c in i == 8 ? c == 95 : (48...57).contains(c) }
        }.sorted(by: >)
        return names.prefix(32).map { logs.appendingPathComponent($0, isDirectory: true) }
    }

    /// Run on a background queue. No polling, process control, or writes here.
    static func recent(base: URL) -> ScanStats? {
        recent(base: base, observe: nil)
    }

    /// Optional single-pass detail for the quality report. Only relative times
    /// leave the parser. A failure message carries no verified frame identity.
    enum Observation: Sendable {
        case frame(offsetMS: Int, markers: Int?)
        case failure(offsetMS: Int)
    }

    static func recent(base: URL, observe: ((Observation) -> Void)?) -> ScanStats? {
        let root = base.resolvingSymlinksInPath()
        for dir in sessions(root: root) {
            let laser = dir.appendingPathComponent("plugin_identify_reconstruct.log")
            var begin = LogTime(), finish = LogTime()
            var first = 0, last = 0
            // Join in place. Avoid keeping a timestamp String, a second hash
            // table and a duplicate-ID set for the entire laser interval.
            var ids = [Int: LaserFrame]()
            var previousID: Int?
            let coverage = tail(laser, root: root, cap: 24 << 20) { line in
                guard line.integer(after: "laser3d num(src) = ") != nil, let id = line.integer(after: "frame id = "),
                      let stamp = line.timestamp else { return true }
                let ms = stamp.milliseconds
                if let prev = previousID {
                    if id == prev && ms == first { return true }
                    // Parallel reconstruction can log adjacent IDs out of order, including
                    // at identical timestamps. Do not split a scan on small local swaps.
                    let shuffled = id > prev && id - prev <= 8 && abs(first - ms) <= 100 && ids[id] == nil
                    if (id >= prev && !shuffled) || ids[id] != nil || first - ms > 1000 || ms > first + 100 { return false }
                }
                if previousID == nil || ms > last {
                    finish = stamp
                    last = ms
                }
                if previousID == nil || ms <= first { begin = stamp; first = ms }
                previousID = id
                ids[id] = LaserFrame(time: stamp)
                return true
            }
            guard !ids.isEmpty else { continue }

            var peak = -1, stopped = false, sawStatus = false
            var resumed = 0
            var currentPause: Bool?
            var disconnectAt: Int?
            var failureAt: Int?
            var exitAt: Int?
            var resumedWithoutFrames = false
            var transitionAt: Int?
            var previousTransition: Int?
            let wine = root.appendingPathComponent("Logs/wine.log")
            let pointRead = tail(wine, root: root, cap: 12 << 20, unfinished: { currentPause = false }) { line in
                let transition = line.has("Scan status changed from ")
                let points = line.has("SlotUpdateScanPointCount:1704]")
                if line.disconnectedPause, let ms = line.timestamp?.milliseconds,
                   ms >= first, ms <= last + 15_000 {
                    disconnectAt = ms
                }
                // The callback may arrive after the 7 -> 8 transition. It may
                // also be written out of order, so use its own event time.
                if line.failedPause, let ms = line.timestamp?.milliseconds,
                   ms >= first, ms <= (exitAt ?? Int.max) {
                    failureAt = max(failureAt ?? ms, ms)
                }
                guard transition || points else { return true }
                let status = transition ? line.scanStatus : nil
                let time = line.timestamp?.milliseconds
                // The newest transition must itself be a pause. An exit can
                // preserve historical statistics without keeping a project open.
                if transition {
                    if currentPause == nil {
                        transitionAt = time
                        currentPause = status?.from == 7 && status?.to == 8 &&
                            time.map { (last...last + 15_000).contains($0) } == true
                    } else if currentPause == true && previousTransition == nil {
                        if status != nil, let time { previousTransition = time }
                        else { currentPause = false }
                    }
                }
                guard status != nil || points, let ms = time else { return true }
                if ms < first - 1_200 { return false }
                if let status {
                    // Leaving an already paused session preserves its historical statistics.
                    // backupWindow still requires the current state to be paused.
                    if status.from == 8 && status.to == 0 {
                        exitAt = ms
                        if let failure = failureAt, failure > ms { failureAt = nil }
                    }
                    if !sawStatus && !(status.from == 8 && status.to == 0) {
                        sawStatus = true
                        stopped = status.from == 7 && status.to != 7 && ms >= last && ms <= last + 5_000
                    }
                    // A quick pause/resume can preserve sequential frame IDs.
                    if status.to == 7 && status.from != 7 {
                        // A second pause with no new frame belongs to an empty
                        // run. It cannot complete the preceding run a second time.
                        if ms > last { resumedWithoutFrames = true; return false }
                        resumed = ms
                        return false
                    }
                }
                if points && ms <= last + 1_100, let n = line.integer(after: " count="),
                   ms >= first - 100 || n == 0 { peak = max(peak, n) }
                return true
            }
            if resumed > first {
                ids = ids.filter { $0.value.time.milliseconds >= resumed }
                guard let earliest = ids.values.min(by: { $0.time.milliseconds < $1.time.milliseconds }) else { continue }
                begin = earliest.time
                first = begin.milliseconds
            }
            var high = -1, failed = 0, tailFailed = 0, observed = false
            let recentStart = last - 2_000
            var recentFailures = 0
            let matches = dir.appendingPathComponent("plugin_match.log")
            let matchRead = tail(matches, root: root, cap: 32 << 20) { line in
                let marker = line.integer(after: "mark_stitch num = ")
                let missed = line.has("mark match fail, code =")
                guard marker != nil || missed, let ms = line.timestamp?.milliseconds else { return true }
                if ms < max(first - 75, resumed) { return false }
                if ms > last + 600 { return true }
                if let n = marker, let id = line.integer(after: "frame id = ") {
                    observed = true
                    if let index = ids.index(forKey: id) {
                        high = max(high, n)
                        ids.values[index].record(markers: n)
                    }
                }
                if missed {
                    observed = true
                    failed += 1
                    if ms >= last - 10_000 { tailFailed += 1 }
                    if ms >= recentStart { recentFailures += 1 }
                    observe?(.failure(offsetMS: ms - first))
                }
                return true
            }
            let duration = Double(last - first) / 1000
            // Only a documented disconnect allows a delayed pause in the UI.
            // Such a pause must never qualify for automatic backup.
            let pauseFailed = !resumedWithoutFrames && (failureAt ?? -1) >= max(first, resumed)
            let disconnected = (disconnectAt ?? -1) >= max(first, resumed)
            let paused = !resumedWithoutFrames && !pauseFailed && coverage && pointRead &&
                currentPause == true && (previousTransition ?? first) <= first &&
                (disconnected || (transitionAt ?? Int.max) <= last + 5_000)
            let interrupted = !resumedWithoutFrames && (stopped || paused) && disconnected
            // Marker-only logs report -3 for fewer than three visible markers.
            // Count distinct aligned frames, never missing or duplicate records.
            var recentLow = 0
            var recentFirst = last, recentFrames = 0, recentZero = 0, zero = 0, aligned = 0
            for frame in ids.values {
                let count = frame.markers
                let stamp = frame.time
                if count != nil { aligned += 1 }
                if count == 0 { zero += 1 }
                if stamp.milliseconds >= recentStart {
                    recentFirst = min(recentFirst, stamp.milliseconds)
                    recentFrames += 1
                    if count == 0 { recentZero += 1 }
                    if count == 1 || count == 2 { recentLow += 1 }
                }
                observe?(.frame(offsetMS: stamp.milliseconds - first, markers: count))
            }
            let alignedLogs = matchRead && aligned == ids.count && failed <= ids.count
            let span = last - recentFirst
            let rate = recentFrames >= 3 && span >= 500 ? Double(recentFrames - 1) * 1000 / Double(span) : nil
            let warning: String?
            if recentZero > 0 {
                warning = "近 2 秒有 \(recentZero) 帧未识别到标记点。请减速，让至少 3 个标记点同时入镜。"
            } else if recentLow >= 3 {
                warning = "近 2 秒有 \(recentLow) 帧只识别到 1 至 2 个标记点。请调整角度，让至少 3 个标记点同时入镜。"
            } else if recentFailures > 0 {
                warning = "近 2 秒有 \(recentFailures) 条匹配失败消息。若跟踪丢失，请回到已扫位置。"
            } else {
                warning = nil
            }
            return ScanStats(start: begin.text, end: finish.text, frames: ids.count,
                             seconds: duration > 0 ? duration : -1,
                             fps: duration > 0 ? Double(ids.count - 1) / duration : -1,
                             markerMax: matchRead ? high : -1,
                             failures: alignedLogs ? failed : -1,
                             pointPeak: pointRead ? peak : -1,
                             complete: stopped && coverage && pointRead && alignedLogs &&
                                !resumedWithoutFrames && !interrupted && !pauseFailed,
                             tailFailures: duration >= 10 && alignedLogs ? tailFailed : -1,
                             matchedMarkers: observed ? aligned : -1,
                             zeroMarkers: observed ? zero : -1,
                             observedFailures: observed ? failed : -1,
                             paused: paused, interrupted: interrupted, pauseFailed: pauseFailed,
                             recentFPS: rate, trackingWarning: warning)
        }
        return nil
    }

    /// Require a fresh 7 -> 8 transition from this scan. Always consult the live
    /// log, including on retries, because scanning may have since resumed.
    func backupWindow(base: URL, since: Date, now: Date = Date()) -> ClosedRange<Date>? {
        guard frames > 0, start <= end, !interrupted, !pauseFailed else { return nil }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.calendar = Calendar(identifier: .gregorian)
        clock.timeZone = .current
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        clock.isLenient = false
        func date(_ text: String) -> Date? {
            guard let value = clock.date(from: text), clock.string(from: value) == text else { return nil }
            return value
        }
        guard let first = date(start), let last = date(end), since <= first, first <= last, last <= now,
              now.timeIntervalSince(last) <= 95 else { return nil }
        let root = base.resolvingSymlinksInPath()
        let wine = root.appendingPathComponent("Logs/wine.log")
        var pause: Date?
        let read = Self.tail(wine, root: root, cap: 12 << 20, requireLineEnd: true) { line in
            // A failure or disconnect can follow the 7 -> 8 transition.
            // Check again before publishing even when the UI has cached it.
            if line.disconnectedPause || line.failedPause {
                guard let stamp = line.timestamp, stamp.text < start else { pause = nil; return false }
            }
            guard line.has("Scan status changed from ") else { return true }
            guard let status = line.scanStatus, let stamp = line.timestamp else { pause = nil; return false }
            if pause != nil {
                // Another transition after the last frame belongs to a different scan.
                if stamp.text > start { pause = nil }
                return false
            }
            guard status.from == 7, status.to == 8, let time = date(stamp.text),
                  time >= last, time <= now, time.timeIntervalSince(last) <= 5,
                  now.timeIntervalSince(time) <= 90 else { return false }
            pause = time
            return true
        }
        guard read, let pause else { return nil }
        return first...pause.addingTimeInterval(15)
    }

    // Long plugin lines are common. Skip 8 bytes at a time, then find
    // the last LF in the matching block. Never load across a chunk boundary.
    @inline(__always)
    private static func previousLF(_ bytes: UnsafeRawBufferPointer, before: Int) -> Int? {
        var index = before
        while index >= 8 {
            // XOR maps LF to zero. A zero byte sets at least one high bit
            // after subtracting 1 from each lane and masking out negative lanes.
            let word = bytes.loadUnaligned(fromByteOffset: index - 8, as: UInt64.self)
            let x = word ^ 0x0a0a0a0a0a0a0a0a
            if (x &- 0x0101010101010101) & ~x & 0x8080808080808080 != 0 { break }
            index -= 8
        }
        while index > 0 {
            index -= 1
            if bytes[index] == 10 { return index }
        }
        return nil
    }

    /// Read complete lines newest first. Ignore an unfinished final line, avoid
    /// mmap of live files, and stop as soon as we have crossed the scan boundary.
    fileprivate static func tail(_ file: URL, root: URL, cap: Int, requireLineEnd: Bool = false,
                                 unfinished: (() -> Void)? = nil,
                                 _ consume: (LogLine) -> Bool) -> Bool {
        var entry = stat(), opened = stat()
        guard file.resolvingSymlinksInPath().path == file.path,
              file.path.hasPrefix(root.path + "/"), lstat(file.path, &entry) == 0,
              entry.st_mode & S_IFMT == S_IFREG else { return false }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_dev == entry.st_dev, opened.st_ino == entry.st_ino, opened.st_size >= 0 else { return false }
        let size = Int(opened.st_size)
        if size == 0 { return true }
        let floor = max(0, size - cap)
        let block = min(256 * 1024, size - floor)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: block + 4096, alignment: 8)
        defer { buffer.deallocate() }
        let base = buffer.baseAddress!
        var offset = size, fragment = 0
        var hasLF = false
        while offset > floor {
            let count = min(block, offset - floor)
            offset -= count
            // Retain the short split record directly after the next read.
            if fragment > 0 && count < block { memmove(base + count, base + block, fragment) }
            guard readLogBytes(fd, offset: offset, into: .init(rebasing: buffer[..<count])) else { return false }
            if offset + count == size && buffer[count - 1] != 10 {
                if requireLineEnd { return false }
                unfinished?()
            }
            let raw = UnsafeRawBufferPointer(start: base, count: count + fragment)
            var end = raw.count, cursor = count
            while let i = previousLF(raw, before: cursor) {
                cursor = i
                if hasLF && i + 1 < end && end - i <= 4096 &&
                    !consume(LogLine(bytes: .init(rebasing: raw[(i + 1)..<end]))) { return true }
                hasLF = true
                end = i
            }
            if offset == 0 {
                if hasLF && end > 0 && end <= 4096 { _ = consume(LogLine(bytes: .init(rebasing: raw[..<end]))) }
            } else if end <= 4096 {
                fragment = end
                memmove(base + block, base, fragment)
            } else {
                fragment = 0
                hasLF = false
            }
        }
        return floor == 0
    }
}

/// One infrared matching observation. The algorithm's index is not a count
/// of saved frames, an estimate of frame loss, or a quality score.
struct SpeckleStatus: Equatable, Sendable {
    let timestamp: String
    let index: Int

    static func recent(base: URL) -> SpeckleStatus? {
        let root = base.resolvingSymlinksInPath()
        for dir in ScanStats.sessions(root: root) {
            let file = dir.appendingPathComponent("plugin_match_speckle.log")
            var latest: SpeckleStatus?
            // At most 32 KiB per candidate. Stop on the first complete success.
            _ = ScanStats.tail(file, root: root, cap: 32 << 10) { line in
                guard let start = line.after("save frame data with main thread, match result=true,"),
                      line.has("[plugin_match_speckle]"), let stamp = line.timestamp else { return true }
                let fields = String(decoding: line.bytes[start...], as: UTF8.self)
                    .split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count == 3,
                      number(fields[0], prefix: "color_image_frame_id:") != nil,
                      let index = number(fields[1], prefix: "alg_success_frame_index:"), index >= 0,
                      number(fields[2], prefix: "save_color_image_index:") != nil else { return true }
                latest = SpeckleStatus(timestamp: stamp.text, index: index)
                return false
            }
            if let latest { return latest }
        }
        return nil
    }

    private static func number(_ field: Substring, prefix: String) -> Int? {
        let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let digits = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard let n = Int(digits), String(n) == digits else { return nil }
        return n
    }
}

private struct LaserFrame {
    let time: LogTime
    // A second observation invalidates this ID, including on later rewrites.
    private var count = -1
    init(time: LogTime) { self.time = time }
    var markers: Int? { count >= 0 ? count : nil }
    mutating func record(markers: Int) { count = count == -1 ? markers : -2 }
}

/// Only materialize display strings for the endpoints, not for every
/// observation. The day ordinal is independent of the current time zone.
private struct LogTime {
    var milliseconds = 0
    var ymd = 0
    var text: String {
        let ms = milliseconds % 86_400_000
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d.%03d",
                      ymd / 10000, ymd / 100 % 100, ymd % 100,
                      ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

/// Numeric keys often end in "=" or "= ". Check that sparse byte first,
/// then compare the complete key only at a possible match.
@inline(__always)
func afterLogKey(_ key: StaticString, in bytes: UnsafeRawBufferPointer) -> Int? {
    let n = key.utf8CodeUnitCount
    guard n > 0, let start = bytes.baseAddress, bytes.count >= n else { return nil }
    let needle = key.utf8Start
    let anchor = needle[n - 1] == 61 ? n - 1 : (n >= 2 && needle[n - 2] == 61 ? n - 2 : 0)
    var cursor = anchor
    let limit = bytes.count - n + anchor + 1
    while cursor < limit,
          let p = memchr(start + cursor, Int32(needle[anchor]), limit - cursor) {
        let i = start.distance(to: UnsafeRawPointer(p)) - anchor
        if memcmp(start + i, needle, n) == 0 { return i + n }
        cursor = i + anchor + 1
    }
    return nil
}

/// Parse only the numeric fields used above. Retain no lines, paths, or identifiers.
private struct LogLine {
    let bytes: UnsafeRawBufferPointer
    func after(_ key: StaticString) -> Int? { afterLogKey(key, in: bytes) }
    func has(_ key: StaticString) -> Bool { after(key) != nil }
    var disconnectedPause: Bool {
        (has("PauseScanForDeviceDisconnect:") && !has("no disconnect pause needed")) ||
            (has("Async scan pause finished:") && has("scan_status=8, online=false"))
    }
    var failedPause: Bool {
        if has("Wait scan pause timeout") { return true }
        guard let start = after("Async scan pause finished:") else { return false }
        // The SDK also uses this callback on a successful start (status 7).
        // Only an explicit non-zero error code constitutes an error here.
        return String(decoding: bytes[start...], as: UTF8.self).split(separator: ",").contains { field in
            let parts = field.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "error_code",
                  let code = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
            return code != 0
        }
    }
    var scanStatus: (from: Int, to: Int)? {
        guard let index = after("Scan status changed from ") else { return nil }
        let fields = String(decoding: bytes[index...], as: UTF8.self).split(whereSeparator: { $0.isWhitespace })
        guard fields.count == 3, fields[1] == "to", let from = Int(fields[0]), let to = Int(fields[2]),
              String(from) == fields[0], String(to) == fields[2], from >= 0, to >= 0 else { return nil }
        return (from, to)
    }
    func integer(after key: StaticString) -> Int? {
        guard let i = after(key) else { return nil }
        var n = 0, j = i
        while j < bytes.count && (48...57).contains(bytes[j]) {
            if j - i >= 15 { return nil }
            n = n * 10 + Int(bytes[j] - 48)
            j += 1
        }
        // A truncated or malformed numeric token is not a valid counter.
        guard j > i else { return nil }
        if j < bytes.count && ![9, 13, 32, 44].contains(bytes[j]) { return nil }
        return n
    }
    var timestamp: LogTime? {
        // A Wine message can have a libusb prefix. A plugin can also prefix
        // its clock with a numeric worker id, e.g. [2024] [2026-...].
        guard bytes.count >= 25 else { return nil }
        for i in 1...(bytes.count - 24) where bytes[i-1] == 91 && bytes[i] == 50 &&
            bytes[i+4] == 45 && bytes[i+7] == 45 && bytes[i+10] == 32 &&
            bytes[i+13] == 58 && bytes[i+16] == 58 && bytes[i+19] == 46 && bytes[i+23] == 93 {
            func digits(_ pos: Int, _ length: Int) -> Int {
                var n = 0
                for p in (i + pos)..<(i + pos + length) {
                    guard (48...57).contains(bytes[p]) else { return -1 }
                    n = n * 10 + Int(bytes[p] - 48)
                }
                return n
            }
            let y = digits(0, 4), m = digits(5, 2), d = digits(8, 2)
            let h = digits(11, 2), min = digits(14, 2), sec = digits(17, 2), ms = digits(20, 3)
            guard y >= 2000, (1...12).contains(m), (1...31).contains(d), (0...23).contains(h),
                  (0...59).contains(min), (0...59).contains(sec), ms >= 0 else { continue }
            let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
            if (m == 2 && d > (leap ? 29 : 28)) || (d == 31 && [4, 6, 9, 11].contains(m)) { continue }
            // Gregorian day ordinal, independent of the reader's current time zone.
            let year = m <= 2 ? y - 1 : y
            let month = m <= 2 ? m + 9 : m - 3
            let days = 365 * year + year / 4 - year / 100 + year / 400 + (153 * month + 2) / 5 + d
            let time = ((days * 24 + h) * 3600 + min * 60 + sec) * 1000 + ms
            return LogTime(milliseconds: time, ymd: y * 10000 + m * 100 + d)
        }
        return nil
    }
}
