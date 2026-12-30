import Foundation

/// Match the decimal byte units of ProjectBackup's free-space reserve.
struct StorageStatus: Equatable, Sendable {
    enum Level { case unknown, critical, low, normal }
    var bytes: Int64
    var level: Level {
        if bytes < 0 { return .unknown }
        if bytes <= 5_000_000_000 { return .critical }
        if bytes < 20_000_000_000 { return .low }
        return .normal
    }

    var label: String {
        guard bytes >= 0 else { return "磁盘空间未知" }
        return String(format: "可用 %.1f GB", Double(bytes) / 1e9)
    }

    var warning: String? {
        switch level {
        case .critical: return "空间已不足备份所需的 5 GB 余量。请先保存项目、腾出空间，再继续扫描。"
        case .low: return "可用空间少于 20 GB。长扫前请预留项目、备份及建网空间。"
        case .unknown: return "暂时无法确认可用空间，长扫前请在访达中检查。"
        case .normal: return nil
        }
    }
}

/// A missing log entry alone cannot prove a stalled scanner. Only warn for
/// previously active, fresh sequences, then forget stale sessions.
struct InputWatch {
    private var launch: Date?
    private var last: (observed: Date, frame: String, points: Int, since: Date, pointSince: Date)?
    private(set) var stalled = false
    mutating func warning(now: Date, session: Date?, freshFrame: Bool, end: String?,
                          pointPeak: Int, finished: Bool) -> String? {
        stalled = false
        defer { launch = session }
        guard let session, session <= now, !finished, let end else { last = nil; return nil }
        guard let old = last, launch == session,
              (0...10).contains(now.timeIntervalSince(old.observed)), end >= old.frame else {
            last = freshFrame ? (now, end, pointPeak, now, now) : nil
            return nil
        }
        let advanced = freshFrame && old.frame != end
        let since = advanced ? now : old.since
        let pointSince = old.points != pointPeak ? now : old.pointSince
        last = (now, end, pointPeak, since, pointSince)
        let idle = now.timeIntervalSince(since)
        if idle > 30 { last = nil; return nil }
        if idle >= 6 {
            stalled = true
            return "已约 \(Int(idle)) 秒未见新激光帧，可能已暂停或日志延迟。请核对扫描界面。"
        }
        if advanced && pointPeak >= 0 && now.timeIntervalSince(pointSince) >= 9 {
            return pointPeak == 0 ? "有激光帧，仍未见点云。请检查距离和标记点覆盖。" :
                "输入仍在更新，点云峰值未增长。请核对跟踪状态和扫描范围。"
        }
        return nil
    }
}
