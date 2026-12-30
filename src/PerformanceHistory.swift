import Foundation

/// Small, local ring of process/system measurements. Timestamps are only
/// used to space samples and detect gaps, never included in shared summaries.
struct PerformanceHistory {
    static let extent: TimeInterval = 90
    struct Sample {
        let time: TimeInterval
        let cpu, gpu, gib, input: Double?
    }
    private(set) var samples: [Sample] = []
    private var lastFrame: String?
    private var session: Date?
    private(set) var warning: String?

    // Changing modality must not mix blue input FPS and infrared matches/s.
    mutating func resetInput() {
        lastFrame = nil
        warning = nil
        samples = samples.map { Sample(time:$0.time, cpu:$0.cpu, gpu:$0.gpu, gib:$0.gib, input:nil) }
    }

    mutating func update(now: Date, launch: Date?, live: LiveMetrics, end: String?,
                         complete: Bool, fps: Double?, warning: String?) {
        let t = now.timeIntervalSinceReferenceDate
        if launch != session || (samples.last.map { $0.time > t } ?? false) {
            samples.removeAll(keepingCapacity: true)
            lastFrame = nil
        }
        session = launch
        let fresh: Bool
        if let end, let launch, lastFrame != end, !complete,
           let date = Self.clock.date(from: end), date >= launch, date <= now,
           now.timeIntervalSince(date) <= 5 {
            fresh = true
        } else { fresh = false }
        lastFrame = end
        self.warning = fresh ? warning : nil
        func valid(_ n: Double?) -> Double? {
            guard let n, n.isFinite, n >= 0 else { return nil }
            return n
        }
        let item = Sample(time: t, cpu: launch == nil ? nil : valid(live.cpuPercent),
                          gpu: valid(live.systemGPUPercent),
                          gib: launch == nil ? nil : live.residentBytes.map { Double($0) / 1_073_741_824 },
                          input: fresh ? valid(fps) : nil)
        if let last = samples.last, t - last.time < 1 {
            // A manual refresh must not invalidate a fresh reading at the same tick.
            if fresh || complete || launch == nil { samples[samples.count-1] = item }
        } else {
            samples.append(item)
        }
        samples.removeAll { t - $0.time > Self.extent }
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier:"en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.isLenient = false
        return f
    }()
}
