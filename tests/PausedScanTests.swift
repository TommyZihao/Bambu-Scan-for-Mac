import Foundation

/// Exercise the pick -> copy -> recheck -> publish path with real file dates,
/// including a resume between the first read and the atomic rename.
@main enum PausedScanTests {
    static func main() throws {
        let fm = FileManager.default
        guard let path = realpath(fm.temporaryDirectory.path, nil) else { throw ProjectBackup.Failure.io }
        defer { free(path) }
        let root = URL(fileURLWithPath:String(cString:path)).appendingPathComponent(UUID().uuidString)
        func directory(_ path: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
            return url
        }
        let wine = try directory("Logs").appendingPathComponent("wine.log")
        defer { try? fm.removeItem(at:root) }
        let log = try directory("WinePrefix/drive_c/users/\(NSUserName())/AppData/Local/BambuScan/Log/20300701_095950")
            .appendingPathComponent("plugin_match_speckle.log")
        let project = try directory("Projects/tmp/sample")
        let epj = try directory("Projects/tmp/sample/scans/scan_001").appendingPathComponent("scan_001.epj")
        let support = try directory("Support"), exports = try directory("Exports")
        let projects = root.appendingPathComponent("Projects")
        let clock = DateFormatter()
        clock.locale = Locale(identifier:"en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let now = clock.date(from:"2030-07-01 10:00:06.000")!
        let launch = now.addingTimeInterval(-20)
        let prefix = "[2030-07-01 10:00:0"
        func write(_ s: String, to file: URL) throws {
            try Data(s.utf8).write(to:file, options:.atomic)
        }
        try write("a", to:project.appendingPathComponent("project.bspr"))
        try write("{}", to:project.appendingPathComponent("project.json"))
        try write("example scan", to:epj)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-3)], ofItemAtPath:epj.path)
        let active = prefix + "0.000] scan_mode 1 light_source_mode 0 laser_line_mode -1\n" +
            prefix + "1.000] Scan status changed from 6 to 7\n"
        let paused = active + prefix + "3.100] [PauseScan:100] Pause scan.\n" +
            prefix + "3.200] Scan status changed from 7 to 8\n" +
            prefix + "3.300] Async scan pause finished: error_code=0, scan_status=8, online=true, home_blocked=false\n"
        try write(active, to:wine)
        try write(prefix + "2.000] [plugin_match_speckle] save frame data with main thread, match result=true, color_image_frame_id:1, alg_success_frame_index:0,save_color_image_index:0\n",to:log)
        let monitor = InfraredMonitor()
        func current() throws -> InfraredStats {
            guard let result = monitor.recent(base:root,since:launch,now:now) else { throw ProjectBackup.Failure.empty }
            return result
        }
        var trigger = InfraredBackupTrigger()
        let first = try current()
        precondition(!trigger.update(first,enabled:true,running:true))
        try write(paused, to:wine)
        let last = try current()
        precondition(trigger.update(last,enabled:true,running:true))
        precondition(!trigger.update(last,enabled:true,running:true))
        let request = PausedScan.infrared(last)
        var pending = PendingPause()
        precondition(!pending.store(request, since:launch))
        precondition(pending.store(request, since:now))
        precondition(pending.take()?.launch == now && !pending.waiting && pending.take() == nil)
        func window() -> ClosedRange<Date>? { request.window(base:root,since:launch,now:now) }
        guard let range = window() else { throw ProjectBackup.Failure.changed }
        func backup(resume: Bool) throws -> ProjectBackup.Result {
            try ProjectBackup.snapshot(projects:projects,support:support,automatic:true,window:range,
                validatePause:{ window() == range }, progress:{ _ in
                    if resume { try! write(paused + prefix + "4.000] Scan status changed from 8 to 7\n",to:wine) }
                })
        }
        do { _ = try backup(resume:true); fatalError("published during resume") }
        catch ProjectBackup.Failure.changed {}
        let items = try fm.contentsOfDirectory(atPath:ProjectBackup.root(in:support).path)
        precondition(items.isEmpty && window() == nil)
        try write(paused, to:wine)
        let saved = try backup(resume:false)
        let check = try ProjectBackup.verify(project:saved.url)
        let work = try ProjectBackup.restore(project:saved.url,exports:exports)
        precondition(check.verified && work.verification.verified && check.files == 3 && saved.created)
        let duplicate = try backup(resume:false)
        precondition(!duplicate.created && duplicate.url == saved.url)
        print("PASS infrared pause -> unique EPJ -> snapshot -> verify -> restore, deduplication and resume rollback")
    }
}
