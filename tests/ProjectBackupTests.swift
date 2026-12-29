import Foundation
import Darwin

@main enum ProjectBackupTests {
    static let fm = FileManager.default

    static func expect<T>(_ expected: ProjectBackup.Failure, _ action: () throws -> T) throws {
        do {
            _ = try action()
            fatalError("Expected \(expected)")
        } catch let error as ProjectBackup.Failure {
            guard error == expected else { fatalError("Expected \(expected), received \(error)") }
        }
    }

    static func main() throws {
        // Only synthetic data under a disposable, canonical directory.
        guard let canonical = realpath(fm.temporaryDirectory.path, nil) else { throw ProjectBackup.Failure.io }
        defer { free(canonical) }
        let parent = URL(fileURLWithPath: String(cString: canonical)).appendingPathComponent(UUID().uuidString)
        let projects = parent.appendingPathComponent("Projects")
        let support = parent.appendingPathComponent("Support")
        let root = ProjectBackup.root(in: support)
        func make(_ url: URL) throws {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        func snapshot(_ automatic: Bool = true) throws -> ProjectBackup.Result {
            try ProjectBackup.snapshot(projects: projects, support: support, automatic: automatic)
        }
        func contents(_ url: URL) throws -> [String] {
            try fm.contentsOfDirectory(atPath: url.path).sorted()
        }
        func check(_ condition: @autoclosure () throws -> Bool, line: Int = #line) throws {
            guard try condition() else { fatalError("Unexpected result at line \(line)") }
        }
        func mode(_ url: URL) throws -> Int {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as! NSNumber).intValue
        }
        try make(support)
        defer { try? fm.removeItem(at: parent) }
        try expect(.empty) { try snapshot() }
        let scan = "scans/scan_001/scan_001.epj"
        let paused = projects.appendingPathComponent("tmp/暂停项目")
        let saved = projects.appendingPathComponent("完成项目")
        let data = paused.appendingPathComponent(scan)
        for project in [paused, saved] {
            try make(project.appendingPathComponent("scans/scan_001"))
            try make(project.appendingPathComponent("merged"))
            try Data("{}".utf8).write(to: project.appendingPathComponent("project.json"))
            try Data("bspr".utf8).write(to: project.appendingPathComponent("project.bspr"))
            try Data(#"{"frame_count":0}"#.utf8).write(to: project.appendingPathComponent("scans/scan_001/scan_meta.json"))
            try Data().write(to: project.appendingPathComponent(scan))
        }
        try expect(.empty) { try snapshot() }
        let older = saved.appendingPathComponent(scan)
        try Data("old".utf8).write(to: older)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: older.path)
        let initial = Data(repeating: 0x23, count: (1 << 20) + 5)
        try initial.write(to: data)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: data.path)
        let first = try snapshot()
        let replica = first.url.appendingPathComponent(scan)
        try check(first.created && first.url.lastPathComponent == paused.lastPathComponent)
        try check(first.url.deletingLastPathComponent().deletingLastPathComponent().path == root.path)
        try check(first.bytes > initial.count && Data(contentsOf: replica) == initial)
        try check(contents(first.url) == contents(paused))
        try check(mode(root) == 0o700 && mode(first.url) == 0o700 && mode(replica) == 0o600)
        try check(mode(data) == 0o644)
        let repeated = try snapshot(false)
        try check(!repeated.created && repeated.url.path == first.url.path)
        print("PASS paused EPJ selection, complete tree, private permissions and deduplication")

        let modified = (try fm.attributesOfItem(atPath: data.path)[.modificationDate] as! Date)
        var update = initial
        update[update.count - 1] = 9
        try update.write(to: data)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: data.path)
        try expect(.limit) {
            try ProjectBackup.snapshot(projects: projects, support: support, automatic: true, limit: first.bytes)
        }
        try expect(.full) {
            try ProjectBackup.snapshot(projects: projects, support: support, automatic: false, reserve: Int64.max)
        }
        try check(contents(root).count == 1)
        let second = try ProjectBackup.snapshot(projects: projects, support: support, automatic: false, limit: 0)
        try check(second.created && Data(contentsOf: second.url.appendingPathComponent(scan)) == update)
        try check(Data(contentsOf: replica) == initial && Data(contentsOf: data) == update)
        try check(!snapshot().created)
        print("PASS same-length edits, low-space refusal, automatic cap, manual backup and immutable history")

        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000_000_000)], ofItemAtPath: older.path)
        let before = try contents(root)
        var interrupted = false
        try expect(.changed) {
            try ProjectBackup.snapshot(projects: projects, support: support, automatic: true) { _ in
                if interrupted { return }
                interrupted = true
                do {
                    try expect(.busy) { try snapshot() }
                    try Data("new".utf8).write(to: older)
                } catch { fatalError("Simulated concurrent write failed: \(error)") }
            }
        }
        try check(interrupted && contents(root) == before && Data(contentsOf: older) == Data("new".utf8))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000_000_000)], ofItemAtPath: older.path)
        let savedCopy = try snapshot()
        try check(savedCopy.created && savedCopy.url.lastPathComponent == saved.lastPathComponent)
        print("PASS exclusion lock, concurrent-write rollback and top-level selection")

        let unsafe = saved.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: unsafe, withDestinationURL: data)
        try expect(.unsafe) { try snapshot() }
        try fm.removeItem(at: unsafe)
        try fm.linkItem(at: data, to: unsafe)
        try expect(.unsafe) { try snapshot() }
        try fm.removeItem(at: unsafe)
        try check(mkfifo(unsafe.path, 0o600) == 0)
        try expect(.unsafe) { try snapshot() }
        try fm.removeItem(at: unsafe)
        let alias = parent.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: projects)
        try expect(.unsafe) { try ProjectBackup.snapshot(projects: alias, support: support, automatic: false) }
        try expect(.unsafe) { try ProjectBackup.snapshot(projects: projects, support: saved, automatic: false) }
        try expect(.unsafe) {
            try ProjectBackup.snapshot(projects: projects.appendingPathComponent("../Projects"), support: support, automatic: false)
        }
        let other = parent.appendingPathComponent("Other")
        try make(other)
        try fm.createSymbolicLink(at: ProjectBackup.root(in: other), withDestinationURL: saved)
        try expect(.unsafe) { try ProjectBackup.snapshot(projects: projects, support: other, automatic: false) }
        try check(contents(root).count == 3 && contents(saved).count == 4)
        print("PASS rejection of symlinks, hard links, FIFO, traversal and nested destination")

        // Match a scan interval by EPJ mtime, regardless of newer unrelated projects or metadata.
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(20)
        let interval = start...end
        let after = end.addingTimeInterval(30)
        let windowSupport = parent.appendingPathComponent("Window")
        try make(windowSupport)
        let windowRoot = ProjectBackup.root(in: windowSupport)
        func setDate(_ url: URL, _ date: Date) throws {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        func byTime(_ range: ClosedRange<Date>) throws -> ProjectBackup.Result {
            try ProjectBackup.snapshot(projects: projects, support: windowSupport, automatic: true, window: range)
        }
        try setDate(data, start)
        try setDate(older, after)
        try setDate(saved.appendingPathComponent("project.json"), start)
        let placeholder = saved.appendingPathComponent("scans/scan_001/empty.epj")
        try Data().write(to: placeholder)
        try setDate(placeholder, start)
        try expect(.empty) { try byTime(start.addingTimeInterval(1)...end) }
        try check(contents(windowRoot).isEmpty)
        let matching = try byTime(start...start)
        try check(matching.created && matching.url.lastPathComponent == paused.lastPathComponent)
        let extra = paused.appendingPathComponent("scans/scan_001/extra.epj")
        try Data("more".utf8).write(to: extra)
        try setDate(extra, end)
        let multi = try byTime(interval)
        try check(multi.created && multi.url.lastPathComponent == paused.lastPathComponent)
        try check(!byTime(end...end).created)
        let history = try contents(windowRoot)
        try expect(.changed) { try byTime(start...after) }
        try check(contents(windowRoot) == history)
        print("PASS closed EPJ window, no match, zero-byte exclusion, multiple EPJs and ambiguous projects")

        // Bring a different project into the matching interval during staging.
        try Data("next".utf8).write(to: extra)
        try setDate(extra, end)
        var conflict = false
        try expect(.changed) {
            try ProjectBackup.snapshot(projects: projects, support: windowSupport, automatic: true, window: interval) { _ in
                if conflict { return }
                conflict = true
                do { try setDate(older, end) }
                catch { fatalError("Could not simulate new matching project: \(error)") }
            }
        }
        try check(conflict && contents(windowRoot) == history)
        try setDate(older, after)
        let manual = try ProjectBackup.snapshot(projects: projects, support: windowSupport, automatic: false)
        try check(manual.created && manual.url.lastPathComponent == saved.lastPathComponent)
        print("PASS commit-time ambiguity rollback and unrestricted manual latest-project selection")

        // The user selects the exact project directory, in a legacy backup or a snapshot.
        let exports = parent.appendingPathComponent("SharedExports")
        let legacy = parent.appendingPathComponent("手工备份")
        try make(exports)
        try fm.copyItem(at: first.url, to: legacy)
        let keep = exports.appendingPathComponent("existing.txt")
        try Data("keep".utf8).write(to: keep)
        func work(_ project: URL) throws -> URL {
            try ProjectBackup.workingCopy(project: project, exports: exports)
        }
        let restored = try work(legacy)
        let fresh = try work(first.url)
        let repeatedWork = try work(first.url)
        try check(Set([restored, fresh, repeatedWork]).count == 3)
        for url in [restored, fresh, repeatedWork] {
            try check(url.deletingLastPathComponent().path == exports.path)
            try check(contents(url) == contents(legacy) && mode(url) == 0o700)
            try check(mode(url.appendingPathComponent(scan)) == 0o600)
            try check(Data(contentsOf: url.appendingPathComponent(scan)) == initial)
        }
        try Data().write(to: restored.appendingPathComponent(scan))
        try fm.removeItem(at: fresh.appendingPathComponent("project.bspr"))
        try check(Data(contentsOf: replica) == initial && Data(contentsOf: legacy.appendingPathComponent(scan)) == initial)
        try check(Data(contentsOf: first.url.appendingPathComponent("project.bspr")) == Data("bspr".utf8))
        try check(Data(contentsOf: repeatedWork.appendingPathComponent(scan)) == initial)
        print("PASS unique working copies of manual and automatic backups and independent edits")

        let preserved = try contents(exports)
        try expect(.invalidProject) { try work(first.url.deletingLastPathComponent()) }
        for path in ["project.bspr", "project.json", scan] {
            let file = legacy.appendingPathComponent(path)
            let original = try Data(contentsOf: file)
            try Data().write(to: file)
            try expect(.invalidProject) { try work(legacy) }
            try fm.removeItem(at: file)
            try expect(.invalidProject) { try work(legacy) }
            try original.write(to: file)
        }
        let badLink = legacy.appendingPathComponent("unexpected")
        try fm.createSymbolicLink(at: badLink, withDestinationURL: exports)
        try expect(.unsafe) { try work(legacy) }
        try fm.removeItem(at: badLink)
        try expect(.unsafe) { try work(restored) }
        try expect(.unsafe) { try ProjectBackup.workingCopy(project: legacy, exports: legacy) }
        try expect(.unsafe) {
            try ProjectBackup.workingCopy(project: legacy, exports: legacy.appendingPathComponent("merged"))
        }
        let destinationAlias = parent.appendingPathComponent("exports-alias")
        try fm.createSymbolicLink(at: destinationAlias, withDestinationURL: exports)
        try expect(.unsafe) { try ProjectBackup.workingCopy(project: legacy, exports: destinationAlias) }
        let absent = parent.appendingPathComponent("missing-exports")
        try expect(.missingExports) { try ProjectBackup.workingCopy(project: legacy, exports: absent) }
        try check(!fm.fileExists(atPath: absent.path))
        try check(contents(exports) == preserved && Data(contentsOf: keep) == Data("keep".utf8))
        print("PASS missing or empty required files, overlap and symlink refusal, no exports overwritten")
    }
}
