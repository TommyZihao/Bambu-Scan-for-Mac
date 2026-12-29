import Foundation
import CryptoKit
import Darwin

private struct S1SetupFailure: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

private struct S1Package {
    let title: String
    let source: URL
    let size: Int64
    let sha256: String
    let hosts: Set<String>

    func message(_ action: String, _ current: Int64) -> String {
        let percent = min(100, current * 100 / size)
        return "\(action)\(title) \(percent)%  ·  \(current.formatted()) / \(size.formatted()) 字节"
    }
}

// One private download session per package. Delegate callbacks run serially.
// The caller waits on a background queue, never on the UI or delegate queue.
private final class S1Transfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let package: S1Package
    private let target: URL
    private let progress: (String) -> Void
    private let done = DispatchSemaphore(value: 0)
    private var failure: Error?
    private var lastPercent: Int64 = -1
    private var saved = false

    init(_ package: S1Package, to target: URL, progress: @escaping (String) -> Void) {
        self.package = package
        self.target = target
        self.progress = progress
    }

    func run() throws {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpShouldSetCookies = false
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForRequest = 60
        settings.timeoutIntervalForResource = 3600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: settings, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: package.source)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        progress("正在连接 \(package.source.host ?? package.title)…")
        session.downloadTask(with: request).resume()
        done.wait()
        if let failure { throw failure }
        guard saved else { throw S1SetupFailure("未收到完整安装包。") }
    }

    private func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        return package.hosts.contains(host)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard allowed(request.url) else {
            failure = S1SetupFailure("下载地址跳转到了未经确认的站点。")
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten count: Int64, totalBytesExpectedToWrite total: Int64) {
        guard count <= package.size, total <= package.size else {
            failure = S1SetupFailure("安装包超过预期大小，已停止下载。")
            downloadTask.cancel()
            return
        }
        let percent = 100 * count / package.size
        if percent != lastPercent {
            lastPercent = percent
            progress(package.message("下载", count))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard failure == nil else { return }
        guard let http = downloadTask.response as? HTTPURLResponse, allowed(http.url), http.statusCode == 200 else {
            let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            failure = S1SetupFailure("下载服务未返回完整文件（HTTP \(code)）。")
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: target)
            saved = true
        } catch { failure = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if failure == nil { failure = error }
        done.signal()
    }
}

/// Synchronous operations for a background queue. Call only after the user elects to install.
enum S1Install {
    private static let fm = FileManager.default
    private static let appName = "Bambu Scan (macport).app"
    private static let executable = "Bambu Scan.exe"
    private static let macPackage = S1Package(
        title: "Mac 兼容层",
        source: URL(string: "https://github.com/Zhujingxi/bambu-scan-macport/releases/download/v0.1.2/BambuScan-0.1.2-arm64.dmg")!,
        size: 182861530,
        sha256: "c4a70991dd701e9b1e9ee2ee33ba2ff759e4a4e41c6584487dbf258d6c006c98",
        hosts: ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
    )
    private static let winPackage = S1Package(
        title: "拓竹安装包",
        source: URL(string: "https://public-cdn.bblmw.cn/general_pkg/prod/scanner_software_install/20261126_203659_251/Bambu_Scan_01.00.00.50_public_win64.exe")!,
        size: 1166013976,
        sha256: "fb4f9f0d15bfd5a819b118d2b567a25596da520d1fab309056dcfa9e2f7c0013",
        hosts: ["public-cdn.bblmw.cn"]
    )

    private static var userApps: URL { fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications") }
    private static var candidates: [URL] {
        [URL(fileURLWithPath: "/Applications"), userApps].map { $0.appendingPathComponent(appName) }
    }
    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }
    private static func realDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func execute(_ program: String, _ args: [String], _ hint: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe
        do { try process.run() }
        catch { throw S1SetupFailure(hint + " " + error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let details = String(decoding: data.suffix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw S1SetupFailure(hint + (details.isEmpty ? "" : " " + details))
        }
    }

    static func verifiedMac(_ url: URL) -> Bool {
        guard url.isFileURL, realDirectory(url) else { return false }
        // This release is ad hoc signed. Pin the actual code directory, not just the bundle ID.
        let requirement = #"identifier "io.github.bambus1.macport" and cdhash H"b00f5644dc2923478e3a74626fb71ab8fbcc88f3""#
        do {
            try execute("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, url.path], "兼容层签名与指定版本不符。")
            return true
        } catch { return false }
    }

    static func findMac() -> URL? { candidates.first(where: verifiedMac) }

    private static func temporaryFolder(in parent: URL) throws -> URL {
        let directory = parent.appendingPathComponent(".S1-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private static func prepare(_ package: S1Package, local: URL?, in folder: URL,
                                progress: @escaping (String) -> Void) throws -> URL {
        let file = folder.appendingPathComponent(package.source.lastPathComponent)
        if let local {
            let scoped = local.startAccessingSecurityScopedResource()
            defer { if scoped { local.stopAccessingSecurityScopedResource() } }
            var info = stat()
            guard local.isFileURL, lstat(local.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size == package.size else {
                throw S1SetupFailure("找不到匹配的本地文件。请选择 \(package.source.lastPathComponent)（\(package.size.formatted()) 字节）。")
            }
            progress("正在读取本地\(package.title)…")
            try fm.copyItem(at: local, to: file)
        } else {
            do { try S1Transfer(package, to: file, progress: progress).run() }
            catch { throw S1SetupFailure("下载失败，可改为选择本地 \(package.source.lastPathComponent)。\n" + error.localizedDescription) }
        }

        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var sha = SHA256()
        var read: Int64 = 0
        var last: Int64 = -1
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            read += Int64(chunk.count)
            guard read <= package.size else { throw S1SetupFailure("文件大小不匹配。") }
            sha.update(data: chunk)
            let percent = read * 100 / package.size
            if percent != last {
                last = percent
                progress(package.message("校验", read))
            }
        }
        guard read == package.size, sha.finalize().map({ String(format: "%02x", $0) }).joined() == package.sha256 else {
            throw S1SetupFailure("\(package.title)的 SHA-256 校验失败，已停止安装。请重新下载或选择指定版本的本地文件。")
        }
        return file
    }

    // Fail atomically if another installer created the target after our initial checks.
    private static func publish(_ source: URL, at destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            throw S1SetupFailure("无法放入 \(destination.lastPathComponent)，未覆盖已有文件。\(error.localizedDescription)")
        }
    }

    static func fetchMac(local: URL?, progress: @escaping (String) -> Void) throws -> URL {
        if let installed = findMac() {
            progress("已验证现有 Mac 兼容层 v0.1.2。")
            return installed
        }
        guard !candidates.contains(where: exists) else {
            throw S1SetupFailure("“应用程序”中已有同名应用，但签名或版本不同。已停止安装并保留原件。")
        }
        let work = try temporaryFolder(in: fm.temporaryDirectory)
        var mounted = false
        defer { if !mounted { try? fm.removeItem(at: work) } }
        let dmg = try prepare(macPackage, local: local, in: work, progress: progress)
        let mount = work.appendingPathComponent("Disk", isDirectory: true)
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        let detach = ["detach", mount.path]
        let ejectError = "无法推出安装映像，请在访达中推出。"
        progress("正在只读挂载安装映像…")
        try execute("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, dmg.path], "无法挂载安装映像。")
        mounted = true
        defer {
            if mounted {
                do { try execute("/usr/bin/hdiutil", detach, ejectError); mounted = false }
                catch { progress(ejectError + " 临时目录：\(work.path)") }
            }
        }
        let origin = mount.appendingPathComponent(appName)
        progress("正在验证兼容层签名…")
        guard verifiedMac(origin) else { throw S1SetupFailure("映像内的应用签名与 v0.1.2 不匹配。") }
        if !exists(userApps) { try fm.createDirectory(at: userApps, withIntermediateDirectories: false) }
        guard realDirectory(userApps) else { throw S1SetupFailure("用户应用程序目录不可用。") }
        let staging = try temporaryFolder(in: userApps)
        defer { try? fm.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(appName)
        progress("正在安装到用户的“应用程序”目录…")
        try execute("/usr/bin/ditto", [origin.path, copy.path], "无法复制 Mac 兼容层。")
        try execute("/usr/bin/hdiutil", detach, ejectError)
        mounted = false
        guard verifiedMac(copy) else { throw S1SetupFailure("安装副本的签名校验未通过。") }
        let result = userApps.appendingPathComponent(appName)
        try publish(copy, at: result)
        progress("Mac 兼容层已安装并通过校验。")
        return result
    }

    // Upstream may have created empty program folders before setup. Never merge into a populated one.
    private static func checkEmpty(_ url: URL) throws {
        guard exists(url) else { return }
        guard realDirectory(url), try fm.contentsOfDirectory(atPath: url.path).isEmpty else {
            throw S1SetupFailure("检测到已有的 Bambu Scan 文件，已停止导入，以免覆盖数据。")
        }
    }

    private static func installFolder(_ folder: URL, to destination: URL) throws {
        if !exists(destination) { try publish(folder, at: destination); return }
        try checkEmpty(destination)
        let children = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        // Publish the main executable last when filling an existing empty directory.
        for child in children.sorted(by: { $0.lastPathComponent != executable && $1.lastPathComponent == executable }) {
            try publish(child, at: destination.appendingPathComponent(child.lastPathComponent))
        }
        // A pre-existing empty destination was filled one child at a time.
        _ = rmdir(folder.path)
    }

    static func importSoftware(mac: URL, local: URL?, progress: @escaping (String) -> Void) throws {
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/BambuScan")
        let drive = base.appendingPathComponent("WinePrefix/drive_c")
        let program = drive.appendingPathComponent("BambuScan")
        let firmware = drive.appendingPathComponent("ProgramData/BambuScan")
        let exe = program.appendingPathComponent(executable)
        if exists(exe) {
            progress("检测到已安装的 Bambu Scan，已跳过导入并保留原有数据。")
            return
        }
        guard verifiedMac(mac) else { throw S1SetupFailure("Mac 兼容层验证失败。请先安装 v0.1.2。") }
        let parents = [base, base.appendingPathComponent("WinePrefix"), drive, drive.appendingPathComponent("ProgramData")]
        for url in parents where exists(url) && !realDirectory(url) {
            throw S1SetupFailure("安装路径存在链接或其他文件，已停止导入。")
        }
        try checkEmpty(program)
        try checkEmpty(firmware)
        let work = try temporaryFolder(in: fm.temporaryDirectory)
        defer { try? fm.removeItem(at: work) }
        let file = try prepare(winPackage, local: local, in: work, progress: progress)
        guard verifiedMac(mac) else { throw S1SetupFailure("Mac 兼容层已变化，已停止导入。") }
        let launcher = mac.appendingPathComponent("Contents/MacOS/BambuScanLauncher")
        let extracted = work.appendingPathComponent("Extracted", isDirectory: true)
        progress("正在解包拓竹软件，原有扫描项目保持不变…")
        // --out confines extraction to the scratch directory. Upstream rechecks the SHA-256.
        try execute(launcher.path, ["--import-installer", file.path, "--out", extracted.path],
                    "导入失败。请确认兼容层已获 macOS 允许运行。")
        guard fm.fileExists(atPath: extracted.appendingPathComponent(executable).path) else {
            throw S1SetupFailure("未找到拓竹主程序，已停止导入。")
        }
        for url in parents {
            if !exists(url) { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
            guard realDirectory(url) else { throw S1SetupFailure("检测到安装目录变化，已停止导入。") }
        }
        try checkEmpty(program)
        try checkEmpty(firmware)
        let offlineFiles = extracted.appendingPathComponent("ProgramData_BambuScan")
        if exists(offlineFiles) { try installFolder(offlineFiles, to: firmware) }
        try installFolder(extracted, to: program)
        progress("已成功导入 Bambu Scan 01.00.00.50。")
    }
}
