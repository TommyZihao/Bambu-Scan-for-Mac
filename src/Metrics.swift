import Foundation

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
    private(set) var recentFPS: Double? = nil
    private(set) var trackingWarning: String? = nil

    var coverageAdvice: String? {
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
            var begin = "", finish = ""
            var first = 0, last = 0
            var ids = [Int: (milliseconds: Int, text: String)]()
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
                    finish = stamp.text
                    last = ms
                }
                if previousID == nil || ms <= first { begin = stamp.text; first = ms }
                previousID = id
                ids[id] = stamp
                return true
            }
            guard !ids.isEmpty else { continue }

            var peak = -1, stopped = false, sawStatus = false
            var resumed = 0
            var currentPause: Bool?
            var disconnectAt: Int?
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
                    if !sawStatus && !(status.from == 8 && status.to == 0) {
                        sawStatus = true
                        stopped = status.from == 7 && status.to != 7 && ms >= last && ms <= last + 5_000
                    }
                    // A quick pause/resume can preserve sequential frame IDs.
                    if status.to == 7 && status.from != 7 && ms <= last {
                        resumed = ms
                        return false
                    }
                }
                if points && ms <= last + 1_100, let n = line.integer(after: " count="),
                   ms >= first - 100 || n == 0 { peak = max(peak, n) }
                return true
            }
            if resumed > first {
                ids = ids.filter { $0.value.milliseconds >= resumed }
                guard let earliest = ids.values.min(by: { $0.milliseconds < $1.milliseconds }) else { continue }
                first = earliest.milliseconds
                begin = earliest.text
            }
            var high = -1, failed = 0, tailFailed = 0, observed = false
            let recentStart = last - 2_000
            var recentFailures = 0
            var markers = [Int: Int]()
            var duplicates = Set<Int>()
            let matches = dir.appendingPathComponent("plugin_match.log")
            let matchRead = tail(matches, root: root, cap: 32 << 20) { line in
                let marker = line.integer(after: "mark_stitch num = ")
                let missed = line.has("mark match fail, code =")
                guard marker != nil || missed, let ms = line.timestamp?.milliseconds else { return true }
                if ms < max(first - 75, resumed) { return false }
                if ms > last + 600 { return true }
                if let n = marker, let id = line.integer(after: "frame id = ") {
                    observed = true
                    if ids[id] != nil {
                        high = max(high, n)
                        if markers.updateValue(n, forKey: id) != nil { duplicates.insert(id) }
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
            // An active writer may have appended a second copy of a result
            // while another frame is still pending. Compare IDs, not counts.
            for id in duplicates { markers[id] = nil }
            let alignedLogs = matchRead && markers.count == ids.count && failed <= ids.count
            // Only a documented disconnect allows a delayed pause in the UI.
            // Such a pause must never qualify for automatic backup.
            let disconnected = (disconnectAt ?? -1) >= max(first, resumed)
            let paused = coverage && pointRead && currentPause == true && (previousTransition ?? first) <= first &&
                (disconnected || (transitionAt ?? Int.max) <= last + 5_000)
            let interrupted = (stopped || paused) && disconnected
            var recentFirst = last, recentFrames = 0, recentZero = 0, zero = 0
            for (id, stamp) in ids {
                let count = markers[id]
                if count == 0 { zero += 1 }
                if stamp.milliseconds >= recentStart {
                    recentFirst = min(recentFirst, stamp.milliseconds)
                    recentFrames += 1
                    if count == 0 { recentZero += 1 }
                }
                observe?(.frame(offsetMS: stamp.milliseconds - first, markers: count))
            }
            let span = last - recentFirst
            let rate = recentFrames >= 3 && span >= 500 ? Double(recentFrames - 1) * 1000 / Double(span) : nil
            let warning: String?
            if recentZero > 0 {
                warning = "近 2 秒有 \(recentZero) 帧未识别到标记点。请减速，让多个标记点同时入镜。"
            } else if recentFailures > 0 {
                warning = "近 2 秒有 \(recentFailures) 条匹配失败消息。若跟踪丢失，请回到已扫位置。"
            } else {
                warning = nil
            }
            return ScanStats(start: begin, end: finish, frames: ids.count,
                             seconds: duration > 0 ? duration : -1,
                             fps: duration > 0 ? Double(ids.count - 1) / duration : -1,
                             markerMax: matchRead ? high : -1,
                             failures: alignedLogs ? failed : -1,
                             pointPeak: pointRead ? peak : -1,
                             complete: stopped && coverage && pointRead && alignedLogs && !interrupted,
                             tailFailures: duration >= 10 && alignedLogs ? tailFailed : -1,
                             matchedMarkers: observed ? markers.count : -1,
                             zeroMarkers: observed ? zero : -1,
                             observedFailures: observed ? failed : -1,
                             paused: paused, interrupted: interrupted, recentFPS: rate, trackingWarning: warning)
        }
        return nil
    }

    /// Require a fresh 7 -> 8 transition from this scan. Always consult the live
    /// log, including on retries, because scanning may have since resumed.
    func backupWindow(base: URL, since: Date, now: Date = Date()) -> ClosedRange<Date>? {
        guard frames > 0, start <= end, !interrupted else { return nil }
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
            // A late disconnect callback can follow the 7 -> 8 transition.
            // Check again before publishing even when the UI has cached it.
            if line.disconnectedPause {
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
        guard file.resolvingSymlinksInPath().path == file.path,
              file.path.hasPrefix(root.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let reader = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? reader.close() }
        do {
            var offset = try reader.seekToEnd()
            let endOffset = offset
            let floor = offset > UInt64(cap) ? offset - UInt64(cap) : 0
            var fragment = Data()
            var hasLF = false
            while offset > floor {
                let count = Int(min(256 * 1024, offset - floor))
                offset -= UInt64(count)
                try reader.seek(toOffset: offset)
                guard var data = try reader.read(upToCount: count), data.count == count else { return false }
                if offset + UInt64(count) == endOffset && data.last != 10 {
                    if requireLineEnd { return false }
                    unfinished?()
                }
                if !fragment.isEmpty { data.append(fragment) }
                let scanning = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                    var end = raw.count
                    var cursor = count
                    while let i = previousLF(raw, before: cursor) {
                        cursor = i
                        if hasLF && i + 1 < end && end - i <= 4096 &&
                            !consume(LogLine(bytes: .init(rebasing: raw[(i + 1)..<end]))) { return false }
                        hasLF = true
                        end = i
                    }
                    if offset == 0 {
                        if hasLF && end > 0 && end <= 4096 { _ = consume(LogLine(bytes: .init(rebasing: raw[0..<end]))) }
                    } else if end <= 4096 {
                        fragment = Data(raw[0..<end])
                    } else {
                        fragment = Data()
                        hasLF = false
                    }
                    return true
                }
                if !scanning { return true }
            }
            return floor == 0
        } catch { return false }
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

/// Parse only the numeric fields used above. Retain no lines, paths, or identifiers.
private struct LogLine {
    let bytes: UnsafeRawBufferPointer
    func after(_ key: StaticString) -> Int? {
        let n = key.utf8CodeUnitCount
        guard n > 0, let start = bytes.baseAddress, bytes.count >= n else { return nil }
        let needle = key.utf8Start
        // Numeric keys end in "=" or "= ". Check that sparse byte first
        // and compare the complete key only at a possible match.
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
    func has(_ key: StaticString) -> Bool { after(key) != nil }
    var disconnectedPause: Bool {
        (has("PauseScanForDeviceDisconnect:") && !has("no disconnect pause needed")) ||
            (has("Async scan pause finished:") && has("scan_status=8, online=false"))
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
    var timestamp: (milliseconds: Int, text: String)? {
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
            return (time, String(decoding: bytes[i..<(i+23)], as: UTF8.self))
        }
        return nil
    }
}
