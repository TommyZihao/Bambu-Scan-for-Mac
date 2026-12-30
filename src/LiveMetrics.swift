import Darwin
import Foundation
import IOKit

/// One CPU core is 100%. Summed RSS can include pages shared by several tasks.
/// The GPU counter is for the entire system, including other apps and WindowServer.
struct LiveMetrics: Sendable, Equatable {
    let cpuPercent: Double?
    let residentBytes: UInt64?
    let systemGPUPercent: Double?
    let processCount: Int

    static let empty = LiveMetrics(cpuPercent: nil, residentBytes: nil, systemGPUPercent: nil, processCount: 0)

    /// Call from a background queue. The first observation establishes the CPU baseline.
    static func sample() -> LiveMetrics { sampler.read() }

    private static let sampler = Sampler()
    private final class Sampler: @unchecked Sendable {
        private let lock = NSLock()
        private var previous: Snapshot?
        private var cached = LiveMetrics.empty

        func read() -> LiveMetrics {
            lock.lock()
            defer { lock.unlock() }
            let now = mach_absolute_time()
            var basis = mach_timebase_info_data_t()
            mach_timebase_info(&basis)
            let second = UInt64(basis.denom) * 1_000_000_000 / UInt64(basis.numer)
            if let previous, now >= previous.time, now - previous.time < second / 4 { return cached }
            let current = Snapshot(time: now, processes: LiveMetrics.processes(), home: NSHomeDirectory())
            if let previous, now > previous.time, now - previous.time > second * 30 { self.previous = nil }
            cached = current.metrics(since: previous, gpu: LiveMetrics.gpuUsage())
            previous = current
            return cached
        }
    }

    struct Task {
        let pid: UInt32
        let parent: UInt32
        let birth: UInt64
        let name: String
        let path: String
        let ticks: UInt64
        let rss: UInt64
    }

    struct Snapshot {
        let time: UInt64
        private var main: Task?
        private var members: [UInt32: Task] = [:]

        init(time: UInt64, processes: [Task], home: String) {
            self.time = time
            // Wine advertises the Windows executable via pbi_name. Its Unix image
            // identifies the dedicated runtime even for services reparented to init.
            let bundle = "/Applications/Bambu Scan (macport).app/Contents"
            let launcherPath = "/MacOS/BambuScanLauncher"
            var launchers = [bundle + launcherPath, home + bundle + launcherPath]
            #if S1_WIRELESS_HOST
            launchers.append(WirelessLab.host.appendingPathComponent("Contents").path + launcherPath)
            #endif
            let helper = home + "/Library/Application Support/S1ScanHelper/macport-0.1.2-"
            // One launcher can spawn several namesake processes. Keep the oldest
            // as the sampling anchor even if the kernel changes enumeration order.
            let applications = processes.filter { $0.name == "Bambu Scan.exe" }
                .sorted { ($0.birth, $0.pid) < ($1.birth, $1.pid) }
            for app in applications {
                guard let launcher = processes.first(where: {
                    $0.pid == app.parent && $0.name == "BambuScanLauncher" && $0.birth <= app.birth &&
                    launchers.contains($0.path)
                }) else { continue }
                let contents = String(launcher.path.dropLast(launcherPath.count))
                let loaders = ["/lib/wine/x86_64-unix/wine", "/bin/wine"]
                guard let suffix = loaders.first(where: { app.path.hasSuffix($0) }) else { continue }
                let runtime = String(app.path.dropLast(suffix.count))
                if runtime != contents + "/Resources/wine" {
                    guard runtime.hasPrefix(helper), runtime.hasSuffix("/wine") else { continue }
                    let digest = runtime.dropFirst(helper.count).dropLast("/wine".count)
                    // The three-library copy key (1.3+) uses ten bytes. Older
                    // single-library copies used a six-byte hex prefix.
                    guard [12, 20].contains(digest.utf8.count),
                          digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { continue }
                }
                let wine = Set((loaders + ["/bin/wineserver"]).map { runtime + $0 })
                let helpers = Set(["bambuscan-engine", "bambuscan-ptx-compile"].map { contents + "/MacOS/" + $0 })
                // Two prefixes can run identical Wine binaries. Detached services
                // cannot be attributed safely in that case. Keep the system GPU
                // reading, but withhold the process totals until ambiguity clears.
                let sameRuntime = processes.filter { wine.contains($0.path) }
                guard sameRuntime.filter({ $0.name == "wineserver" }).count <= 1,
                      !sameRuntime.contains(where: {
                          $0.name == "Bambu Scan.exe" && $0.parent != launcher.pid && $0.parent != app.pid
                      }) else { return }
                main = app
                members[launcher.pid] = launcher
                for task in processes where task.birth >= launcher.birth {
                    if wine.contains(task.path) || (task.parent == launcher.pid && helpers.contains(task.path)) {
                        members[task.pid] = task
                    }
                }
                break
            }
        }

        func metrics(since old: Snapshot?, gpu: Double?) -> LiveMetrics {
            var cpu: Double?
            // Darwin's task CPU times and mach_absolute_time use the same ticks.
            // A PID that disappeared or was reused never contributes a negative delta.
            if let old, let prior = old.main, let main, prior.pid == main.pid, prior.birth == main.birth,
               time > old.time, main.ticks >= prior.ticks {
                var elapsed = 0.0
                for task in members.values {
                    guard let before = old.members[task.pid], before.birth == task.birth,
                          task.ticks >= before.ticks else { continue }
                    elapsed += Double(task.ticks - before.ticks)
                }
                cpu = elapsed * 100 / Double(time - old.time)
            }
            let rss = members.isEmpty ? nil : members.values.reduce(UInt64(0)) { $0 + $1.rss }
            return LiveMetrics(cpuPercent: cpu, residentBytes: rss, systemGPUPercent: gpu, processCount: members.count)
        }
    }

    /// Limit enumeration to this user. No command lines, environment variables or logs.
    private static func processes() -> [Task] {
        let uid = getuid()
        let kind = UInt32(PROC_UID_ONLY)
        let needed = proc_listpids(kind, uid, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<pid_t>.stride
        var ids = [pid_t](repeating: 0, count: Int(needed) / stride + 64)
        let filled = ids.withUnsafeMutableBytes { proc_listpids(kind, uid, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        var result = [Task]()
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathSize = UInt32(buffer.count)
        let infoSize = Int32(MemoryLayout<proc_taskallinfo>.size)
        for pid in ids.prefix(Int(filled) / stride) where pid > 0 {
            let n = proc_name(pid, &buffer, 64)
            guard n > 0 else { continue }
            let name = String(decoding: buffer.prefix(Int(n)), as: UTF8.self)
            guard name.hasSuffix(".exe") || name == "wineserver" || name == "BambuScanLauncher"
                || name == "bambuscan-engine" || name == "bambuscan-ptx-compile" else { continue }
            let length = proc_pidpath(pid, &buffer, pathSize)
            guard length > 0 else { continue }
            var info = proc_taskallinfo()
            guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, infoSize) == infoSize,
                  info.pbsd.pbi_uid == uid, info.pbsd.pbi_pid == UInt32(pid) else { continue }
            let bsd = info.pbsd
            let task = info.ptinfo
            result.append(Task(pid: bsd.pbi_pid, parent: bsd.pbi_ppid,
                               birth: bsd.pbi_start_tvsec * 1_000_000 + bsd.pbi_start_tvusec,
                               name: name, path: String(decoding: buffer.prefix(Int(length)), as: UTF8.self),
                               ticks: task.pti_total_user + task.pti_total_system, rss: task.pti_resident_size))
        }
        return result
    }

    static func utilization(_ counter: Any?) -> Double? {
        guard let value = counter as? NSNumber, CFGetTypeID(value) == CFNumberGetTypeID(),
              (0...100).contains(value.doubleValue) else { return nil }
        return value.doubleValue
    }

    /// Optional IORegistry statistic. Renderer and tiler counters are not additive.
    private static func gpuUsage() -> Double? {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOAccelerator"),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        let device = IOIteratorNext(iterator)
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }
        let another = IOIteratorNext(iterator)
        if another != 0 {
            IOObjectRelease(another)
            return nil // No unambiguous whole-system counter on multiple accelerators.
        }
        guard let stats = IORegistryEntryCreateCFProperty(device, "PerformanceStatistics" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue()
            as? NSDictionary else { return nil }
        return utilization(stats["Device Utilization %"])
    }
}
