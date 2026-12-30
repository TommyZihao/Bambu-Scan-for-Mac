import Foundation

/// A detached, shareable snapshot. No dates, frame IDs, log lines or paths.
struct ScanQuality: Sendable {
    struct Segment: Identifiable, Sendable {
        let second: Int
        let frames: Int
        let matchedMarkers: Int
        let zeroMarkers: Int
        let observedFailures: Int

        var id: Int { second }
        var label: String { "\(second)–\(second + 1) 秒" }
        fileprivate var missing: Int { matchedMarkers < 0 ? 0 : frames - matchedMarkers }

        var summary: String {
            var details = ["输入 \(frames) 帧"]
            if matchedMarkers < 0 {
                details.append("缺少标记与匹配记录")
            } else {
                if frames > 0 {
                    details.append("\(matchedMarkers)/\(frames) 帧能核对标记点")
                    if matchedMarkers > 0 { details.append("其中 \(zeroMarkers) 帧为零标记") }
                }
                details.append("\(observedFailures) 条匹配失败消息")
            }
            return details.joined(separator: "，")
        }
    }

    let segments: [Segment]
    let hotspots: [Segment]
    let frames: Int
    let matchedMarkers: Int
    let zeroMarkers: Int
    let observedFailures: Int
    let complete: Bool
    let advice: String?

    private struct Bucket {
        var frames = 0
        var matched = 0
        var zero = 0
        var failures = 0
    }

    /// Perform one bounded read on a background queue. A caller displaying a
    /// previous snapshot can refuse a report for a newer laser interval.
    static func recent(base: URL, matching stats: ScanStats? = nil) -> ScanQuality? {
        var bins: [Int: Bucket] = [:]
        let current = ScanStats.recent(base: base) { sample in
            switch sample {
            case let .frame(offset, markers):
                let second = offset / 1000
                var bucket = bins[second, default: Bucket()]
                bucket.frames += 1
                if let markers {
                    bucket.matched += 1
                    if markers == 0 { bucket.zero += 1 }
                }
                bins[second] = bucket
            case let .failure(offset):
                // Keep late messages in their actual second, even if it contains
                // no laser input. The parser accepts up to 75 ms of lead time.
                bins[max(0, offset / 1000), default: Bucket()].failures += 1
            }
        }
        guard let current else { return nil }
        if let stats {
            guard current.start == stats.start, current.end == stats.end,
                  current.frames == stats.frames else { return nil }
        }
        let known = current.matchedMarkers >= 0
        let segments = bins.map { second, bin in
            Segment(second: second, frames: bin.frames,
                    matchedMarkers: known ? bin.matched : -1,
                    zeroMarkers: known ? bin.zero : -1,
                    observedFailures: known ? bin.failures : -1)
        }.sorted { $0.second < $1.second }
        // Rank separate signals, without adding messages to affected frames.
        let issues = segments.filter {
            $0.observedFailures > 0 || $0.zeroMarkers > 0 || $0.missing > 0
        }.sorted {
            if $0.observedFailures != $1.observedFailures { return $0.observedFailures > $1.observedFailures }
            if $0.zeroMarkers != $1.zeroMarkers { return $0.zeroMarkers > $1.zeroMarkers }
            if $0.missing != $1.missing { return $0.missing > $1.missing }
            return $0.second < $1.second
        }
        let advice: String?
        if current.zeroMarkers > 0 {
            advice = "经过转角或遮挡处时请放慢移动，让多个标记点同时入镜。"
        } else if current.observedFailures > 0 {
            advice = "若跟踪丢失，请回到已扫位置，等识别稳定后再缓慢移动。"
        } else if current.matchedMarkers < current.frames {
            advice = current.coverageAdvice ?? "部分标记记录无法核对。请在暂停后重新查看，缺少记录不能证明跟踪失败。"
        } else {
            advice = nil
        }
        return ScanQuality(segments: segments, hotspots: Array(issues.prefix(3)),
                           frames: current.frames, matchedMarkers: current.matchedMarkers,
                           zeroMarkers: current.zeroMarkers, observedFailures: current.observedFailures,
                           complete: current.complete, advice: advice)
    }

    var summary: String {
        var result = "激光输入 \(frames) 帧。"
        if matchedMarkers < 0 {
            result += "缺少标记与匹配记录。"
        } else {
            result += "\(matchedMarkers)/\(frames) 帧能核对标记点"
            if matchedMarkers > 0 { result += "，其中 \(zeroMarkers) 帧未识别到标记点" }
            result += "。记录到 \(observedFailures) 条匹配失败消息。"
        }
        if !complete { result += "扫描尚未结束或记录不完整。" }
        return result
    }

    var text: String {
        var lines = ["S1 扫描质量报告", "", summary]
        if let advice { lines.append(advice) }
        if !hotspots.isEmpty {
            lines += ["", "建议复查的时段"]
            lines += hotspots.map { "\($0.label)　\($0.summary)" }
        }
        lines += ["", "每秒记录", "相对秒数\t输入帧\t可核对标记帧\t零标记帧\t匹配失败消息"]
        for s in segments {
            let values = [s.second, s.frames, s.matchedMarkers, s.zeroMarkers, s.observedFailures]
            lines.append(values.map { $0 < 0 ? "—" : String($0) }.joined(separator: "\t"))
        }
        lines += ["", "从首个激光输入帧起每秒分段。最后一段可能不足一秒。",
                  "按帧号核对唯一标记记录。零标记仅统计能核对且标记点数为零的帧。",
                  "匹配失败消息按出现时间统计，无法由此确定失败帧号。首帧前 75 毫秒内的消息归入首段，末帧后最多保留 600 毫秒的消息。",
                  "缺失值用 — 表示，CSV 中为 -1。记录不完整时，零条消息不能证明没有发生匹配失败。"]
        return lines.joined(separator: "\n") + "\n"
    }

    var csv: String {
        var rows = ["relative_second,input_frames,matched_marker_frames,zero_marker_frames,observed_failure_messages,scan_complete"]
        for s in segments {
            rows.append("\(s.second),\(s.frames),\(s.matchedMarkers),\(s.zeroMarkers),\(s.observedFailures),\(complete ? 1 : 0)")
        }
        return rows.joined(separator: "\n") + "\n"
    }
}
