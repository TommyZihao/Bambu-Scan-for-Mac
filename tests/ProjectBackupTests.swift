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
        let scratch = ProcessInfo.processInfo.environment["S1_BACKUP_TEST_TMP"] ?? fm.temporaryDirectory.path
        guard let canonical = realpath(scratch, nil) else { throw ProjectBackup.Failure.io }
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
        let verified = try ProjectBackup.verify(project: first.url)
        try check(verified.verified && verified.bytes == first.bytes && verified.files == 4)
        let manifest = first.url.deletingLastPathComponent().appendingPathComponent(".s1-backup.sha256")
        try check(mode(manifest) == 0o600 && !contents(first.url).contains(manifest.lastPathComponent))
        let receipt = try Data(contentsOf: manifest)
        try check(receipt.count < 128 && !String(decoding: receipt, as: UTF8.self).contains(paused.lastPathComponent))
        // Independent SHA-256 fixture pins the v1 framing across future releases.
        let fixture = "S1-backup-v1 SHA256 86d42d9f59273ccea717509abffd06129ffd7578394cfc96e4c687dccb13bdea\n"
        try check(receipt == Data(fixture.utf8))
        print("PASS paused EPJ selection, complete tree, private permissions and deduplication")

        // A 1.3 snapshot has a timestamp/UUID container and a project, without a receipt.
        do {
            let upgrade = parent.appendingPathComponent("Upgrade")
            let history = upgrade.appendingPathComponent("S1ScanBackups")
            let old = history.appendingPathComponent("20231114-221320-000-" + UUID().uuidString)
            let previous = old.appendingPathComponent(paused.lastPathComponent)
            try make(old)
            try fm.copyItem(at: first.url, to: previous)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                 ofItemAtPath: previous.path)
            try check(ProjectBackup.root(in: upgrade).path == history.path)
            let legacy = try ProjectBackup.verify(project: previous)
            try check(!legacy.verified && legacy.bytes == first.bytes)
            let exactLimit = legacy.bytes + first.bytes + Int64(receipt.count)
            func upgradedSnapshot(_ limit: Int64) throws -> ProjectBackup.Result {
                try ProjectBackup.snapshot(projects: projects, support: upgrade, automatic: true, limit: limit)
            }
            try expect(.limit) { try upgradedSnapshot(exactLimit - 1) }
            try check(contents(history) == [old.lastPathComponent])
            let fresh = try upgradedSnapshot(exactLimit)
            let container = fresh.url.deletingLastPathComponent()
            try check(fresh.created && fresh.bytes == first.bytes && fresh.url.path != previous.path)
            try check(container.lastPathComponent.hasSuffix("-sha256") && fresh.url.lastPathComponent == paused.lastPathComponent)
            try check(Data(contentsOf: container.appendingPathComponent(manifest.lastPathComponent)) == receipt)
            try check(ProjectBackup.verify(project: fresh.url).verified)
            let reused = try upgradedSnapshot(exactLimit)
            try check(!reused.created && reused.url.path == fresh.url.path && contents(history).count == 2)
            try check(contents(old) == [paused.lastPathComponent] && Data(contentsOf: previous.appendingPathComponent(scan)) == initial)
            try check(!ProjectBackup.verify(project: previous).verified)
            print("PASS 1.3 snapshot preserved, counted toward cap, upgraded separately and reused at exact limit")
        }

        let finder = first.url.appendingPathComponent(".DS_Store")
        let nestedFinder = first.url.appendingPathComponent("scans/scan_001/.DS_Store")
        let finderBytes = Data("Finder metadata".utf8)
        try finderBytes.write(to: finder)
        try finderBytes.write(to: nestedFinder)
        let browsed = try ProjectBackup.verify(project: first.url)
        try check(browsed.verified && browsed.bytes == first.bytes && browsed.files == verified.files)
        try check(!snapshot().created && contents(root).count == 1)
        let finderExports = parent.appendingPathComponent("FinderExports")
        try make(finderExports)
        let clean = try ProjectBackup.restore(project: first.url, exports: finderExports)
        try check(clean.verification.verified && !contents(clean.url).contains(".DS_Store"))
        try check(!contents(clean.url.appendingPathComponent("scans/scan_001")).contains(".DS_Store"))
        try check(Data(contentsOf: finder) == finderBytes && Data(contentsOf: nestedFinder) == finderBytes)
        try fm.removeItem(at: finder)
        try fm.removeItem(at: nestedFinder)
        try make(finder)
        try expect(.integrity) { try ProjectBackup.verify(project: first.url) }
        try fm.removeItem(at: finder)
        try fm.createSymbolicLink(at: finder, withDestinationURL: data)
        try expect(.unsafe) { try ProjectBackup.verify(project: first.url) }
        try fm.removeItem(at: finder)
        try fm.linkItem(at: data, to: finder)
        try expect(.unsafe) { try ProjectBackup.verify(project: first.url) }
        try fm.removeItem(at: finder)
        try check(mkfifo(finder.path, 0o600) == 0)
        try expect(.unsafe) { try ProjectBackup.verify(project: first.url) }
        try fm.removeItem(at: finder)
        print("PASS Finder metadata ignored on verification, reuse and restore, with all type checks intact")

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
        let liveFinder = paused.appendingPathComponent(".DS_Store")
        try finderBytes.write(to: liveFinder)
        let second = try ProjectBackup.snapshot(projects: projects, support: support, automatic: false, limit: 0)
        try check(second.created && Data(contentsOf: second.url.appendingPathComponent(scan)) == update)
        try check(!contents(second.url).contains(".DS_Store") && Data(contentsOf: liveFinder) == finderBytes)
        try fm.removeItem(at: liveFinder)
        try check(Data(contentsOf: replica) == initial && Data(contentsOf: data) == update)
        try check(!snapshot().created)
        try finderBytes.write(to: finder)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_100_000_000)], ofItemAtPath: first.url.path)
        let afterBrowsing = try snapshot()
        try check(!afterBrowsing.created && afterBrowsing.url.path == second.url.path && contents(root).count == 2)
        try fm.removeItem(at: finder)
        print("PASS same-length edits, low-space refusal, automatic cap, manual backup and immutable history")

        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000_000_000)], ofItemAtPath: older.path)
        let before = try contents(root)
        var interrupted = false
        try expect(.changed) {
            try ProjectBackup.snapshot(projects: projects, support: support, automatic: true, progress: { _ in
                if interrupted { return }
                interrupted = true
                do {
                    try expect(.busy) { try snapshot() }
                    try expect(.busy) { try ProjectBackup.verify(project: first.url) }
                    try Data("new".utf8).write(to: older)
                } catch { fatalError("Simulated concurrent write failed: \(error)") }
            })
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
            try ProjectBackup.snapshot(projects: projects, support: windowSupport, automatic: true, window: interval, progress: { _ in
                if conflict { return }
                conflict = true
                do { try setDate(older, end) }
                catch { fatalError("Could not simulate new matching project: \(error)") }
            })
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
        let legacyCheck = try ProjectBackup.verify(project: legacy)
        try check(!legacyCheck.verified && legacyCheck.bytes == first.bytes && legacyCheck.files == 4)
        let manualRestore = try ProjectBackup.restore(project: legacy, exports: exports)
        let restored = manualRestore.url
        let signedRestore = try ProjectBackup.restore(project: first.url, exports: exports)
        let fresh = signedRestore.url
        try check(!manualRestore.verification.verified && signedRestore.verification.verified)
        try check(signedRestore.verification.bytes == first.bytes && signedRestore.verification.files == 4)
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

        func damaged() throws {
            try expect(.integrity) { try ProjectBackup.verify(project: first.url) }
            try expect(.integrity) { try work(first.url) }
            try check(contents(exports) == preserved)
        }
        // Same-length corruption at the last byte of a multi-block EPJ, with its mtime restored.
        let previousTime = try fm.attributesOfItem(atPath: replica.path)[.modificationDate] as! Date
        try update.write(to: replica)
        try setDate(replica, previousTime)
        try damaged()
        try initial.write(to: replica)
        let renamed = first.url.appendingPathComponent("merged-renamed")
        let merged = first.url.appendingPathComponent("merged")
        try fm.moveItem(at: merged, to: renamed)
        try damaged()
        try fm.moveItem(at: renamed, to: merged)
        let extraFile = merged.appendingPathComponent("extra")
        try Data().write(to: extraFile)
        try damaged()
        try fm.removeItem(at: extraFile)
        let json = first.url.appendingPathComponent("project.json")
        try fm.removeItem(at: json)
        try damaged()
        try Data("{}".utf8).write(to: json)
        try check(ProjectBackup.verify(project: first.url).verified)
        print("PASS full-tree SHA-256 catches equal-size EPJ damage, directory renames and added or missing files")

        var invalidReceipt = receipt
        invalidReceipt[invalidReceipt.count - 2] ^= 1
        try invalidReceipt.write(to: manifest)
        try damaged()
        try Data("invalid".utf8).write(to: manifest)
        try damaged()
        try fm.removeItem(at: manifest)
        try damaged()
        try fm.createSymbolicLink(at: manifest, withDestinationURL: replica)
        try expect(.unsafe) { try ProjectBackup.verify(project: first.url) }
        try expect(.unsafe) { try work(first.url) }
        try fm.removeItem(at: manifest)
        try receipt.write(to: manifest)
        try check(ProjectBackup.verify(project: first.url).verified)
        try check(contents(exports) == preserved && Data(contentsOf: replica) == initial)
        print("PASS malformed, altered, missing and symlinked checksums never downgrade to legacy recovery")

        let isolated = parent.appendingPathComponent("Isolated")
        try make(isolated)
        let isolatedRoot = ProjectBackup.root(in: isolated)
        func isolatedCopy() throws -> ProjectBackup.Result {
            try ProjectBackup.snapshot(projects: projects, support: isolated, automatic: true, window: interval)
        }
        var sabotaged = false
        try expect(.integrity) {
            try ProjectBackup.snapshot(projects: projects, support: isolated, automatic: false, window: interval, progress: { _ in
                if sabotaged { return }
                do {
                    let staging = try contents(isolatedRoot).first { $0.hasPrefix(".partial-") }!
                    let target = isolatedRoot.appendingPathComponent(staging).appendingPathComponent(paused.lastPathComponent)
                        .appendingPathComponent("project.bspr")
                    guard fm.fileExists(atPath: target.path) else { return }
                    try Data("bad!".utf8).write(to: target)
                    sabotaged = true
                } catch { fatalError("Could not simulate damage during staging: \(error)") }
            })
        }
        try check(sabotaged && contents(isolatedRoot).isEmpty)
        try check(Data(contentsOf: paused.appendingPathComponent("project.bspr")) == Data("bspr".utf8))
        var pausedStill = true
        var checks = 0
        func confirmPause() -> Bool {
            checks += 1
            return pausedStill
        }
        try expect(.changed) {
            try ProjectBackup.snapshot(projects: projects, support: isolated, automatic: true, window: interval,
                                       validatePause: confirmPause, progress: { _ in pausedStill = false })
        }
        try check(checks == 1 && !pausedStill && contents(isolatedRoot).isEmpty)
        pausedStill = true
        let oldCopy = try ProjectBackup.snapshot(projects: projects, support: isolated, automatic: true,
                                                 window: interval, validatePause: confirmPause)
        try check(checks == 2 && oldCopy.created)
        pausedStill = false
        try expect(.changed) {
            try ProjectBackup.snapshot(projects: projects, support: isolated, automatic: true,
                                       window: interval, validatePause: confirmPause)
        }
        try check(checks == 3 && contents(isolatedRoot).count == 1)
        let independent = try ProjectBackup.snapshot(projects: projects, support: isolated, automatic: false,
                                                      window: interval, validatePause: confirmPause)
        try check(!independent.created && checks == 3 && independent.url.path == oldCopy.url.path)
        print("PASS pause expiration cancels automatic commit and reuse, leaving manual backup independent")
        let oldManifest = oldCopy.url.deletingLastPathComponent().appendingPathComponent(".s1-backup.sha256")
        try invalidReceipt.write(to: oldManifest)
        let replacement = try isolatedCopy()
        try check(replacement.created && replacement.url != oldCopy.url)
        try check(Data(contentsOf: oldManifest) == invalidReceipt && ProjectBackup.verify(project: replacement.url).verified)
        try check(!isolatedCopy().created && contents(isolatedRoot).count == 2)
        try expect(.integrity) { try work(oldCopy.url) }
        try check(contents(exports) == preserved)
        print("PASS corrupt staging rollback and fresh independent snapshot instead of reusing a corrupt checksum")

        if CommandLine.arguments.contains("--benchmark") {
            try benchmark(in: parent)
        }
    }

    // Explicit opt-in. The timed portion excludes fixture creation and cleanup.
    private static func benchmark(in folder: URL) throws {
        let projects = folder.appendingPathComponent("BenchProjects")
        let support = folder.appendingPathComponent("BenchSupport")
        let project = projects.appendingPathComponent("Synthetic")
        let scans = project.appendingPathComponent("scans/scan_001")
        try fm.createDirectory(at: scans, withIntermediateDirectories: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: project.appendingPathComponent("project.json"))
        try Data("bench".utf8).write(to: project.appendingPathComponent("project.bspr"))
        let epj = scans.appendingPathComponent("scan_001.epj")
        try Data().write(to: epj)
        let file = try FileHandle(forWritingTo: epj)
        let chunk = Data(repeating: 0x34, count: 1 << 20)
        for _ in 0..<512 { try file.write(contentsOf: chunk) }
        try file.synchronize()
        try file.close()
        func time<T>(_ name: String, _ body: () throws -> T) throws -> T {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try body()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            print("BENCH synthetic 512 MiB " + name + String(format: " %.1f ms", ms))
            return result
        }
        let first = try time("snapshot") {
            try ProjectBackup.snapshot(projects: projects, support: support, automatic: true)
        }
        for _ in 0..<5 {
            let status = try time("verify") { try ProjectBackup.verify(project: first.url) }
            guard status.verified, status.bytes == (512 << 20) + 7 else { throw ProjectBackup.Failure.integrity }
        }
        let same = try time("reuse") {
            try ProjectBackup.snapshot(projects: projects, support: support, automatic: false)
        }
        guard !same.created, same.url.path == first.url.path else { throw ProjectBackup.Failure.integrity }
    }
}
