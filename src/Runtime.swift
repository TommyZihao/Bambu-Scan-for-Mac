import AppKit
import CryptoKit
import Darwin
import Foundation
import Metal

struct HelperFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
enum Profile: Int, CaseIterable, Identifiable {
    case tuned, safe, original
    static func recommended(memory: Int) -> Profile {
        // Conservative default on smaller unified-memory systems. Explicit choices always win.
        memory >= 32 ? .tuned : .safe
    }
    var id: Int { rawValue }
    var label: String { ["均衡优化","稳健编译","原版设置"][rawValue] }
    var summary:String {
        ["推荐 USB 3 直连 · 优化有线重连、红外内存统计与 GPU 调度","错开大型编译任务，保留原版 GPU 请求调度","不附加任何优化参数，使用原版兼容层"][rawValue]
    }
}
enum Runtime {
    static let fm = FileManager.default
    static let support = fm.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
    static let base = support.appendingPathComponent("BambuScan")
    static let exe = base.appendingPathComponent("WinePrefix/drive_c/BambuScan/Bambu Scan.exe")
    static let projects = base.appendingPathComponent("WinePrefix/drive_c/users").appendingPathComponent(NSUserName()).appendingPathComponent("Documents/BambuScan/Projects")
    static let exports = base.appendingPathComponent("SharedExports")
    static let fmSupport = support.appendingPathComponent("S1ScanHelper")
    static let metal = MTLCreateSystemDefaultDevice()
    static let ram = Int(ProcessInfo.processInfo.physicalMemory >> 30)
    struct Component {
        let name: String
        let sourceHash: String
        let hash: String
        var path: String { "lib/wine/x86_64-unix/\(name).so" }
        var payload: URL? { Bundle.main.url(forResource: name, withExtension: "so") }
        init(_ name: String, _ key: String, _ sourceHash: String) {
            self.name = name
            self.sourceHash = sourceHash
            self.hash = Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
        }
        func verified(_ file: URL?) -> Bool {
            guard let file, hash.utf8.count == 64, real(file, type: S_IFREG),
                  (try? checksum(file)) == hash else { return false }
            return command("/usr/bin/codesign", ["--verify", "--strict", file.path])
        }
    }
    static let components = [
        Component("cudart64_12", "S1BridgeDigest", "99caf1c3b50991bde7b99cea098ae2823e9719202aa7cf387c0db34984501dd7"),
        Component("wineusb", "S1USBDigest", "e0413e7a2453604fe26a22f7f700e14b3f0ac0aab3d0b70f0115500cd941cfa8"),
        Component("ntdll", "S1MemoryDigest", "bedc9d0fd1182ed5cc302cef3fae4c943aa2f88602263d60faa7c5356c747d59")
    ]
    static let appDigest = "99b983298a85a84d74a65d975ebfaf810dc5be1b6ab7a29f7007c69b4b72c8c1"
    // Changing even one component always stages a new sibling, never an in-place update.
    static func copyKey(_ hashes: [String]) -> String {
        SHA256.hash(data: Data(hashes.joined(separator: "/").utf8)).prefix(10)
            .map { String(format: "%02x", $0) }.joined()
    }
    static let root = fmSupport.appendingPathComponent("macport-0.1.2-" + copyKey(components.map(\.hash)))
        .appendingPathComponent("wine")
    static func originalsMatch(_ source: URL) -> Bool {
        components.allSatisfy {
            let file = source.appendingPathComponent($0.path)
            return real(file, type: S_IFREG) && (try? checksum(file)) == $0.sourceHash
        }
    }
    static var hasEXE: Bool {fm.fileExists(atPath: exe.path)}
    static var activeApp: NSRunningApplication? {
        // The optional WLAN lab and stock launcher share the Wine prefix.
        NSRunningApplication.runningApplications(withBundleIdentifier:"io.github.bambus1.macport").first ??
        NSRunningApplication.runningApplications(withBundleIdentifier:"io.github.tommyzihao.s1scanhelper.wlanlab.host").first
    }
    static var isRunning: Bool {activeApp != nil}
    // LaunchServices can return an app with no launchDate when its executable
    // was invoked directly. Only trust a kernel start time for this live PID.
    static func startTime(of app: NSRunningApplication?) -> Date? {
        guard let app, !app.isTerminated else { return nil }
        if let date = app.launchDate { return date }
        let pid = app.processIdentifier
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(),
              info.pbi_start_tvsec != 0, info.pbi_start_tvusec < 1_000_000,
              !app.isTerminated else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
    }
    static func checksum(_ file: URL) throws -> String {
        let data = try Data(contentsOf:file,options:.mappedIfSafe)
        return SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
    }
    static func command(_ tool: String,_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath:tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {try p.run();p.waitUntilExit();return p.terminationStatus == 0} catch {return false}
    }
    static var rosetta:Bool {command("/usr/bin/arch",["-x86_64","/usr/bin/true"])}
    static var free:Int64 {
        let attrs = try? fm.attributesOfFileSystem(forPath:NSHomeDirectory())
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? -1
    }
    static func ensurePrerequisites(_ needed:Int64) throws {
        guard metal?.supportsFamily(.metal3) == true else {throw HelperFailure("需要支持 Metal 3 的 Apple 芯片 Mac。")}
        guard rosetta else {throw HelperFailure("先安装 Rosetta 2，再点刷新。")}
        if free >= 0 && free < needed {throw HelperFailure("可用空间不足。请先腾出至少 \(needed/1000000000) GB。")}
    }
    enum CopyState { case ready, missing, damaged, unsafe }
    enum CopyLayout { case complete, missing, incomplete, unsafe }

    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    static func real(_ url: URL, type: mode_t, owned: Bool = false) -> Bool {
        var info = stat()
        guard url.isFileURL, url.path == url.resolvingSymlinksInPath().path,
              lstat(url.path, &info) == 0, info.st_mode & S_IFMT == type else { return false }
        return !owned || (info.st_uid == getuid() && info.st_mode & 0o022 == 0)
    }

    // The live, staging and recovery copies all sit two directories below
    // Application Support. Never follow redirects, even to matching bytes.
    // Older helpers created 0755 directories. Keep accepting those and 0700.
    static func copyLayout(_ wine: URL) -> CopyLayout {
        let version = wine.deletingLastPathComponent()
        let helper = version.deletingLastPathComponent()
        guard real(helper.deletingLastPathComponent(), type: S_IFDIR) else { return .unsafe }
        for folder in [helper, version, wine] {
            guard exists(folder) else { return .missing }
            guard real(folder, type: S_IFDIR, owned: true) else { return .unsafe }
        }
        var complete = true
        // Check each ancestor so that a dangling symlink cannot look like a
        // missing, repairable component. Leave unrelated Wine links alone.
        let files = ["bin/wine"] + components.map(\.path)
        for path in ["bin", "lib", "lib/wine", "lib/wine/x86_64-unix"] + files {
            let file = wine.appendingPathComponent(path)
            guard exists(file) else { complete = false; continue }
            let type = files.contains(path) ? S_IFREG : S_IFDIR
            guard real(file, type: type) else { return .unsafe }
        }
        return complete ? .complete : .incomplete
    }

    static func prepareParent(for wine: URL) throws {
        let refused = HelperFailure("独立运行目录存在链接或权限异常，已停止准备。")
        guard copyLayout(wine) != .unsafe else { throw refused }
        let version = wine.deletingLastPathComponent()
        for folder in [version.deletingLastPathComponent(), version] {
            if !exists(folder) {
                try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
            }
            guard real(folder, type: S_IFDIR, owned: true) else { throw refused }
        }
    }

    static func copyState(_ wine: URL, source: URL) -> CopyState {
        switch copyLayout(wine) {
        case .unsafe: return .unsafe
        case .missing: return .missing
        case .incomplete: return .damaged
        case .complete:
            let original = source.appendingPathComponent("bin/wine")
            guard real(original, type: S_IFREG), let digest = try? checksum(original),
                  (try? checksum(wine.appendingPathComponent("bin/wine"))) == digest,
                  verifiedBridge(in: wine) else { return .damaged }
            return .ready
        }
    }

    static func verifiedBridge(in wine: URL) -> Bool {
        guard copyLayout(wine) == .complete else { return false }
        return fm.isExecutableFile(atPath: wine.appendingPathComponent("bin/wine").path)
            && components.allSatisfy { $0.verified(wine.appendingPathComponent($0.path)) }
    }
    static func prepare(mac:URL,at destination:URL = root) throws {
        guard S1Install.verifiedMac(mac) else {throw HelperFailure("兼容层签名与 v0.1.2 不符。请核对来源与版本。")}
        let src = mac.appendingPathComponent("Contents/Resources/wine")
        guard originalsMatch(src), real(src.appendingPathComponent("bin/wine"), type: S_IFREG) else {
            throw HelperFailure("原版桥接组件不匹配，已停止准备。")
        }
        guard components.allSatisfy({ $0.verified($0.payload) }) else {
            throw HelperFailure("助手内置组件未通过校验。")
        }
        let parent = destination.deletingLastPathComponent()
        switch copyState(destination, source: src) {
        case .ready: return
        case .unsafe: throw HelperFailure("独立运行目录存在链接或权限异常，请在体检中核对。")
        case .damaged: throw HelperFailure("独立副本校验失败。请在体检中修复，或改用“稳健编译”。")
        case .missing: try prepareParent(for: destination)
        }
        let tmp = parent.appendingPathComponent(".preparing-" + UUID().uuidString)
        defer {try? fm.removeItem(at:tmp)}
        // Only clone the trusted runtime. The Wine prefix is never copied or altered.
        try fm.copyItem(at:src,to:tmp)
        guard originalsMatch(tmp) else { throw HelperFailure("Wine 副本异常，未更改原件。") }
        for library in components {
            guard let payload = library.payload else { throw HelperFailure("运行组件缺失。") }
            let destination = tmp.appendingPathComponent(library.path)
            try fm.removeItem(at: destination)
            try fm.copyItem(at: payload, to: destination)
        }
        guard copyState(tmp, source: src) == .ready, originalsMatch(src) else {
            throw HelperFailure("组件验证失败，未启用均衡优化。")
        }
        guard copyLayout(destination) == .missing,
              renamex_np(tmp.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw HelperFailure("独立运行目录已变化或不可用，未覆盖已有文件。")
        }
    }
    // Wine 11 derives the Windows ANSI code page from LC_CTYPE at startup.
    // A terminal may pass LC_ALL=C.UTF-8, which overrides LC_CTYPE and
    // gives the speckle SDK CP1252 even on a Simplified Chinese Mac.
    static func usesChinesePaths(_ language: String?) -> Bool {
        guard let language else { return false }
        let locale = Locale.Language(identifier: language)
        return locale.languageCode?.identifier == "zh" && locale.script?.identifier == "Hans"
    }

    static func environment(_ profile:Profile,memory:Int = ram,path:URL = root,
                            language: String? = Locale.preferredLanguages.first) -> [String:String] {
        var e = [String:String]()
        // v0.1.2 uses this solely to set the compile budget to a third of this amount.
        if profile != .original {e["BAMBUSCAN_ASSUME_RAM_GB"] = String(max(1,min(memory,16)))}
        if profile != .original && usesChinesePaths(language) {
            // Only the child launcher inherits this. Keep numeric and time
            // categories independent, and never rewrite an existing prefix.
            e["LC_ALL"] = ""
            e["LC_CTYPE"] = "zh_CN.UTF-8"
        }
        if profile == .tuned {
            e["BAMBUSCAN_WINE_ROOT"] = path.path
            e["S1_PHYSICAL_BUDGET"] = "1"
        }
        return e
    }
    static func checkLaunch(_ profile:Profile,mac:URL) throws -> [String:String] {
        try ensurePrerequisites(profile == .tuned && !fm.fileExists(atPath:root.path) ? 1_000_000_000 : 0)
        guard S1Install.verifiedMac(mac) else {throw HelperFailure("找不到通过校验的 macport 0.1.2。")}
        guard hasEXE else {throw HelperFailure("需要先导入拓竹 Windows 安装程序。")}
        if profile != .original && (try? checksum(exe)) != appDigest {
            throw HelperFailure("优化仅适用拓竹 01.00.00.50。请切回原版设置。")
        }
        if profile == .tuned {try prepare(mac:mac)}
        return environment(profile)
    }
}
