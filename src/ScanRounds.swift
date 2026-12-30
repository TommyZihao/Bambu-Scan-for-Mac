import Foundation

/// A small in-memory comparison of pauses observed by the dashboard. Only
/// numeric metrics and fixed labels leave this type, never project identities.
struct ScanRounds: Equatable {
    enum Mode: String {
        case laser, infrared, blueCross = "blue_cross", blueHybrid = "blue_hybrid"

        init(combined: Bool, alternateLines: Bool) {
            self = combined ? (alternateLines ? .blueHybrid : .blueCross) : .infrared
        }
    }
    struct Row: Equatable {
        let start: String
        let mode: Mode
        let seconds: Double
        let rate: Double?
        let failures, peak: Int
        let interrupted: Bool
        let silent: Double?
        var longGaps = -1
        var longestGapMS = -1
        var peakFailures = -1

        var label: String {
            switch mode {
            case .laser: return "蓝光输入"
            case .infrared: return "红外匹配"
            case .blueCross, .blueHybrid: return "蓝光混合"
            }
        }
        var unit: String { mode == .laser ? "帧/秒" : "次/秒" }
    }
    private(set) var rows = [Row]()
    private var session: Date?
    private var floor = ""

    mutating func observe(launch: Date?, laser: ScanStats?, match: InfraredStats?) {
        guard let launch else { return } // Keep the results after the scanner exits.
        if session != launch {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = Calendar(identifier: .gregorian)
            f.timeZone = .current
            f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            floor = f.string(from: launch)
            session = launch
            rows.removeAll()
        }
        let row: Row
        if let m = match {
            guard m.start >= floor, m.start >= (rows.last?.start ?? "") else { return }
            // A resume can happen before the next poll. Only the parser's
            // confirmed, current-session summaries may fill those gaps.
            for old in m.priorRounds where old.start < m.start && old.start >= floor {
                guard !rows.contains(where: { $0.start == old.start }) else { continue }
                let mode = Mode(combined: old.combined, alternateLines: old.alternateLines)
                let past = Row(start:old.start, mode:mode, seconds:old.seconds,
                               rate:old.rate, failures:old.failures, peak:old.peak, interrupted:old.interrupted,
                               silent:old.silent, longGaps:old.longGaps, longestGapMS:old.longestGapMS,
                               peakFailures:old.peakFailures)
                rows.insert(past, at:rows.firstIndex { $0.start > old.start } ?? rows.count)
                if rows.count > 12 { rows.removeFirst() }
            }
            // An explicit late error invalidates a previously displayed
            // acknowledgement, but an incomplete log read cannot erase it.
            if m.pauseFailed, rows.last?.start == m.start, rows.last?.interrupted != true {
                rows.removeLast()
            }
            guard m.hasPauseRecord, m.successes >= 0 else { return }
            let mode = Mode(combined: m.combined, alternateLines: m.alternateLines)
            row = Row(start:m.start, mode:mode, seconds:m.seconds,
                      rate:m.rate, failures:m.failures, peak:m.pointPeak, interrupted:m.interrupted,
                      silent:m.interrupted ? m.silentSeconds : nil, longGaps:m.longGaps,
                      longestGapMS:m.longestGapMS, peakFailures:m.peakFailures)
        } else if let s = laser, s.paused {
            row = Row(start:s.start, mode:.laser, seconds:s.seconds, rate:s.fps >= 0 ? s.fps : nil,
                      failures:s.failures, peak:s.pointPeak, interrupted:s.interrupted, silent:nil)
        } else { return }
        guard row.start >= floor, row.start >= (rows.last?.start ?? "") else { return }
        if row.start == rows.last?.start {
            // Do not downgrade an explicit disconnect on a stale/partial re-read.
            guard rows.last?.interrupted != true || row.interrupted else { return }
            rows[rows.count - 1] = row
        } else {
            rows.append(row)
            if rows.count > 12 { rows.removeFirst() }
        }
    }

    var csv: String {
        var text = "mode,seconds,laser_input_fps,match_success_per_s,failed_messages,peak_points,offline_pause,seconds_without_result_before_disconnect\n"
        for row in rows {
            let rate = row.rate.map { String($0) } ?? ""
            let values = [row.mode.rawValue, row.seconds < 0 ? "" : String(row.seconds),
                          row.mode == .laser ? rate : "", row.mode == .laser ? "" : rate,
                          row.failures < 0 ? "" : String(row.failures), row.peak < 0 ? "" : String(row.peak),
                          row.interrupted ? "1" : "0", row.silent.map { String($0) } ?? ""]
            text += values.joined(separator:",") + "\n"
        }
        return text
    }
}

extension InfraredStats {
    var flowStatus: String? {
        switch state {
        case .scanning where (silentSeconds ?? 0) >= 5: return "未见新匹配"
        case .pausing where warning != nil: return "暂停未确认"
        case .paused where interrupted: return "扫描曾中断"
        default: return nil
        }
    }

    var matchingCSV: String {
        let mode = ScanRounds.Mode(combined: combined, alternateLines: alternateLines).rawValue
        let silent = silentSeconds.map { String($0) } ?? ""
        let extra = ["mode,offline_pause,seconds_without_result",
                     [mode, interrupted ? "1" : "0", silent].joined(separator:",")]
        return zip(cadenceCSV.split(separator:"\n"),extra).map { String($0) + "," + $1 + "\n" }.joined()
    }
}
