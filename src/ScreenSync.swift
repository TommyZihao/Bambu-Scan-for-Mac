import Darwin
import Foundation

/// Display evidence only. No device calls, stored requests or cross-poll state.
struct ScreenSync: Equatable, Sendable {
    let requests: Int
    var message: String {
        "Mac 仍在采集，S1 又发来「开始」。如需暂停，请在电脑上点一次「暂停扫描」，不要反复按机身键。"
    }

    private static let clock: DateFormatter = {
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.calendar = Calendar(identifier: .gregorian)
        d.timeZone = .autoupdatingCurrent
        d.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        d.isLenient = false
        return d
    }()

    private static func date(_ text: String) -> Date? {
        guard text.utf8.count == 23, let value = clock.date(from: text),
              clock.string(from: value) == text else { return nil }
        return value
    }

    static func read(base: URL, since: Date?, infrared: InfraredStats?, now: Date = Date()) -> Self? {
        guard let since, let ir = infrared, ir.hasConfirmedLiveMatches,
              ir.state == .scanning, !ir.interrupted, ir.successes >= 2,
              let start = date(ir.start), start >= since, let text = ir.timestamp,
              let match = date(text), match > start, (0...3).contains(now.timeIntervalSince(match)) else { return nil }
        let file = base.appendingPathComponent("Logs/wine.log")
        guard file.path == file.resolvingSymlinksInPath().path else { return nil }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0 else { return nil }
        // Normal polls read just the end. Only a recent inbound request
        // warrants looking back for the original request and capture boundary.
        let size = Int(st.st_size)
        let count = min(size, 128 << 10)
        var tail = Data(count: count)
        guard tail.withUnsafeMutableBytes({ readLogBytes(fd, offset: size - count, into: $0) }),
              recentRequest(tail, start: start, match: match, now: now) else { return nil }
        let bytes = min(size, 2 << 20)
        var history = Data(count: bytes - count)
        if bytes > count {
            guard history.withUnsafeMutableBytes({ readLogBytes(fd, offset: size - bytes, into: $0) }) else { return nil }
        }
        history.append(tail)
        if size > bytes, let lf = history.firstIndex(of: 10) { history = history[(lf + 1)...] }
        guard let result = diagnose(history, since: since, start: start, match: match, now: now) else { return nil }
        var end = stat()
        guard file.path == file.resolvingSymlinksInPath().path, lstat(file.path, &end) == 0,
              st.st_dev == end.st_dev, st.st_ino == end.st_ino, st.st_size == end.st_size,
              st.st_mtimespec.tv_sec == end.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec == end.st_mtimespec.tv_nsec,
              st.st_ctimespec.tv_sec == end.st_ctimespec.tv_sec, st.st_ctimespec.tv_nsec == end.st_ctimespec.tv_nsec
        else { return nil }
        return result
    }

    private struct Request {
        let time: Date
        let message, rpc: UInt64
    }

    // Match the actual inbound callback, including the upstream spelling.
    // Outgoing pushes, ACKs and duplicate parseRequest lines are not requests.
    private static let header = #"^\[([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3})\] "#
    private static let inbound = try! NSRegularExpression(pattern: header +
        #"\[debug\] \[[0-9]{1,10}\] \[KernelDevice\.cpp:OnDeivceEvent:[0-9]{1,6}\] Device receive request msgid=([1-9][0-9]{0,9}), json=\{"id":([1-9][0-9]{0,9}),"jsonrpc":"2\.0","method":"StartScan","params":\{\}\}\r?\z"#)
    private static let key = Data(#""method":"StartScan","params":{}"#.utf8)

    private static func request(_ line: String) -> Request? {
        let text = line as NSString
        guard let m = inbound.firstMatch(in: line, range: NSRange(location: 0, length: text.length)),
              let time = date(text.substring(with: m.range(at: 1))),
              let message = UInt64(text.substring(with: m.range(at: 2))),
              let rpc = UInt64(text.substring(with: m.range(at: 3))) else { return nil }
        return Request(time: time, message: message, rpc: rpc)
    }

    private static func recentRequest(_ bytes: Data, start: Date, match: Date, now: Date) -> Bool {
        guard bytes.last == 10 else { return false }
        var limit = bytes.endIndex
        while let hit = bytes.range(of: key, options: .backwards, in: bytes.startIndex..<limit) {
            limit = hit.lowerBound
            let first = bytes[..<limit].suffix(512)
            let lower = first.lastIndex(of: 10).map { $0 + 1 } ?? first.startIndex
            guard let upper = bytes[limit...].prefix(100).firstIndex(of: 10),
                  let text = String(data: bytes[lower..<upper], encoding: .utf8),
                  let r = request(text) else { continue }
            return r.time > start && r.time < match && (0...15).contains(now.timeIntervalSince(r.time))
        }
        return false
    }

    /// Pure, bounded replay of a verified matching interval. Request numbers
    /// are compared within this call only, never retained or shown.
    static func diagnose(_ data: Data, since: Date, start: Date, match: Date, now: Date) -> Self? {
        guard start >= since, match > start, (0...3).contains(now.timeIntervalSince(match)),
              data.count <= 2 << 20, recentRequest(data.suffix(128 << 10), start: start, match: match, now: now)
        else { return nil }
        var prior: Request?
        // Retain the first request for freshness checks even if the S1 sends
        // more requests while the preview is being replaced by capture.
        var preparation: (origin: Date, transition: Date)?
        var active = false, repeats = 0
        let status = header + #"\[info\] \[[0-9]{1,10}\] \[WorkScan\.cpp:SetScanStatus:[0-9]{1,6}\] Scan status changed from [0-9] to [0-9]\r?\z"#
        return data.withUnsafeBytes { raw -> Self? in
            guard let base = raw.baseAddress else { return nil }
            var pos = 0
            while pos < raw.count, let lf = memchr(base + pos, 10, raw.count - pos) {
                let end = base.distance(to: lf)
                let row = UnsafeRawBufferPointer(rebasing: raw[pos..<end])
                pos = end + 1
                func has(_ key: StaticString) -> Bool { afterLogKey(key, in: row) != nil }
                if has("Device offline.") || has("online=false") || has("Wait scan pause timeout") {
                    if active { return nil }
                    prior = nil
                    preparation = nil
                    continue
                }
                guard let index = afterLogKey(".cpp:", in: row), index < 128,
                      let split = row[index...].prefix(96).firstIndex(of: 58) else { continue }
                let name = String(decoding: row[index..<split], as: UTF8.self)
                switch name {
                case "OnDeivceEvent":
                    if has(#""method":"PauseScan""#) || has(#""method":"SaveScan""#) ||
                        has(#""method":"SyncDeviceStatus""#) {
                        if active { return nil }
                        prior = nil
                        preparation = nil
                        continue
                    }
                    guard has("StartScan") else { continue }
                    guard row.count <= 512, let r = request(String(decoding: row, as: UTF8.self)),
                          r.time <= now else { return nil }
                    if !active {
                        guard r.time < start else { return nil }
                        if let setup = preparation, let p = prior {
                            guard r.time >= setup.transition, r.time >= p.time else { return nil }
                            if r.message == p.message && r.rpc == p.rpc { continue }
                            guard r.message > p.message, r.rpc >= p.rpc else { return nil }
                        }
                        prior = r
                        continue
                    }
                    guard let p = prior, r.time > start, r.time >= p.time else { return nil }
                    if r.message == p.message && r.rpc == p.rpc { continue }
                    // A new transport envelope alone can be a retry. Require
                    // both counters to advance, and a successful match AFTER it.
                    guard r.message > p.message, r.rpc >= p.rpc, r.time < match else { return nil }
                    prior = r
                    // Advance the counters so a retry cannot trigger the
                    // notice, but keep checking later requests in this scan.
                    if r.time.timeIntervalSince(start) < 2 { continue }
                    guard r.rpc > p.rpc else { return nil }
                    repeats += 1
                case "SetScanStatus":
                    guard !active, row.count <= 512 else { return nil }
                    let line = String(decoding: row, as: UTF8.self)
                    guard line.range(of: status, options: .regularExpression) != nil,
                          let time = date(String(line.dropFirst().prefix(23))), time <= start else { return nil }
                    if has("changed from 6 to 7") && time == start {
                        guard let preparation, preparation.transition <= start,
                              preparation.origin >= since,
                              (0...20).contains(start.timeIntervalSince(preparation.origin)) else { return nil }
                        active = true
                    } else if has("changed from 1 to 6") || has("changed from 8 to 6") {
                        if let p = prior, p.time <= time { preparation = (p.time, time) }
                        else { preparation = nil }
                    } else if has("changed from 6 to 6"), let previous = preparation {
                        guard time >= previous.transition, let p = prior, time >= p.time else { return nil }
                        preparation = (previous.origin, time)
                    } else if !has("changed from 6 to 6") {
                        preparation = nil
                        prior = nil
                    }
                case "PauseScan", "OnDeivceStatus":
                    if active { return nil }
                case "SlotPauseScanTaskFinished":
                    if active && (repeats > 0 || !has("scan_status=7") || has("home_blocked=true") ||
                                  (has("error_code=") && !has("error_code=0,"))) { return nil }
                case "NewProject", "NewProjects", "CreateNewProject", "SwitchProject", "CloseProjects",
                     "LoadProject", "OpenProject", "LoadProjectFile", "DestroyProject", "SlotCloseProjectsFinished",
                     "PauseScanForDeviceDisconnect", "SlotDeviceStatusChange", "LogDeviceOnlineFailed",
                     "HandleSyncDeviceStatus", "Disconnect", "Connect", "LogDeviceOnline":
                    if active { return nil }
                    prior = nil
                    preparation = nil
                default: continue
                }
            }
            guard active, repeats > 0, let last = prior, (0...15).contains(now.timeIntervalSince(last.time)) else { return nil }
            return Self(requests: repeats)
        }
    }
}
