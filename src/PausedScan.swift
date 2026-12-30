import Foundation

/// Revalidate both the scan and the time range before publishing a snapshot.
/// A new scan or a continued project invalidates the original request.
enum PausedScan {
    case blue(ScanStats)
    case infrared(InfraredStats)

    func window(base: URL, since launch: Date, now: Date = Date()) -> ClosedRange<Date>? {
        switch self {
        case .blue(let scan):
            guard let fresh = ScanStats.recent(base: base),
                  fresh.identity == scan.identity, fresh.complete,
                  (SpeckleStatus.recent(base: base)?.timestamp ?? "") <= fresh.end else { return nil }
            return fresh.backupWindow(base: base, since: launch, now: now)
        case .infrared(let scan):
            return scan.backupWindow(base: base, since: launch, now: now)
        }
    }
}

/// Each later scan invalidates the previous pause. Keep the latest request until
/// the active operation finishes, regardless of the size of the other project.
struct PendingPause {
    private var latest: (scan: PausedScan, launch: Date)?
    var waiting: Bool { latest != nil }
    mutating func store(_ scan: PausedScan, since launch: Date) -> Bool {
        let replaced = waiting
        latest = (scan, launch)
        return replaced
    }
    mutating func take() -> (scan: PausedScan, launch: Date)? {
        defer { latest = nil }
        return latest
    }
}
