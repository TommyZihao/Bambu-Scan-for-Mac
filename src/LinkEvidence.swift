import Darwin
import Foundation

/// Facts from the current kernel handshake, never a substitute for the UI's live link state.
struct LinkEvidence: Equatable, Sendable {
    var firmware: Bool?
    var license: Bool?
    var blocked: Bool?
    var failedAttempts: Int = 0
    var connected: Bool?
    var discovered: Bool = false
    var wirelessHandshake: Bool = false
    var firmwareVersion: String?
    var belowMinimum: Bool?
    var recognizedS1: Bool = false

    static func read(base: URL, since: Date?, now: Date = Date(),
                     includeWirelessHistory: Bool = false,
                     afterRead: (() -> Void)? = nil) -> LinkEvidence {
        guard let since, since <= now, now.timeIntervalSince(since).isFinite else { return Self() }
        let file = base.appendingPathComponent("Logs/wine.log")
        guard file.path == file.resolvingSymlinksInPath().path else { return Self() }
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return Self() }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size > 0 else { return Self() }
        return snapshot(fd, file: file, before: before, since: since, now: now,
                        history: includeWirelessHistory, retry: true, afterRead: afterRead)
    }

    private static func snapshot(_ fd: Int32, file: URL, before: stat, since: Date, now: Date,
                                 history: Bool, retry: Bool, afterRead: (() -> Void)?) -> LinkEvidence {
        var after = stat()
        let size = Int(before.st_size), count = min(size, 4 << 20)
        var data = Data(count: count)
        var offset = size - count
        guard data.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, count, off_t(offset)) }) == count else {
            return Self()
        }
        // A historical handshake can only qualify with a current toolbar row,
        // a complete tail and no newer type-9 discovery inside that tail.
        // Keep the first partial row for reassembly across the 4 MiB boundary.
        if history, offset > 0, data.last == 10, let lf = data.firstIndex(of: 10),
           let live = data.range(of: toolbar, options: .backwards, in: (lf + 1)..<count),
           data.range(of: typeNine, in: (lf + 1)..<live.lowerBound) == nil {
            let extra = min(offset, 8 << 20)
            offset -= extra
            var full = Data(count: extra + count)
            guard full.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, extra, off_t(offset)) }) == extra else {
                return Self()
            }
            full.replaceSubrange(extra..., with: data)
            data = full
        }
        afterRead?()
        guard file.path == file.resolvingSymlinksInPath().path,
              lstat(file.path, &after) == 0, after.st_mode & S_IFMT == S_IFREG,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino else { return Self() }
        // A battery or point-count line may land during the read. Re-read
        // the entire bounded tail once on the same descriptor. No previous
        // "online" result is carried across an append, rotation or disconnect.
        if retry && after.st_size > before.st_size {
            data = Data()
            return snapshot(fd, file: file, before: after, since: since, now: now,
                            history: history, retry: false, afterRead: afterRead)
        }
        guard before.st_size == after.st_size, before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { return Self() }
        let boundary = data.count - count
        var tail = data[boundary...]
        if offset > 0 || boundary > 0 {
            guard let first = tail.firstIndex(of: 10) else { return Self() }
            tail = tail[(first + 1)...]
        }
        if history, boundary > 0,
           let recovered = wirelessHistory(data, tail: tail, truncated: offset > 0, since: since, now: now) {
            return recovered
        }
        return parse(tail, since: since, now: now)
    }

    private static let source = Data("[KernelDevice.cpp:".utf8)
    private static let statusMarker = Data("Device o".utf8)
    private static let reportMarker = Data("LogDeviceOnline".utf8)
    private static let typeNine = Data("] Device online, online type is 9".utf8)
    private static let toolbar = Data("[DeviceHomeSync] toolbar device status changed:".utf8)
    private static let transition = Data("KernelDevice.cpp:OnDeivceSt".utf8)
    private static let telemetry = Data("KernelDevice.cpp:LogDev".utf8)
    private static let authority = Data("SlotDeviceStatusChange:".utf8)
    private static let conflicts = ["online=false", "connected=false", "HandleConnectFailure:",
                                    "PauseScanForDeviceDisconnect:"].map { Data($0.utf8) }
    private static let infoHeader = #"^\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}\] \[info\] \[[0-9]+\] \["#
    private static let separator = String(repeating: "=", count: 72)
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.isLenient = false
        return f
    }()

    private static func rowStart(_ data: Data, before offset: Int) -> Int? {
        let prefix = data[..<offset].suffix(256)
        if let newline = prefix.lastIndex(of: 10) { return newline + 1 }
        return prefix.startIndex == data.startIndex ? data.startIndex : nil
    }

    // The only evidence allowed outside the regular window is one successful
    // type-9 exchange corroborated by a *current* toolbar row. No old retry
    // count, wired discovery or status crosses this boundary.
    private static func wirelessHistory(_ data: Data, tail: Data, truncated: Bool,
                                        since: Date, now: Date) -> Self? {
        guard data.last == 10,
              let live = tail.range(of: toolbar, options: .backwards),
              let hit = data.range(of: typeNine, options: .backwards, in: data.startIndex..<live.lowerBound)
        else { return nil }
        guard let start = rowStart(data, before: hit.lowerBound), start < tail.startIndex,
              !truncated || start > data.startIndex,
              let discovery = String(data: data[start..<hit.lowerBound], encoding: .utf8),
              discovery.range(of: infoHeader + #"KernelDevice\.cpp:OnDeivceStatus:[0-9]+\z"#,
                              options: .regularExpression) != nil,
              let rowStart = rowStart(tail, before: live.lowerBound),
              let rowEnd = tail[live.upperBound...].prefix(4096).firstIndex(of: 10),
              let header = String(data: data[rowStart..<live.lowerBound], encoding: .utf8),
              header.range(of: infoHeader + #"SubWinTools\.cpp:SlotDeviceStatusChange:[0-9]+\] \z"#,
                           options: .regularExpression) != nil,
              let stamp = clock.date(from: String(header.dropFirst().prefix(23))),
              stamp >= since, stamp <= now,
              let body = String(data: data[live.upperBound..<rowEnd], encoding: .utf8)
        else { return nil }
        let fields = body.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard fields.filter({ $0.hasPrefix("online") }) == ["online=true"] else { return nil }
        let evidence = parse(data[start..<rowStart], since: since, now: stamp)
        guard evidence.wirelessHandshake, evidence.firmware == true, evidence.belowMinimum != true, evidence.license == true,
              evidence.blocked == false, evidence.failedAttempts == 0 else { return nil }

        // A fresh handshake would need a fresh discovery. Ambiguous or partial
        // connection transitions supersede this proof, even after a valid row.
        let following = data[hit.upperBound...]
        let later = data[(rowEnd + 1)...]
        guard following.range(of: statusMarker) == nil,
              data[start..<rowStart].range(of: toolbar) == nil,
              later.range(of: authority) == nil,
              !conflicts.contains(where: { following.range(of: $0) != nil }),
              onlyProgress(later, after: stamp, now: now) else { return nil }
        return evidence
    }

    private static let progressLine = try! NSRegularExpression(pattern: infoHeader +
        #"KernelDevice\.cpp:(OnDeivceStatus:[0-9]+\] [^\r\n]*(status: [^\r\n]+|business connected[^\r\n]*)|LogDeviceBattery:[0-9]+\] [^\r\n]+)\r?\z"#)
    private static let progressError = try! NSRegularExpression(pattern: #"(?i)fail|error|offline|disconnect|timeout"#)

    private static func onlyProgress(_ bytes: Data, after stamp: Date, now: Date) -> Bool {
        // Consume the two event types in file order. Searching each stream from
        // its own cursor avoids rescanning to the end when one type is rare.
        var status = bytes.range(of: transition), battery = bytes.range(of: telemetry)
        var latest = stamp
        var pending: String?
        func validate(_ token: String) -> Bool {
            guard let date = clock.date(from: token), date >= latest, date <= now else { return false }
            latest = date
            return true
        }
        while var found = status ?? battery {
            if let battery, battery.lowerBound < found.lowerBound { found = battery }
            guard let start = rowStart(bytes, before: found.lowerBound),
                  let end = bytes[found.upperBound...].prefix(1024).firstIndex(of: 10),
                  let line = String(data: bytes[start..<end], encoding: .utf8) else { return false }
            let range = NSRange(location: 0, length: line.utf16.count)
            guard progressLine.firstMatch(in: line, range: range) != nil,
                  progressError.firstMatch(in: line, range: range) == nil else { return false }

            // ISO field widths and ASCII digits are guaranteed by progressLine.
            // Within one local minute validate ordering directly, then check
            // both endpoints with the original calendar and time bounds.
            let token = String(line.dropFirst().prefix(23))
            guard let tens = token.utf8.dropFirst(17).first, tens <= UInt8(ascii: "5") else { return false }
            if let previous = pending, token.utf8.prefix(16).elementsEqual(previous.utf8.prefix(16)) {
                guard token >= previous else { return false }
            } else {
                if let previous = pending, !validate(previous) { return false }
                guard validate(token) else { return false }
            }
            pending = token
            let rest = found.upperBound..<bytes.endIndex
            if found == status { status = bytes.range(of: transition, in: rest) }
            else { battery = bytes.range(of: telemetry, in: rest) }
        }
        return pending.map(validate) ?? true
    }

    private static func parse(_ bytes: Data, since: Date, now: Date) -> Self {
        var result = Self(), cursor = bytes.startIndex
        var latest = since
        var pendingWireless = false
        while let mark = bytes.range(of: source, in: cursor..<bytes.endIndex) {
            cursor = mark.upperBound
            let rest = bytes[cursor...].prefix(1024)
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            // Filter complete battery and telemetry rows before decoding any strings.
            // Truncated rows still reach the partial-record check below.
            if end < rest.endIndex,
               bytes.range(of: statusMarker, in: cursor..<end) == nil,
               bytes.range(of: reportMarker, in: cursor..<end) == nil { continue }
            let prefix = bytes[..<mark.lowerBound].suffix(128)
            let start = prefix.lastIndex(of: 10).map { $0 + 1 } ?? prefix.startIndex
            let row = String(decoding: bytes[cursor..<end], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if end == rest.endIndex && (row.hasPrefix("OnDeivceStatus") || "OnDeivceStatus".hasPrefix(row)
                || row.hasPrefix("LogDevice") || "LogDevice".hasPrefix(row)) {
                pendingWireless = false
                result = Self()
                continue
            }
            let block = row.hasPrefix("LogDeviceOnline")
            // OnDeivceStatus also logs intermediate progress ("business connected")
            // between discovery and the report. Only a device transition resets it.
            guard block || row.contains("Device online") || row.contains("Device offline") else { continue }
            // Only the next handshake report can consume this discovery.
            // A new status, malformed event or failed report starts over.
            let wireless = pendingWireless
            pendingWireless = false
            let header = String(decoding: bytes[start..<mark.lowerBound], as: UTF8.self)
            guard end < rest.endIndex, start == bytes.startIndex || bytes[start - 1] == 10,
                  header.range(of: #"^\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}\] \[(info|warning|error)\] \[[0-9]+\] \z"#, options: .regularExpression) != nil,
                  let stamp = clock.date(from: String(header.dropFirst().prefix(23))),
                  stamp >= latest, stamp <= now else { result = Self(); continue }
            latest = stamp
            let retries = result.connected == true ? 0 : result.failedAttempts
            if !block {
                if row.range(of: #"^OnDeivceStatus:[0-9]+\] Device online, online type is .+"#, options: .regularExpression) != nil {
                    pendingWireless = row.range(
                        of: #"^OnDeivceStatus:[0-9]+\] Device online, online type is 9(?:, and the [^\r\n]+)?\z"#,
                        options: .regularExpression
                    ) != nil
                    result = Self(failedAttempts: retries, discovered: true)
                } else if row.range(of: #"^OnDeivceStatus:[0-9]+\] Device offline\.\z"#, options: .regularExpression) != nil {
                    result = Self(failedAttempts: retries, connected: false)
                } else { result = Self() }
                continue
            }
            let success = row == "LogDeviceOnline:105]"
            guard success ? header.contains("] [info] [") : row == "LogDeviceOnlineFailed:111]",
                  let report = fields(bytes[(end + 1)...]), report.flags["connected"] == success else {
                result = Self(failedAttempts: retries)
                continue
            }
            if success {
                let values = report.flags
                result = Self(firmware: values["firmware_valid"], license: values["license_valid"],
                              blocked: values["blocked"], failedAttempts: retries,
                              connected: true, discovered: true, wirelessHandshake: wireless,
                              firmwareVersion: report.version, belowMinimum: report.below,
                              recognizedS1: report.s1)
            } else {
                // An unsuccessful connection often reports default false values for these checks.
                result = Self(failedAttempts: retries + 1, connected: false, discovered: result.discovered)
            }
        }
        return result
    }

    private struct Report {
        let flags: [String: Bool]
        var version: String?
        var below: Bool?
        var s1: Bool
    }

    private static func fields(_ bytes: Data) -> Report? {
        var version: String?, below: Bool?, s1 = false
        var seen = Set<String>()
        var values = [String: Bool]()
        var cursor = bytes.startIndex
        for _ in 0..<32 {
            let window = bytes[cursor...].prefix(1024)
            guard let end = window.firstIndex(of: 10) else { return nil }
            var line = bytes[cursor..<end]
            cursor = end + 1
            if line.last == 13 { line = line.dropLast() }
            guard let row = String(data: line, encoding: .utf8) else { return nil }
            if row == separator {
                return values.count == 4 ? Report(flags: values, version: version, below: below, s1: s1) : nil
            }
            // The native logger draws a six-line box banner before the fields.
            if values.isEmpty && !row.isEmpty && row.unicodeScalars.allSatisfy({
                $0.value == 32 || (0x2500...0x259F).contains($0.value)
            }) { continue }
            guard row.hasPrefix(">>> "), let equals = row.firstIndex(of: "=") else { return nil }
            let name = String(row[..<equals].dropFirst(4))
            switch name {
            case "device_model", "firmware_version", "firmware_below_minimum":
                guard seen.insert(name).inserted else { return nil }
                let value = String(row[row.index(after: equals)...])
                if name == "firmware_version" {
                    if value.range(of: #"^[0-9]{2}(\.[0-9]{2}){3}\z"#, options: .regularExpression) != nil {
                        version = value
                    }
                } else if name == "device_model" {
                    s1 = ["Bambu Lite", "Bambu Lab S1", "S1"].contains(value)
                } else {
                    guard let flag = Bool(value) else { return nil }
                    below = flag
                }
            case "reason", "current_status":
                continue
            case "connected", "firmware_valid", "license_valid", "blocked":
                guard values[name] == nil, let value = Bool(String(row[row.index(after: equals)...])) else { return nil }
                values[name] = value
            default: return nil
            }
        }
        return nil
    }
}
