import Foundation
import Darwin
import CryptoKit

/// Synchronous. Call from a background queue after pausing or finishing a scan.
enum ProjectBackup {
    struct Result {
        let url: URL
        let created: Bool
        let bytes: Int64
    }

    struct Verification {
        /// False means the files were readable, but there was no historical checksum.
        let verified: Bool
        let bytes: Int64
        let files: Int
    }

    static let automaticLimit: Int64 = 20_000_000_000
    private static let folderName = "S1ScanBackups"
    private static let receiptName = ".s1-backup.sha256"
    private static let receiptTag = "-sha256"
    private static let receiptPrefix = "S1-backup-v1 SHA256 "
    private static let receiptSize = Int64(receiptPrefix.utf8.count + 64 + 1)
    // Reject concurrent jobs even when initiated by different UI entry points.
    // Nonblocking directory locks below also protect against another process.
    private static let job = NSLock()

    static func root(in support: URL) -> URL {
        support.appendingPathComponent(folderName, isDirectory: true)
    }

    enum Failure: LocalizedError {
        case empty, invalidProject, missingExports, unsafe, changed, full, limit, busy, io, integrity

        var errorDescription: String? {
            switch self {
            case .empty: return "暂无含扫描数据的项目。请暂停或完成扫描，等数据写入后再试。"
            case .invalidProject: return "缺少必要文件或文件为空。请选择直接包含非空 project.bspr、project.json 且 scans 下有非空 EPJ 的项目目录。"
            case .missingExports: return "未找到 Bambu Scan 的 D 盘导出目录。请先确认 Bambu Scan 已安装并完成首次启动。"
            case .unsafe: return "备份路径、文件类型或权限异常。请检查软链接、硬链接及文件夹权限。"
            case .changed: return "项目发生变化或有多个匹配项目，已取消本次备份。请暂停扫描，等写入结束后手动备份并核对项目名。"
            case .full: return "磁盘空间不足。请为项目副本和至少 5 GB 可用空间留出余量。"
            case .limit: return "本次备份将超过 20 GB 自动备份上限。已有副本已保留，可手动整理或手动备份。"
            case .busy: return "另一个备份任务正在运行。"
            case .io: return "无法完成项目备份。请检查文件权限和磁盘状态。"
            case .integrity: return "完整性校验失败。副本与原件不一致，或备份校验单缺失、损坏。请保留原件，选择其他备份或重新备份。"
            }
        }
    }

    private static func problem(_ code: Int32 = errno) -> Failure {
        switch code {
        case ELOOP, ENOTDIR, EEXIST, EMLINK: return .unsafe
        case ENOSPC, EDQUOT: return .full
        case ENOENT, ESTALE: return .changed
        default: return .io
        }
    }

    // Keep all operations beneath open directory descriptors. In particular, never
    // enumerate through a symlink or use a path supplied by the project's JSON.
    private static let readFlags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK

    private static func directory(_ at: Int32, _ name: String) throws -> Int32 {
        let fd = openat(at, name, readFlags | O_DIRECTORY)
        guard fd >= 0 else { throw problem() }
        return fd
    }

    private static func names(_ fd: Int32) throws -> [String] {
        // A fresh descriptor has an independent directory offset for each pass.
        let copy = try directory(fd, ".")
        guard let stream = fdopendir(copy) else {
            let failure = problem()
            close(copy)
            throw failure
        }
        defer { closedir(stream) }
        var result = [String]()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw problem() }
                break
            }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(count), encoding: .utf8)
            }
            guard let name, !name.isEmpty else { throw Failure.unsafe }
            if name == "." || name == ".." { continue }
            guard name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !name.contains("/"), !name.contains("\\"), !name.contains(":") else { throw Failure.unsafe }
            result.append(name)
        }
        return result.sorted()
    }

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let directory: Bool
        let bytes: Int64
        let modified, nanos, changed, changeNanos: Int

        init(_ s: stat) throws {
            let kind = s.st_mode & S_IFMT
            guard kind == S_IFDIR || (kind == S_IFREG && s.st_nlink == 1 && s.st_size >= 0) else {
                throw Failure.unsafe
            }
            device = s.st_dev
            inode = s.st_ino
            directory = kind == S_IFDIR
            bytes = directory ? 0 : s.st_size
            modified = s.st_mtimespec.tv_sec
            nanos = s.st_mtimespec.tv_nsec
            changed = s.st_ctimespec.tv_sec
            changeNanos = s.st_ctimespec.tv_nsec
        }

        var time: (Int, Int) { (modified, nanos) }
        var date: Date { Date(timeIntervalSince1970: Double(modified) + Double(nanos) / 1_000_000_000) }
    }

    private static func stamp(_ fd: Int32, _ name: String = ".") throws -> Stamp {
        var s = stat()
        guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw problem() }
        return try Stamp(s)
    }

    private struct Item: Equatable {
        let path: String
        let info: Stamp

        var isScanData: Bool {
            info.bytes > 0 && path.hasPrefix("scans/") && path.lowercased().hasSuffix(".epj")
        }
    }

    private static func tree(_ fd: Int32, _ prefix: String = "", depth: Int = 0) throws -> [Item] {
        guard depth < 64 else { throw Failure.unsafe }
        var items = [Item]()
        for name in try names(fd) {
            let path = prefix + name
            let info = try stamp(fd, name)
            // Finder creates this on browsing. Stamp first so links and special
            // files remain unsafe, and a directory with this name is still data.
            if !info.directory && name == ".DS_Store" { continue }
            items.append(Item(path: path, info: info))
            if info.directory {
                let child = try directory(fd, name)
                defer { close(child) }
                items += try tree(child, path + "/", depth: depth + 1)
            }
        }
        return items
    }

    private struct Project {
        let relative: String
        let name: String
        let identity: Stamp
        let items: [Item]
        let newest: Stamp
    }

    private static func latest(_ projects: Int32, window: ClosedRange<Date>?) throws -> Project {
        var best: Project?
        func inspect(_ parent: Int32, _ prefix: String) throws {
            for name in try names(parent) {
                let info = try stamp(parent, name)
                guard info.directory, !name.hasPrefix(".") else { continue }
                let fd = try directory(parent, name)
                defer { close(fd) }
                if prefix.isEmpty && name.lowercased() == "tmp" {
                    try inspect(fd, name + "/")
                    continue
                }
                let items = try tree(fd)
                // Paused projects can have frame_count == 0 even after a large EPJ was flushed.
                let newest = items.filter { $0.isScanData && (window?.contains($0.info.date) ?? true) }
                    .max { $0.info.time < $1.info.time }
                guard let newest else { continue }
                if let previous = best {
                    // A scan interval can contain several EPJs but must identify a single project.
                    if window != nil { throw Failure.changed }
                    if newest.info.time <= previous.newest.time { continue }
                }
                best = Project(relative: prefix + name, name: name, identity: info,
                               items: items, newest: newest.info)
            }
        }
        try inspect(projects, "")
        guard let best else { throw Failure.empty }
        return best
    }

    private static func size(_ items: [Item]) throws -> Int64 {
        try items.reduce(0) { n, item in
            guard n <= Int64.max - item.info.bytes else { throw Failure.full }
            return n + item.info.bytes
        }
    }

    private static func checkSpace(_ fd: Int32, _ bytes: Int64, _ reserve: Int64) throws {
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0 else { throw problem() }
        let (available, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        guard !overflow, available >= UInt64(bytes) + UInt64(reserve) else { throw Failure.full }
    }

    private static func openFile(_ parent: Int32, _ item: Item) throws -> Int32 {
        let fd = openat(parent, item.path, readFlags)
        guard fd >= 0 else { throw problem() }
        var info = stat()
        guard fstat(fd, &info) == 0, (try? Stamp(info)) == item.info else {
            close(fd)
            throw Failure.changed
        }
        return fd
    }

    private static func readExactly(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) throws {
        var offset = 0
        while offset < count {
            let n = read(fd, buffer + offset, count - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw n == 0 ? Failure.changed : problem() }
            offset += n
        }
    }

    // Hash a deterministic, length-framed tree (including empty directories). When
    // copying, compare every byte against the other descriptor in the same pass.
    // A stored checksum never substitutes for reading the actual replica.
    private static func checksum(_ src: Int32, _ items: [Item],
                                 comparing dst: Int32? = nil, with other: [Item] = []) throws -> Data {
        if dst != nil {
            guard other.count == items.count, zip(items, other).allSatisfy({
                $0.path.utf8.elementsEqual($1.path.utf8) && $0.info.directory == $1.info.directory &&
                $0.info.bytes == $1.info.bytes
            }) else { throw Failure.integrity }
        }
        var hash = SHA256()
        hash.update(data: Data(receiptPrefix.utf8))
        let block = 1 << 20
        let a = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 16)
        let b = dst.map { _ in UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 16) }
        defer { a.deallocate(); b?.deallocate() }
        for (index, item) in items.enumerated() {
            let path = Data(item.path.utf8)
            let header = [UInt64(item.info.directory ? 1 : 0).bigEndian, UInt64(path.count).bigEndian,
                          UInt64(item.info.bytes).bigEndian]
            header.withUnsafeBytes { hash.update(bufferPointer: $0) }
            hash.update(data: path)
            if item.info.directory { continue }
            let x = try openFile(src, item)
            defer { close(x) }
            let y = try dst.map { try openFile($0, other[index]) }
            defer { if let y { close(y) } }
            var remaining = item.info.bytes
            while remaining > 0 {
                let count = min(Int(remaining), block)
                try readExactly(x, a, count)
                if let y, let b {
                    try readExactly(y, b, count)
                    guard memcmp(a, b, count) == 0 else { throw Failure.integrity }
                }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: a, count: count))
                remaining -= Int64(count)
            }
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return Data((receiptPrefix + digest + "\n").utf8)
    }

    private struct Receipt: Equatable {
        let data: Data
        let info: Stamp
    }

    // The checksum sits beside the project directory so the Bambu tree is untouched.
    // A marked snapshot must never silently downgrade to a legacy backup.
    private static func receipt(for project: Int32, container: String) throws -> Receipt? {
        let parent = try directory(project, "..")
        defer { close(parent) }
        var s = stat()
        guard fstatat(parent, receiptName, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
            guard errno == ENOENT else { throw problem() }
            if container.lowercased().hasSuffix(receiptTag) { throw Failure.integrity }
            return nil
        }
        let info = try Stamp(s)
        guard info.bytes == receiptSize else { throw Failure.integrity }
        let input = try openFile(parent, Item(path: receiptName, info: info))
        defer { close(input) }
        var data = Data(count: Int(receiptSize))
        try data.withUnsafeMutableBytes { bytes in try readExactly(input, bytes.baseAddress!, bytes.count) }
        return Receipt(data: data, info: info)
    }

    private static func writeReceipt(_ data: Data, to parent: Int32) throws {
        let output = openat(parent, receiptName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard output >= 0 else { throw problem() }
        defer { close(output) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = write(output, bytes.baseAddress! + offset, bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw problem() }
                offset += n
            }
        }
        guard fchmod(output, 0o600) == 0 else { throw problem() }
    }

    private static func copyItem(_ item: Item, _ src: Int32, _ dst: Int32) throws {
        let parts = item.path.split(separator: "/")
        let name = String(parts.last!)
        let parent = try directory(dst, parts.count == 1 ? "." : parts.dropLast().joined(separator: "/"))
        defer { close(parent) }
        if item.info.directory {
            guard mkdirat(parent, name, 0o700) == 0 else { throw problem() }
            return
        }
        let input = try openFile(src, item)
        defer { close(input) }
        let output: Int32
        if fclonefileat(input, parent, name, UInt32(CLONE_NOOWNERCOPY)) == 0 {
            output = openat(parent, name, readFlags)
            guard output >= 0 else { throw problem() }
        } else {
            guard [EXDEV, ENOTSUP, ENOSYS, EINVAL].contains(errno) else { throw problem() }
            output = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
            guard output >= 0 else { throw problem() }
            if fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) != 0 {
                let failure = problem()
                close(output)
                throw failure
            }
        }
        defer { close(output) }
        var s = stat()
        guard fstat(output, &s) == 0, s.st_uid == geteuid(), s.st_nlink == 1,
              (s.st_mode & S_IFMT) == S_IFREG, s.st_size == item.info.bytes else { throw Failure.changed }
        guard fchmod(output, 0o600) == 0 else { throw problem() }
    }

    private static func validate(_ url: URL) throws {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.path.hasPrefix("/"), url.path != "/",
              !url.path.contains("\0"), !url.pathComponents.contains(".."), !url.pathComponents.contains(".")
        else { throw Failure.unsafe }
    }

    // macOS 26's SDK does not expose removefileat. Remove only the private staging
    // directory that this invocation created, without resolving paths outside it.
    private static func discard(_ fd: Int32, depth: Int = 0) {
        guard depth <= 66, let entries = try? names(fd) else { return }
        for name in entries {
            if unlinkat(fd, name, 0) == 0 { continue }
            guard let sub = try? directory(fd, name) else { continue }
            defer { close(sub) }
            discard(sub, depth: depth + 1)
            _ = unlinkat(fd, name, AT_REMOVEDIR)
        }
    }

    static func snapshot(projects: URL, support: URL, automatic: Bool,
                         window: ClosedRange<Date>? = nil,
                         limit: Int64 = automaticLimit, reserve: Int64 = 5_000_000_000,
                         validatePause: (() -> Bool)? = nil,
                         progress: ((Int64) -> Void)? = nil) throws -> Result {
        guard job.try() else { throw Failure.busy }
        defer { job.unlock() }
        try validate(projects)
        try validate(support)
        let backups = root(in: support)
        let a = projects.path.lowercased() + "/", b = backups.path.lowercased() + "/"
        guard !a.hasPrefix(b), !b.hasPrefix(a), limit >= 0, reserve >= 0 else { throw Failure.unsafe }
        let source: Int32
        do { source = try directory(AT_FDCWD, projects.path) }
        catch Failure.changed { throw Failure.empty }
        defer { close(source) }
        let supportFD = try directory(AT_FDCWD, support.path)
        defer { close(supportFD) }
        guard mkdirat(supportFD, folderName, 0o700) == 0 || errno == EEXIST else { throw problem() }
        let dest = try directory(supportFD, folderName)
        defer { close(dest) }
        var rootInfo = stat()
        guard fstat(dest, &rootInfo) == 0, rootInfo.st_uid == geteuid(),
              rootInfo.st_mode & 0o077 == 0 else { throw Failure.unsafe }
        guard flock(dest, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }

        let project = try latest(source, window: window)
        let src = try directory(source, project.relative)
        defer { close(src) }
        // A paused scan may still be flushing its required metadata.
        guard isProject(project.items) else { throw Failure.changed }
        let total = try size(project.items)
        func recheck() throws {
            let current = try directory(AT_FDCWD, projects.path)
            defer { close(current) }
            let destNow = try stamp(AT_FDCWD, backups.path)
            guard destNow.inode == rootInfo.st_ino, destNow.device == rootInfo.st_dev,
                  try stamp(current, project.relative) == project.identity else { throw Failure.changed }
            if let window {
                let final: Project
                do { final = try latest(current, window: window) }
                catch Failure.empty { throw Failure.changed }
                guard final.relative == project.relative, final.identity == project.identity,
                      final.items == project.items else { throw Failure.changed }
            } else if try tree(src) != project.items {
                throw Failure.changed
            }
            // A long checksum pass can outlive the pause that triggered this job.
            if automatic, let validatePause, !validatePause() { throw Failure.changed }
        }

        let history = try tree(dest)
        let suffix = "/" + project.name
        // Browsing an older project in Finder may advance its directory mtime.
        // Prefer the timestamp of the checksum written when we published it.
        var receiptTimes: [String: (Int, Int)] = [:]
        for item in history where !item.info.directory && item.path.hasSuffix("/" + receiptName) {
            let parts = item.path.split(separator: "/")
            if parts.count == 2 { receiptTimes[String(parts[0])] = item.info.time }
        }
        func backupTime(_ item: Item) -> (Int, Int) {
            receiptTimes[String(item.path.prefix { $0 != "/" })] ?? item.info.time
        }
        let previous = history.filter {
            $0.info.directory && $0.path.hasSuffix(suffix) && $0.path.split(separator: "/").count == 2
                && !$0.path.hasPrefix(".")
        }.max { backupTime($0) < backupTime($1) }
        if let previous {
            let fd = try directory(dest, previous.path)
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
            let container = String(previous.path.prefix { $0 != "/" })
            do {
                if let expected = try receipt(for: fd, container: container) {
                    let old = try tree(fd)
                    let actual = try checksum(src, project.items, comparing: fd, with: old)
                    guard actual == expected.data else { throw Failure.integrity }
                    guard try stamp(dest, previous.path) == previous.info, try tree(fd) == old,
                          try receipt(for: fd, container: container) == expected else { throw Failure.changed }
                    try recheck()
                    return Result(url: backups.appendingPathComponent(previous.path, isDirectory: true),
                                  created: false, bytes: total)
                }
            } catch Failure.integrity {
                // A fresh copy from the live project is safe even if the old backup
                // is damaged or different. Keep it untouched and never reuse it.
            }
        }
        if automatic {
            guard total <= limit - receiptSize, try size(history) <= limit - receiptSize - total else {
                throw Failure.limit
            }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let final = formatter.string(from: Date()) + "-" + UUID().uuidString + receiptTag
        try publish(project.items, from: src, to: dest, as: final, subfolder: project.name,
                    total: total, reserve: reserve, progress: progress, recheck: recheck)
        return Result(url: backups.appendingPathComponent(final, isDirectory: true)
                        .appendingPathComponent(project.name, isDirectory: true), created: true, bytes: total)
    }

    // Compare filesystem identities as well as paths. macOS can expose the same
    // directories through different paths, including via the system data volume.
    private static func contains(_ ancestor: Stamp, directoryFD: Int32) throws -> Bool {
        var fd = try directory(directoryFD, ".")
        defer { close(fd) }
        while true {
            let current = try stamp(fd)
            if current.device == ancestor.device, current.inode == ancestor.inode { return true }
            let parent = try stamp(fd, "..")
            if current.device == parent.device, current.inode == parent.inode { return false }
            let next = try directory(fd, "..")
            close(fd)
            fd = next
        }
    }

    private static func isProject(_ items: [Item]) -> Bool {
        items.contains { $0.path == "project.bspr" && $0.info.bytes > 0 } &&
        items.contains { $0.path == "project.json" && $0.info.bytes > 0 } &&
        items.contains { $0.isScanData }
    }

    // Serialize manual checks, working copies and snapshots without ever blocking
    // callers waiting for another job. Revalidate both input paths at commit.
    private static func inspect<T>(_ project: URL, action: (
        _ src: Int32, _ items: [Item], _ expected: Data?, _ summary: Verification,
        _ recheck: () throws -> Void
    ) throws -> T) throws -> T {
        guard job.try() else { throw Failure.busy }
        defer { job.unlock() }
        try validate(project)
        let src: Int32
        do { src = try directory(AT_FDCWD, project.path) }
        catch Failure.changed { throw Failure.invalidProject }
        defer { close(src) }
        guard flock(src, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        let sourceID = try stamp(src)
        let container = project.deletingLastPathComponent().lastPathComponent
        let expected = try receipt(for: src, container: container)
        let invalid: Failure = expected == nil ? .invalidProject : .integrity
        // Reject a higher-level folder before inspecting any unrelated descendants.
        do {
            guard try stamp(src, "project.bspr").bytes > 0, try stamp(src, "project.json").bytes > 0,
                  try stamp(src, "scans").directory else { throw invalid }
        } catch Failure.changed { throw invalid }
        let items = try tree(src)
        guard isProject(items) else { throw invalid }
        let summary = Verification(verified: expected != nil, bytes: try size(items),
                                   files: items.reduce(0) { $0 + ($1.info.directory ? 0 : 1) })
        return try action(src, items, expected?.data, summary) {
            guard try stamp(AT_FDCWD, project.path) == sourceID, try tree(src) == items,
                  try receipt(for: src, container: container) == expected else { throw Failure.changed }
        }
    }

    /// On demand only. Legacy projects get a full read and structural checks, but
    /// no historical content claim. Never create a checksum from untrusted history.
    static func verify(project: URL) throws -> Verification {
        try inspect(project) { src, items, expected, summary, recheck in
            let actual = try checksum(src, items)
            if let expected, actual != expected { throw Failure.integrity }
            try recheck()
            return summary
        }
    }

    static func workingCopy(project: URL, exports: URL) throws -> URL {
        try restore(project: project, exports: exports).url
    }

    /// A single pass validates both the historical checksum and the working copy.
    static func restore(project: URL, exports: URL) throws -> (url: URL, verification: Verification) {
        try validate(exports)
        let a = project.path.lowercased() + "/", b = exports.path.lowercased() + "/"
        guard !a.hasPrefix(b), !b.hasPrefix(a) else { throw Failure.unsafe }
        return try inspect(project) { src, items, expected, summary, recheck in
            let dest: Int32
            do { dest = try directory(AT_FDCWD, exports.path) }
            catch Failure.changed { throw Failure.missingExports }
            defer { close(dest) }
            let destID = try stamp(dest)
            guard try !contains(stamp(src), directoryFD: dest), try !contains(destID, directoryFD: src) else {
                throw Failure.unsafe
            }
            guard flock(dest, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
            let final = "S1-Work-" + UUID().uuidString
            try publish(items, from: src, to: dest, as: final, subfolder: nil,
                        total: summary.bytes, reserve: 5_000_000_000, progress: nil, expected: expected) {
                let current = try stamp(AT_FDCWD, exports.path)
                guard current.device == destID.device, current.inode == destID.inode else { throw Failure.changed }
                try recheck()
            }
            return (exports.appendingPathComponent(final, isDirectory: true), summary)
        }
    }

    // Snapshots retain the project folder under a timestamp. Working copies
    // expose project.bspr directly inside a uniquely named directory on D:.
    private static func publish(_ items: [Item], from src: Int32, to dest: Int32, as final: String,
                                subfolder: String?, total: Int64, reserve: Int64,
                                progress: ((Int64) -> Void)?, expected: Data? = nil,
                                recheck: () throws -> Void) throws {
        let overhead = subfolder == nil ? 0 : receiptSize
        guard total <= Int64.max - overhead else { throw Failure.full }
        try checkSpace(dest, total + overhead, reserve)
        let staging = ".partial-" + UUID().uuidString
        guard mkdirat(dest, staging, 0o700) == 0 else { throw problem() }
        var published = false
        var temp: Int32 = -1
        defer {
            if !published {
                if temp >= 0 { discard(temp) }
                _ = unlinkat(dest, staging, AT_REMOVEDIR)
            }
            if temp >= 0 { close(temp) }
        }
        temp = try directory(dest, staging)
        if let subfolder {
            guard mkdirat(temp, subfolder, 0o700) == 0 else { throw problem() }
        }
        let copy = try directory(temp, subfolder ?? ".")
        defer { close(copy) }
        var done: Int64 = 0
        for item in items {
            try copyItem(item, src, copy)
            if !item.info.directory {
                done += item.info.bytes
                progress?(done)
                try checkSpace(dest, total + overhead - done, reserve)
            }
        }

        let copied = try tree(copy)
        let actual = try checksum(src, items, comparing: copy, with: copied)
        if let expected, actual != expected { throw Failure.integrity }
        if subfolder != nil {
            try writeReceipt(actual, to: temp)
            try checkSpace(dest, 0, reserve)
        }
        if let subfolder {
            guard try names(temp) == [receiptName, subfolder].sorted(),
                  try receipt(for: copy, container: final)?.data == actual else { throw Failure.integrity }
        }
        // The paths about to be published must still refer to our open directories.
        guard try tree(copy) == copied else { throw Failure.changed }
        guard try stamp(dest, staging) == stamp(temp), try stamp(temp, subfolder ?? ".") == stamp(copy) else {
            throw Failure.unsafe
        }
        try recheck()
        guard renameatx_np(dest, staging, dest, final, UInt32(RENAME_EXCL)) == 0 else { throw problem() }
        published = true
    }
}
