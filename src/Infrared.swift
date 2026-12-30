import Darwin
import Foundation

enum InfraredState: String, Sendable {
    case scanning, pausing, paused, ended
}

/// Display-only. Historical pauses cannot supply an InfraredStats, a backup
/// trigger, a project selection window, or a live scanner state.
struct MatchingRound: Equatable, Sendable {
    let start: String
    let combined, alternateLines: Bool
    let seconds: Double
    let rate: Double?
    let failures, peak: Int
    let interrupted: Bool
    let silent: Double?
    let longGaps, longestGapMS, peakFailures: Int
}

/// Counts are observations in the matching log, never saved frames or an
/// inference from an algorithm index. Missing counters use -1.
struct InfraredStats: Equatable, Sendable {
    let start, end: String
    let timestamp: String?
    let index, successes, failures, pointPeak: Int
    /// Gaps between main-thread result messages, including failures. No
    /// estimate of camera FPS or packet loss. A long gap is strictly > 200 ms.
    let longGaps, longestGapMS, peakFailures: Int
    /// A reliable matching stream without simultaneous laser input, including
    /// the combined mode. This is a display hint and never authorizes backup.
    let hasConfirmedLiveMatches: Bool
    var canReuseBlueHistory: Bool { hasConfirmedLiveMatches && !combined }
    /// Only a successful, explicitly offline pause acknowledgement sets this.
    let interrupted: Bool
    /// Blue-light hybrid results are display-only. Keep the cross-only CSV
    /// label only when no other verified line setting occurred in this run.
    let combined, alternateLines: Bool
    /// Time since the last result of either kind. An interrupted pause freezes
    /// this at the first observed offline event or pause request.
    let silentSeconds: Double?
    /// Pending pause time is a separate clock. Waiting for the callback
    /// cannot extend an input gap observed before requesting the pause.
    let pendingPauseSeconds: Int?
    let seconds: Double
    let rate, recentRate: Double?
    let state: InfraredState
    let warning: String?
    let complete: Bool
    let priorRounds: [MatchingRound]
    let pauseFailed: Bool
    fileprivate let began: Date
    fileprivate let confirmed: Date?
    fileprivate let session: String
    var identity: String { start }
    var paused: Bool { state == .paused }
    // An earlier confirmed pause can remain in a comparison after the user
    // finishes a project. It must not make the project eligible for backup.
    var hasPauseRecord: Bool { confirmed != nil }
    var isActive: Bool { state == .scanning || state == .pausing }

    var csv: String {
        let header = "state,interval_complete,seconds,success_messages,failure_messages,success_messages_per_second,peak_points"
        func count(_ n: Int) -> String { n < 0 ? "" : String(n) }
        let row = [state.rawValue, complete ? "1" : "0", String(seconds), count(successes),
                   count(failures), rate.map { String($0) } ?? "", count(pointPeak)]
        return header + "\n" + row.joined(separator: ",") + "\n"
    }

    /// Separate export so existing scripts can keep reading --infrared unchanged.
    var cadenceCSV: String {
        let values = [longGaps, longestGapMS, peakFailures].map { $0 < 0 ? "" : String($0) }
        let extra = ["main_gaps_over_200_ms,longest_main_gap_ms,peak_consecutive_failures",
                     values.joined(separator: ",")]
        return zip(csv.split(separator:"\n"), extra).map { String($0) + "," + $1 + "\n" }.joined()
    }

    /// Recheck fresh source files before each backup, including delayed retries.
    func backupWindow(base: URL, since launch: Date, now: Date = Date()) -> ClosedRange<Date>? {
        guard complete, paused, !interrupted, !combined, let confirmed, launch <= began,
              (0...90).contains(now.timeIntervalSince(confirmed)),
              let fresh = InfraredMonitor().recent(base: base, since: launch, now: now, force: true),
              fresh.complete, fresh.paused, fresh.session == session,
              fresh.began == began, fresh.confirmed == confirmed, fresh.end == end,
              fresh.timestamp == timestamp, fresh.index == index,
              fresh.successes == successes, fresh.failures == failures else { return nil }
        return began...confirmed.addingTimeInterval(15)
    }
}

struct InfraredBackupTrigger {
    private var latest: String?
    private var consumed = false

    mutating func update(_ stats: InfraredStats?, enabled: Bool, running: Bool) -> Bool {
        guard enabled && running else { self = Self(); return false }
        guard let stats else { return false }
        if let latest, stats.start < latest { return false }
        let first = latest == nil
        if latest != stats.start {
            latest = stats.start
            // A previously paused scan must not become eligible merely because
            // a delayed plugin write completed after opening the assistant.
            consumed = first && !stats.isActive
        }
        guard !consumed, stats.paused, stats.complete, !stats.interrupted, !stats.combined else { return false }
        consumed = true
        return true
    }
}

/// One monitor per polling queue. An unchanged file only needs metadata.
/// Appends re-read a small boundary, while backup checks always start cold.
final class InfraredMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let clock = IRClock()
    private var wine = IRStream(IRScan())
    private var matches = IRStream(IRMatchLog())
    private var laser = IRStream(IRLaser())

    func recent(base: URL, since launch: Date?, now: Date? = nil, force: Bool = false) -> InfraredStats? {
        lock.lock()
        defer { lock.unlock() }
        let root = base.resolvingSymlinksInPath()
        let floor = launch.map(IRClock.milliseconds) ?? 0
        let refresh = clock.updateZone() || force
        let readWine = wine.read(root.appendingPathComponent("Logs/wine.log"), cap: 12 << 20,
                        key: floor, force: refresh, initial: IRScan()) { value, line in
            value.consume(line, clock: self.clock, floor: floor)
        }
        guard readWine else { return nil }
        let scan = wine.value
        guard let start = scan.begin, start >= floor,
              scan.infrared || scan.combined else { return nil }
        let folders = ScanStats.sessions(root: root)
        guard let dir = folders.first,
              dir.path == dir.resolvingSymlinksInPath().path,
              let session = clock.session(dir.lastPathComponent), session <= start,
              session >= (floor / 1000) * 1000 else { return nil }
        let laserFile = dir.appendingPathComponent("plugin_identify_reconstruct.log")
        let matcher = dir.appendingPathComponent("plugin_match_speckle.log")
        let laserRead = laser.read(laserFile, cap: 4 << 20, key: start, force: refresh, initial: IRLaser()) {
            value, line in
            guard line.has("laser3d num(src) = ") else { return }
            guard let time = self.clock.time(line) else { value.invalid = true; return }
            value.latest = max(time, value.latest)
        }
        guard laser.value.latest < start else { return nil }
        // Reconstruct skipped pauses only from this launch and plugin folder,
        // and never across concurrent or more recent ordinary laser input.
        let prior = launch == nil ? [] : scan.prior.filter {
            $0.start >= max(floor, session) && $0.start > laser.value.latest && $0.confirmed < start
        }
        let read = matches.read(matcher, cap: 16 << 20, key: start,
                                force: refresh || matches.value.spans != prior,
                                initial: IRMatchLog(spans: prior)) {
            value, line in
            value.consume(line, clock: self.clock, start: start)
        }
        // The matcher can legitimately append during a cold wine.log read.
        // A live clock from before the read makes that result look like a
        // future event and briefly drops the entire combined-mode display.
        // Explicit cutoffs for backup checks and replays remain strict.
        let nowMS = IRClock.milliseconds(now ?? Date())
        guard start <= nowMS else { return nil }
        let m = matches.value.current
        let noLaser = !laser.value.invalid && ((laserRead && laser.complete) || laser.absent)
        let covered = read && wine.complete && matches.complete
        let timed = covered &&
            m.orderedResults(through: min(nowMS, scan.exit ?? nowMS), combined: scan.combined)
        let reliable = timed && !m.skippedIndex
        // A mode setting alone does not identify a speckle scan. A previous
        // session, an empty plugin or concurrent laser input cannot qualify.
        if scan.combined && !(reliable && noLaser) { return nil }
        let live = launch != nil
        let state: InfraredState = live ? scan.state : .ended
        let first = m.firstSuccess
        let end = m.last ?? start
        let pause = scan.pauseRecord.flatMap { $0.confirmed <= nowMS ? $0.confirmed : nil }
        let durationEnd = scan.request ?? scan.exit ?? (live ? nowMS : end)
        let duration = Double(max(0, durationEnd - start)) / 1000
        let recent = state == .scanning ? m.recentRate(now: nowMS) : nil
        let interrupted = scan.interrupted && (pause ?? Int.max) <= nowMS
        let pending = state == .pausing ? (scan.request ?? scan.exit) : nil
        let waitSeconds = pending.flatMap { $0 >= start && $0 <= nowMS ? (nowMS - $0) / 1000 : nil }
        let silenceEnd = interrupted ? scan.silenceEnd : (state == .scanning ? nowMS : pending)
        let silence: Double?
        if timed, let last = m.last, let silenceEnd, silenceEnd >= last {
            silence = Double(silenceEnd - last) / 1000
        } else { silence = nil }
        let warning: String?
        if state == .paused && interrupted {
            warning = "设备离线时扫描已暂停。本段不会自动备份，请先在 Bambu Scan 核对并保存项目。"
        } else if state == .pausing && scan.pauseError {
            warning = "软件报告暂停出错或超时。请核对项目和设备状态，本段不会自动备份。"
        } else if let waitSeconds, waitSeconds >= 8 {
            let gap = silence.flatMap { $0 >= 5 ? String(format:"请求暂停前已有 %.1f 秒未见新匹配结果。",$0) : nil } ?? ""
            warning = gap + "已等 \(waitSeconds) 秒，仍未收到暂停完成确认。请保持连接，不要重复点暂停。"
        } else if state == .scanning, let silence, silence >= 5 {
            warning = String(format:"已 %.1f 秒没有新的匹配结果。请检查预览和设备连接，日志也可能延迟。", silence)
        } else if state == .scanning && timed && m.streak >= 2 &&
                    nowMS - (m.lastSuccess ?? start) >= 5_000 {
            warning = "仍有匹配结果，但连续匹配失败。请放慢移动，回到已扫位置等待识别。"
        } else if state == .scanning && nowMS - start >= 8_000 && first == nil {
            warning = "开始扫描后仍未看到匹配成功记录。请核对预览和设备连接。"
        } else if state == .scanning, let last = m.lastSuccess, nowMS - last >= 8_000 {
            warning = "近 8 秒未见匹配成功记录。请核对预览和跟踪状态。"
        } else if state == .paused && first == nil {
            warning = "已暂停，未看到匹配成功记录。请先核对扫描结果。"
        } else {
            warning = nil
        }
        // Session creation is logged to whole seconds. The exact start and all
        // match events, however, must belong to this launch and this interval.
        let evidence = state == .paused && pause != nil && scan.validPause(now: nowMS) &&
            m.validInterval(start: start, exit: scan.exit) && read &&
            wine.complete && matches.complete && noLaser &&
            wine.unchanged && matches.unchanged && laser.unchanged &&
            ScanStats.sessions(root: root).first == dir
        return InfraredStats(start: clock.text(start), end: clock.text(end),
                             timestamp: m.lastSuccess.map(clock.text), index: m.index,
                             successes: read ? m.successes : -1, failures: read ? m.failures : -1,
                             pointPeak: scan.peak,
                             longGaps: timed && m.longestGapMS >= 0 ? m.longGaps : -1,
                             longestGapMS: timed ? m.longestGapMS : -1,
                             peakFailures: timed ? m.peakFailures : -1,
                             hasConfirmedLiveMatches: live && scan.confirmedActive && reliable && noLaser,
                             interrupted: interrupted, combined: scan.combined,
                             alternateLines: scan.alternateLines, silentSeconds: silence,
                             pendingPauseSeconds: waitSeconds,
                             seconds: duration, rate: m.rate, recentRate: recent,
                             state: state, warning: warning, complete: evidence,
                             priorRounds: covered && noLaser ? matches.value.rounds(clock: clock) : [],
                             pauseFailed: scan.pauseError,
                             began: IRClock.date(start), confirmed: pause.map(IRClock.date),
                             session: dir.lastPathComponent)
    }
}

private struct IRLaser {
    var invalid = false
    var latest = 0
}

private struct IRPause: Equatable {
    let start, request, exit, confirmed: Int
    let peak: Int
    let combined, alternateLines, interrupted: Bool
    let silenceEnd: Int?
}

private struct IRScan {
    var begin, request, exit, confirmed: Int?
    private(set) var pauseRecord: IRPause?
    private(set) var prior: [IRPause] = []
    var peak = -1
    var pauseError = false
    private enum Mode {
        case infrared, cross, hybrid, other
        var combined: Bool { self == .cross || self == .hybrid }
    }
    private var mode = Mode.other
    private var activeMode = Mode.other
    private var lostAt: Int?
    private(set) var interrupted = false
    var silenceEnd: Int? {
        if let lostAt, let request { return min(lostAt, request) }
        return lostAt ?? request
    }
    var infrared: Bool { activeMode == .infrared }
    var combined: Bool { activeMode.combined && confirmedMode }
    var alternateLines: Bool { activeMode == .hybrid }
    private var modeAt: Int?
    private var confirmedMode = false
    private var invalid = false
    private var ended = false
    private var lastState = 0
    var confirmedActive: Bool { (infrared || combined) && confirmedMode && !invalid && state == .scanning }
    var state: InfraredState {
        if ended { return .ended }
        if pauseError { return .pausing }
        if confirmed != nil { return .paused }
        if request != nil || exit != nil { return .pausing }
        return .scanning
    }

    mutating func consume(_ line: IRLine, clock: IRClock, floor: Int) {
        let status = line.has("Scan status changed from ")
        let setting = line.has("light_source_mode ") && line.has("scan_mode ")
        let point = line.has("SlotUpdateScanPointCount:")
        let asking = line.has("PauseScan:") && line.has("Pause scan.")
        let finished = line.has("Async scan pause finished:")
        let timeout = line.has("Wait scan pause timeout")
        let toolbarLoss = line.has("[DeviceHomeSync] toolbar device status changed:") && line.has("online=false")
        let lost = toolbarLoss || line.kernelOffline
        guard status || setting || point || asking || finished || timeout || lost else { return }
        guard let t = clock.time(line) else { if !point { invalid = true }; return }
        guard t >= floor else { return }
        if point {
            if let begin, t >= begin, !ended, t <= (confirmed ?? Int.max),
               let count = line.number(" count=") { peak = max(peak, count) }
            return
        }
        if setting {
            let light = line.modeValue("light_source_mode ")
            let laser = line.modeValue("laser_line_mode ")
            if light == 0 && laser == -1 { mode = .infrared }
            else if light == 2 && line.modeValue("scan_mode ") == 5 {
                if laser == 0 { mode = .cross }
                else if (laser == 1 || laser == 2) && line.modeValue("curr_regist_mode ") == 4 {
                    mode = .hybrid
                } else { mode = .other }
            }
            else { mode = .other }
            modeAt = t
            if let begin, t >= begin {
                let atStart = t - begin <= 3_000 && !invalid
                // Line selection can change between pause and resume, or
                // during one uninterrupted 7-state scan. Only a new start
                // resets the run. Never relabel an already paused interval.
                if confirmedMode && activeMode.combined && mode.combined {
                    if exit == nil && !ended && mode == .hybrid { activeMode = .hybrid }
                } else if mode == .other || (activeMode != mode && (confirmedMode || !atStart)) {
                    activeMode = .other
                    invalid = true
                } else if atStart {
                    activeMode = mode
                    confirmedMode = true
                }
            }
            return
        }
        if status {
            guard let i = line.after("Scan status changed from ") else { return }
            let fields = String(decoding: line.bytes[i...], as: UTF8.self).split(whereSeparator: { $0.isWhitespace })
            guard fields.count == 3, fields[1] == "to", let before = Int(fields[0]), let after = Int(fields[2]),
                  before >= 0, after >= 0, String(before) == fields[0], String(after) == fields[2] else {
                invalid = true
                return
            }
            if before != 7 && after == 7 {
                let oldMode = mode, oldTime = modeAt, reversed = t <= lastState
                var history = prior
                if let pauseRecord, !pauseError, pauseRecord.confirmed < t {
                    history.append(pauseRecord)
                    if history.count > 11 { history.removeFirst() }
                }
                self = IRScan()
                if !reversed { prior = history }
                mode = oldMode
                modeAt = oldTime
                activeMode = oldMode
                confirmedMode = oldMode != .other && oldTime.map { (0...3_000).contains(t - $0) } == true
                begin = t
                invalid = reversed
            } else if begin != nil {
                if before == 7 && after == 8 && exit == nil { exit = t }
                else if before != 7 || after != 7 { ended = true }
                else if exit != nil { invalid = true }
                if t < lastState { invalid = true }
            }
            lastState = t
            return
        }
        guard let begin, t >= begin, !ended else { return }
        if asking {
            if request != nil || exit != nil { invalid = true }
            request = t
        } else if finished {
            // The same SDK callback also reports a successful *start* (7).
            if line.number("scan_status=") == 7 && request == nil && exit == nil { return }
            guard !pauseError, let exit, exit >= (request ?? begin), t >= exit, confirmed == nil else {
                pauseError = true
                pauseRecord = nil
                invalid = true
                return
            }
            if line.confirmedPause(offline: true) {
                interrupted = true
                invalid = true
            } else if !line.confirmedPause(offline: false) {
                pauseError = true
                invalid = true
                return
            }
            confirmed = t
            if confirmedMode && (infrared || combined) && (interrupted || (!invalid && request != nil)) {
                pauseRecord = IRPause(start: begin, request: request ?? exit, exit: exit, confirmed: t,
                                      peak: peak, combined: combined, alternateLines: alternateLines,
                                      interrupted: interrupted,
                                      silenceEnd: interrupted ? silenceEnd : nil)
            }
        } else if timeout { pauseError = true; pauseRecord = nil; invalid = true }
        else if lost {
            // A malformed toolbar event still vetoes backup, but cannot
            // establish the endpoint of a measured silence.
            if lostAt == nil && exit == nil && (!toolbarLoss || line.toolbarOffline) { lostAt = t }
            invalid = true
        }
    }

    func validPause(now: Int) -> Bool {
        guard infrared, confirmedMode, !interrupted, !invalid, !ended,
              let begin, let request, let exit, let confirmed else { return false }
        return begin <= request && request <= exit && exit <= confirmed && confirmed <= now &&
            confirmed - request <= 15_000 && now - confirmed <= 90_000
    }
}

/// The same forward pass over the matching stream can recover a pause shorter
/// than a polling interval. A subsequent append never replays the whole file.
private struct IRMatchLog {
    var current = IRMatches()
    let spans: [IRPause]
    private var earlier: [IRMatches]
    private var unordered = false

    init(spans: [IRPause] = []) {
        self.spans = spans
        earlier = Array(repeating: IRMatches(), count: spans.count)
    }

    mutating func consume(_ line: IRLine, clock: IRClock, start: Int) {
        guard line.has("match result=") else { return }
        guard let t = clock.time(line) else {
            current.invalid = true
            unordered = true
            return
        }
        if t < start, let i = spans.lastIndex(where: { $0.start <= t }), t <= spans[i].exit {
            if current.last != nil { unordered = true }
            if earlier[i].last == nil { earlier[i].previous = current.previous }
            earlier[i].consume(line, time: t, start: spans[i].start)
        }
        current.consume(line, time: t, start: start)
    }

    func rounds(clock: IRClock) -> [MatchingRound] {
        guard !unordered else { return [] }
        return spans.indices.compactMap { i in
            let span = spans[i], m = earlier[i]
            guard m.orderedResults(through: span.exit, combined: span.combined), let last = m.last else { return nil }
            let silent = span.silenceEnd.flatMap { $0 >= last ? Double($0 - last) / 1000 : nil }
            return MatchingRound(start: clock.text(span.start), combined: span.combined,
                                 alternateLines: span.alternateLines,
                                 seconds: Double(span.request - span.start) / 1000,
                                 rate: m.rate, failures: m.failures, peak: span.peak,
                                 interrupted: span.interrupted, silent: silent,
                                 longGaps: m.longestGapMS >= 0 ? m.longGaps : -1,
                                 longestGapMS: m.longestGapMS, peakFailures: m.peakFailures)
        }
    }
}

private struct IRMatches {
    var firstSuccess, lastSuccess, last: Int?
    var index = -1, successes = 0, failures = 0
    private(set) var longGaps = 0, longestGapMS = -1, peakFailures = -1
    private var mainTime, mainImage: Int?
    private(set) var streak = 0
    private var adjacentFailure: Int?
    private var swappedFailures = false
    private var ambiguous = false
    private var stalled = false
    var invalid = false
    private(set) var skippedIndex = false
    private var unconfirmedJump = false
    private var recent: [Int] = []
    var previous: Int?

    var rate: Double? {
        guard let firstSuccess, let lastSuccess, lastSuccess > firstSuccess, successes > 1 else { return nil }
        return Double(successes - 1) * 1000 / Double(lastSuccess - firstSuccess)
    }

    mutating func consume(_ line: IRLine, time t: Int, start: Int) {
        let recovery = line.has("save frame data with find back thread, match result=true,")
        let good = recovery || line.has("save frame data with main thread, match result=true,")
        let bad = line.has("Don't save frame data , match result=false,")
        if t < start {
            if last != nil { invalid = true }
            if good { previous = line.number("alg_success_frame_index:") }
            return
        }
        guard good != bad, line.has("[plugin_match_speckle]"),
              let (image, n) = line.matchFields(failed: bad) else {
            invalid = true
            return
        }
        if let last, t < last { invalid = true }
        last = max(t, last ?? t)
        // Recovery can report a second result for an older image. It ends a
        // failure streak, but cannot split a gap in the main thread's output.
        streak = bad ? streak + 1 : 0
        // Separate workers can log failures for N+1 then N. Accept that pair
        // only for hybrid display, with a previously unused N, the same success
        // index and strictly increasing timestamps. Keep the high-water mark.
        let expectedFailure = adjacentFailure
        adjacentFailure = nil
        if !recovery {
            if let mainTime, let mainImage {
                let gap = t - mainTime
                if gap <= 0 { ambiguous = true }
                if image <= mainImage {
                    if bad && image == expectedFailure && n == index {
                        swappedFailures = true
                    } else {
                        ambiguous = true
                    }
                } else if bad && successes > 0 && n == index && image > mainImage + 1 {
                    adjacentFailure = image - 1
                }
                if gap > 200 { longGaps += 1 }
                longestGapMS = max(longestGapMS, gap)
            }
            mainTime = t
            mainImage = max(mainImage ?? image, image)
            peakFailures = max(peakFailures, streak)
        }
        if bad { failures += 1; return }
        // A resume may preserve the previous run's sequence or restart at zero.
        let expected = successes == 0 ? (previous ?? -1) + 1 : index + 1
        // A forward skip inside an otherwise ordered run can still have
        // measurable result-message gaps. Wait for the next sequential success
        // before reporting cadence. The backup veto is permanent for this run.
        if n == expected || (successes == 0 && n == 0) {
            unconfirmedJump = false
        } else if successes > 0 && n > expected {
            skippedIndex = true
            unconfirmedJump = true
        } else {
            invalid = true
        }
        // A real stall rules out an automatic backup but remains measurable.
        if t - (lastSuccess ?? t) > 8_000 { stalled = true }
        successes += 1
        index = n
        if firstSuccess == nil { firstSuccess = t }
        lastSuccess = t
        recent.append(t)
        if recent.count > 512 { recent.removeFirst(256) }
    }

    func orderedResults(through limit: Int, combined: Bool) -> Bool {
        guard combined || !swappedFailures else { return false }
        guard !invalid, !ambiguous, !unconfirmedJump, let last, mainTime != nil else { return false }
        return last <= limit
    }

    func validInterval(start: Int, exit: Int?) -> Bool {
        guard !invalid, !stalled, !ambiguous, !swappedFailures, !skippedIndex, let exit,
              let firstSuccess, let lastSuccess, let last else { return false }
        return firstSuccess - start <= 8_000 && last <= exit && exit - lastSuccess <= 8_000
    }

    func recentRate(now: Int) -> Double? {
        let times = recent.filter { (0...2_000).contains(now - $0) }
        guard times.count >= 3, let a = times.first, let b = times.last, b - a >= 500 else { return nil }
        return Double(times.count - 1) * 1000 / Double(b - a)
    }
}

/// Log timestamps are machine-local wall clock times. Verify round trips;
/// a malformed date must never silently roll over into another scan.
private final class IRClock {
    private var zone = TimeZone.current
    private let stamp = DateFormatter()
    private let folder = DateFormatter()
    private var key = ""
    private var whole = 0

    init() {
        for formatter in [stamp, folder] {
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = zone
            formatter.isLenient = false
        }
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss"
        folder.dateFormat = "yyyyMMdd_HHmmss"
    }

    func updateZone() -> Bool {
        guard zone != TimeZone.current else { return false }
        zone = .current
        key = ""
        stamp.timeZone = zone
        folder.timeZone = zone
        return true
    }

    static func milliseconds(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func date(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    func text(_ ms: Int) -> String {
        stamp.string(from: Self.date(ms - ms % 1000)) + String(format: ".%03d", ms % 1000)
    }

    func session(_ name: String) -> Int? {
        guard let date = folder.date(from: name), folder.string(from: date) == name else { return nil }
        return Self.milliseconds(date)
    }

    func time(_ line: IRLine) -> Int? {
        let b = line.bytes
        guard b.count >= 25 else { return nil }
        // Wine starts with a timestamp, the plugin starts with a thread ID.
        for i in 0...min(24, b.count - 25) where b[i] == 91 && b[i + 1] == 50 && b[i + 2] == 48 {
            guard b[i+5] == 45, b[i+8] == 45, b[i+11] == 32, b[i+14] == 58, b[i+17] == 58,
                  b[i+20] == 46, b[i+24] == 93 else { continue }
            let second = String(decoding: b[(i+1)..<(i+20)], as: UTF8.self)
            if second != key {
                guard let date = stamp.date(from: second), stamp.string(from: date) == second else { return nil }
                key = second
                whole = Self.milliseconds(date)
            }
            var fraction = 0
            for c in b[(i+21)...(i+23)] {
                guard c >= 48 && c <= 57 else { return nil }
                fraction = fraction * 10 + Int(c - 48)
            }
            return whole + fraction
        }
        return nil
    }
}

private struct IRLine {
    let bytes: UnsafeRawBufferPointer

    func after(_ text: StaticString) -> Int? { afterLogKey(text, in: bytes) }
    func has(_ text: StaticString) -> Bool { after(text) != nil }

    func modeValue(_ key: StaticString) -> Int? {
        guard let pos = after(key), pos > key.utf8CodeUnitCount,
              [9, 32, 44].contains(bytes[pos - key.utf8CodeUnitCount - 1]),
              !IRLine(bytes: .init(rebasing: bytes[pos...])).has(key) else { return nil }
        return number(key, signed: true)
    }

    var toolbarOffline: Bool {
        guard let start = after("[DeviceHomeSync] toolbar device status changed:") else { return false }
        let fields = String(decoding: bytes[start...], as: UTF8.self).split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.hasPrefix("online=") }
        return fields == ["online=false"]
    }

    var kernelOffline: Bool {
        guard let start = after("[KernelDevice.cpp:OnDeivceStatus:") else { return false }
        var i = start
        while i < bytes.count && (48...57).contains(bytes[i]) { i += 1 }
        return i > start && bytes[i...].starts(with: "] Device offline.".utf8)
    }

    func confirmedPause(offline: Bool) -> Bool {
        let message: StaticString = offline
            ? "Async scan pause finished: error_code=0, scan_status=8, online=false"
            : "Async scan pause finished: error_code=0, scan_status=8, online=true, home_blocked=false"
        guard let start = after(message), start >= message.utf8CodeUnitCount + 2,
              bytes[start - message.utf8CodeUnitCount - 2] == 93,
              bytes[start - message.utf8CodeUnitCount - 1] == 32,
              !has(".cpp:") || has("[SubWinTools.cpp:SlotPauseScanTaskFinished:") else { return false }
        let end = bytes.last == 13 ? bytes.count - 1 : bytes.count
        if !offline { return start == end }
        let tail = bytes[start..<end]
        return tail.isEmpty || tail.elementsEqual(", home_blocked=false".utf8) ||
            tail.elementsEqual(", home_blocked=true".utf8)
    }

    func matchFields(failed: Bool) -> (image: Int, index: Int)? {
        guard let image = number("color_image_frame_id:"),
              let index = number("alg_success_frame_index:", signed: failed),
              let save = number("save_color_image_index:", signed: true),
              let start = after(failed ? "match result=false," : "match result=true,") else { return nil }
        let payload = " color_image_frame_id:\(image), alg_success_frame_index:\(index),save_color_image_index:\(save)"
        let end = bytes.last == 13 ? bytes.count - 1 : bytes.count
        guard start <= end, bytes[start..<end].elementsEqual(payload.utf8) else { return nil }
        return (image, index)
    }

    func number(_ key: StaticString, signed: Bool = false) -> Int? {
        guard var i = after(key), i < bytes.count else { return nil }
        let negative = signed && bytes[i] == 45
        if negative { i += 1 }
        let begin = i
        var n = 0
        while i < bytes.count, bytes[i] >= 48, bytes[i] <= 57 {
            guard i - begin < 15 else { return nil }
            n = n * 10 + Int(bytes[i] - 48)
            i += 1
        }
        guard i > begin, i == bytes.count || [9, 13, 32, 44].contains(bytes[i]) else { return nil }
        return negative ? -n : n
    }
}

private struct IRStamp: Equatable {
    let dev: dev_t, inode: ino_t
    let size, modified, nanos, changed, ticks: Int

    init(_ st: stat) {
        dev = st.st_dev
        inode = st.st_ino
        size = Int(st.st_size)
        modified = st.st_mtimespec.tv_sec
        nanos = st.st_mtimespec.tv_nsec
        changed = st.st_ctimespec.tv_sec
        ticks = st.st_ctimespec.tv_nsec
    }
}

/// Keep only aggregate state, a file signature and a short boundary hash.
/// A partial write is replayed on the next append. Truncated tails are for
/// display only and cannot authorize a backup.
private struct IRStream<Value> {
    private(set) var value: Value
    private(set) var complete = false
    private(set) var absent = false
    private var path: URL?
    private var stamp: IRStamp?
    private var key = 0
    private var cursor = 0, anchor = 0
    private var clipped = false

    init(_ initial: Value) { value = initial }

    var unchanged: Bool {
        guard let path, path.resolvingSymlinksInPath().path == path.path else { return false }
        var st = stat()
        if lstat(path.path, &st) != 0 { return absent && errno == ENOENT }
        return !absent && stamp == IRStamp(st)
    }

    mutating func read(_ file: URL, cap: Int, key: Int, force: Bool, initial: Value,
                       _ consume: (inout Value, IRLine) -> Void) -> Bool {
        guard file.resolvingSymlinksInPath().path == file.path else { self = Self(initial); return false }
        var st = stat()
        guard lstat(file.path, &st) == 0 else {
            let missing = errno == ENOENT
            self = Self(initial)
            path = file
            absent = missing
            return false
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_size >= 0 else { self = Self(initial); return false }
        let current = IRStamp(st)
        let reuse = !force && file == path && key == self.key
        if reuse && stamp == current { return true }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { self = Self(initial); return false }
        defer { close(fd) }
        guard fstat(fd, &st) == 0, current == IRStamp(st) else { self = Self(initial); return false }
        let size = current.size
        // Retain enough overlap to include the timestamp of the last row.
        // Plugin payloads often have identical numeric suffixes after a restart.
        let overlap = 16_385
        var offset = max(0, size - cap)
        var skip = 0
        if reuse, let stamp, stamp.dev == current.dev, stamp.inode == current.inode,
           stamp.size < size, size - cursor + overlap <= cap, cursor > 0 {
            skip = min(overlap, cursor)
            offset = cursor - skip
        }
        if skip == 0 {
            value = initial
            clipped = offset > 0
            cursor = 0
        }
        // Cold reads used to allocate up to 16 MiB per stream. Keep only the
        // boundary hash input and one split record across 256 KiB blocks.
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(1, min(256 << 10, size - offset)),
                                                           alignment: 8)
        defer { buffer.deallocate() }
        let base = buffer.baseAddress!
        func fingerprint(_ span: Range<Int>) -> Int {
            var hash = Hasher()
            hash.combine(bytes: UnsafeRawBufferPointer(rebasing: buffer[span]))
            return hash.finalize()
        }
        var pos = skip, retained = 0
        var discard = offset > 0 && skip == 0
        while offset < size {
            let count = min(buffer.count, size - offset)
            guard readLogBytes(fd, offset: offset + retained, into: .init(rebasing: buffer[retained..<count]))
            else { self = Self(initial); return false }
            if skip > 0 {
                guard fingerprint(0..<skip) == anchor else {
                    return read(file, cap: cap, key: key, force: true, initial: initial, consume)
                }
                skip = 0
            }
            while pos < count, let p = memchr(base + pos, 10, count - pos) {
                let end = base.distance(to: p)
                if end - pos > 16_384 { clipped = true }
                else if !discard && pos < end {
                    consume(&value, IRLine(bytes: UnsafeRawBufferPointer(rebasing: buffer[pos..<end])))
                }
                discard = false
                pos = end + 1
            }
            let first = max(0, pos - overlap)
            if offset + count == size {
                // A cut or oversized line can leave too little overlap for a
                // safe append. Re-read the bounded tail on the next change.
                cursor = (offset == 0 || pos >= overlap) && !discard ? offset + pos : 0
                anchor = fingerprint(first..<pos)
                break
            }
            if count - pos > 16_384 {
                // Skip the entire oversized line, even if it spans many
                // blocks. A valid-looking suffix of it is never a new row.
                clipped = true
                discard = true
                offset += count
                pos = 0
                retained = 0
            } else {
                retained = count - first
                memmove(base, base + first, retained)
                offset += first
                pos -= first
            }
        }
        path = file
        self.key = key
        absent = false
        stamp = current
        complete = !clipped && size <= cap && cursor == size
        return true
    }
}
