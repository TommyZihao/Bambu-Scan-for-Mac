import Foundation

@main enum LiveMetricsTests {
    typealias Task = LiveMetrics.Task
    typealias Snapshot = LiveMetrics.Snapshot

    static let home = "/sample home"
    static let app = "/Applications/Bambu Scan (macport).app/Contents"
    static let bundled = app + "/Resources/wine"
    static let tuned = home + "/Library/Application Support/S1ScanHelper/macport-0.1.2-012345abcdef/wine"
    static let loader = "/lib/wine/x86_64-unix/wine"
    static let launcher = task(10, 1, "BambuScanLauncher", app + "/MacOS/BambuScanLauncher")
    static let mainTask = task(11, 10, "Bambu Scan.exe", tuned + loader)

    static func task(_ id: UInt32, _ parent: UInt32, _ name: String, _ path: String,
                     birth: UInt64 = 10, ticks: UInt64 = 100, rss: UInt64 = 1024) -> Task {
        Task(pid: id, parent: parent, birth: birth, name: name, path: path, ticks: ticks, rss: rss)
    }

    static func snapshot(_ tasks: [Task], _ time: UInt64 = 1000) -> Snapshot {
        Snapshot(time: time, processes: tasks, home: home)
    }

    static func testMembership() {
        let group = [
            launcher, mainTask,
            task(12, 10, "bambuscan-engine", app + "/MacOS/bambuscan-engine"),
            task(13, 10, "bambuscan-ptx-compile", app + "/MacOS/bambuscan-ptx-compile"),
            task(14, 1, "wineserver", tuned + "/bin/wineserver"),
            task(15, 1, "crashpad_handler.exe", tuned + loader),
            task(16, 1, "services.exe", tuned + loader)
        ]
        let unrelated = [
            task(21, 10, "bambuscan-engine", "/other/bambuscan-engine"),
            task(22, 1, "bambuscan-engine", app + "/MacOS/bambuscan-engine"),
            task(23, 1, "wineserver", bundled + "/bin/wineserver"),
            task(24, 1, "services.exe", tuned + loader, birth: 9),
            task(25, 1, "Bambu Scan.exe", "/other" + loader),
            task(26, 1, "services.exe", tuned + "-other" + loader)
        ]
        let actual = snapshot(unrelated + group).metrics(since: nil, gpu: 41)
        precondition(actual == LiveMetrics(cpuPercent: nil, residentBytes: 7168, systemGPUPercent: 41, processCount: 7))
        let baseline = snapshot(group)
        for other in [task(31, 30, "Bambu Scan.exe", tuned + loader),
                      task(32, 1, "wineserver", tuned + "/bin/wineserver")] {
            let ambiguous = snapshot(group + [other], 1100)
            let value = ambiguous.metrics(since: baseline, gpu: 27)
            precondition(value == LiveMetrics(cpuPercent: nil, residentBytes: nil, systemGPUPercent: 27, processCount: 0))
            let single = snapshot(group, 1200).metrics(since: ambiguous, gpu: nil)
            precondition(single.cpuPercent == nil && single.processCount == 7)
        }
        let sibling = task(34, 10, "Bambu Scan.exe", tuned + loader, birth: 11)
        let related = snapshot([sibling] + group, 1100).metrics(since: baseline, gpu: 27)
        precondition(related.processCount == 8 && related.cpuPercent == 0 && related.residentBytes == 8192)
        let child = task(33, 11, "Bambu Scan.exe", tuned + loader)
        precondition(snapshot(group + [child]).metrics(since: nil, gpu: nil).processCount == 8)
        print("PASS ambiguous shared runtimes, independent runtimes and child processes")
        for prefix in ["", home] {
            let native = task(1, 0, "BambuScanLauncher", prefix + app + "/MacOS/BambuScanLauncher")
            let wine = task(2, 1, "Bambu Scan.exe", prefix + bundled + loader)
            let selected = snapshot([wine, native]).metrics(since: nil, gpu: nil)
            precondition(selected.processCount == 2 && selected.residentBytes == 2048)
        }
        for length in [0, 11, 12, 13, 19, 20, 21, 64] {
            let dir = tuned.replacingOccurrences(of:"012345abcdef", with:String(repeating:"c",count:length))
            let wine = task(11,10,"Bambu Scan.exe",dir + loader)
            let result = snapshot([launcher, wine]).metrics(since:nil,gpu:nil)
            precondition(result.processCount == ([12, 20].contains(length) ? 2 : 0))
        }
        let broken = tuned.replacingOccurrences(of:"012345abcdef",with:"0123456789abcdef000z")
        let invalid = task(11,10,"Bambu Scan.exe",broken + loader)
        precondition(snapshot([launcher,invalid]).metrics(since:nil,gpu:nil) == .empty)
        print("PASS legacy and three-component cache keys, malformed and non-hex keys")
        let missing = snapshot([]).metrics(since: nil, gpu: 42)
        precondition(missing.processCount == 0 && missing.cpuPercent == nil && missing.residentBytes == nil)
        precondition(missing.systemGPUPercent == 42)
        for invalid in [
            [mainTask], [launcher], unrelated,
            [launcher, task(11, 10, "Bambu Scan.exe.bak", tuned + loader)],
            [launcher, task(11, 10, "Bambu Scan.exe", tuned + loader, birth: 9)],
            [launcher, task(11, 2, "Bambu Scan.exe", tuned + loader)],
            [launcher, task(11, 10, "Bambu Scan.exe", "/other" + loader)],
            [launcher, task(11, 10, "Bambu Scan.exe", tuned.replacingOccurrences(of: "abcdef", with: "bad/xx") + loader)],
            [task(10, 1, "BambuScanLauncher", "/fake" + launcher.path), mainTask]
        ] {
            precondition(snapshot(invalid).metrics(since: nil, gpu: nil) == .empty)
        }
        print("PASS bundled and tuned process selection, reparented services and unrelated apps")
    }

    static func testCounters() {
        let old = snapshot([launcher, mainTask, task(13, 1, "services.exe", tuned + loader)])
        let active = task(11, 10, "Bambu Scan.exe", tuned + loader, ticks: 400, rss: 3072)
        let helper = task(13, 1, "services.exe", tuned + loader, ticks: 150)
        let added = task(14, 1, "services.exe", tuned + loader, ticks: 8000)
        let current = snapshot([launcher, active, helper, added], 1200)
        let result = current.metrics(since: old, gpu: nil)
        precondition(result.cpuPercent == 175 && result.residentBytes == 6144 && result.processCount == 4)
        let recycled = task(13, 1, "services.exe", tuned + loader, birth: 11, ticks: 999)
        precondition(snapshot([launcher, active, recycled], 1200).metrics(since: old, gpu: nil).cpuPercent == 150)
        precondition(snapshot([launcher, mainTask], 1200).metrics(since: old, gpu: nil).cpuPercent == 0)
        precondition(snapshot([launcher, active], 1000).metrics(since: old, gpu: nil).cpuPercent == nil)
        precondition(snapshot([launcher, active], 900).metrics(since: old, gpu: nil).cpuPercent == nil)
        for replacement in [
            task(11, 10, "Bambu Scan.exe", tuned + loader, birth: 11),
            task(15, 10, "Bambu Scan.exe", tuned + loader),
            task(11, 10, "Bambu Scan.exe", tuned + loader, ticks: 2)
        ] {
            precondition(snapshot([launcher, replacement], 1200).metrics(since: old, gpu: nil).cpuPercent == nil)
        }
        precondition(snapshot([], 1200).metrics(since: old, gpu: nil) == .empty)
        print("PASS multicore CPU, RSS totals, PID reuse, clock changes and session resets")
    }

    static func main() {
        testMembership()
        testCounters()
        for value in [0.0, 5.5, 100.0] {
            precondition(LiveMetrics.utilization(NSNumber(value: value)) == value)
        }
        let invalid: [Any?] = [nil, "5", true, NSNull(), -1, 101, Double.nan, Double.infinity]
        for value in invalid { precondition(LiveMetrics.utilization(value) == nil) }
        print("PASS optional system GPU utilization and invalid IORegistry counters")

        // The default suite uses only synthetic process data.
        guard CommandLine.arguments.contains("--sample") else { return }
        // No running scanner software, GPU counter or special privileges are required.
        precondition(LiveMetrics.sample().cpuPercent == nil)
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            let value = LiveMetrics.sample()
            precondition((value.processCount == 0) == (value.residentBytes == nil))
            if let gpu = value.systemGPUPercent { precondition((0...100).contains(gpu)) }
        }
        print("PASS concurrent read-only sampling")
    }
}
