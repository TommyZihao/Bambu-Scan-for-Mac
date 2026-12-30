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
        ["错开大型编译任务，启用 GPU 请求公平排队（实验性）","错开大型编译任务，保留原版 GPU 请求调度","不附加任何优化参数，使用原版兼容层"][rawValue]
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
    static let bridgePath = "lib/wine/x86_64-unix/cudart64_12.so"
    static let originalDigest = "99caf1c3b50991bde7b99cea098ae2823e9719202aa7cf387c0db34984501dd7"
    static let appDigest = "99b983298a85a84d74a65d975ebfaf810dc5be1b6ab7a29f7007c69b4b72c8c1"
    static let bridgeHash = Bundle.main.object(forInfoDictionaryKey: "S1BridgeDigest") as? String ?? ""
    static var root: URL {fmSupport.appendingPathComponent("macport-0.1.2-" + String(bridgeHash.prefix(12))).appendingPathComponent("wine")}
    static var hasEXE: Bool {fm.fileExists(atPath: exe.path)}
    static var activeApp: NSRunningApplication? {NSRunningApplication.runningApplications(withBundleIdentifier:"io.github.bambus1.macport").first}
    static var isRunning: Bool {activeApp != nil}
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
        for path in ["bin", "lib", "lib/wine", "lib/wine/x86_64-unix", "bin/wine", bridgePath] {
            let file = wine.appendingPathComponent(path)
            guard exists(file) else { complete = false; continue }
            let type = path == "bin/wine" || path == bridgePath ? S_IFREG : S_IFDIR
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
        let lib = wine.appendingPathComponent(bridgePath)
        return !bridgeHash.isEmpty && fm.isExecutableFile(atPath:wine.appendingPathComponent("bin/wine").path)
            && (try? checksum(lib)) == bridgeHash
            && command("/usr/bin/codesign",["--verify","--strict",lib.path])
    }
    static func prepare(mac:URL,at destination:URL = root) throws {
        guard S1Install.verifiedMac(mac) else {throw HelperFailure("兼容层签名与 v0.1.2 不符。请核对来源与版本。")}
        let src = mac.appendingPathComponent("Contents/Resources/wine")
        guard real(src.appendingPathComponent(bridgePath), type: S_IFREG),
              real(src.appendingPathComponent("bin/wine"), type: S_IFREG),
              try checksum(src.appendingPathComponent(bridgePath)) == originalDigest else {
            throw HelperFailure("原版桥接组件不匹配，已停止准备。")
        }
        guard let bridge = Bundle.main.url(forResource:"cudart64_12",withExtension:"so"),
              real(bridge, type: S_IFREG), bridgeHash.utf8.count == 64,
              try checksum(bridge) == bridgeHash else {throw HelperFailure("助手内置组件未通过校验。")}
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
        let replace = tmp.appendingPathComponent(bridgePath)
        guard replace.resolvingSymlinksInPath().standardizedFileURL.path == replace.standardizedFileURL.path,
              try checksum(replace) == originalDigest else {throw HelperFailure("Wine 副本异常，未更改原件。")}
        try fm.removeItem(at:replace)
        try fm.copyItem(at:bridge,to:replace)
        guard copyState(tmp, source: src) == .ready, try checksum(src.appendingPathComponent(bridgePath)) == originalDigest else {
            throw HelperFailure("组件验证失败，未启用均衡优化。")
        }
        guard copyLayout(destination) == .missing,
              renamex_np(tmp.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw HelperFailure("独立运行目录已变化或不可用，未覆盖已有文件。")
        }
    }
    static func environment(_ profile:Profile,memory:Int = ram,path:URL = root) -> [String:String] {
        var e = [String:String]()
        // v0.1.2 uses this solely to set the compile budget to a third of this amount.
        if profile != .original {e["BAMBUSCAN_ASSUME_RAM_GB"] = String(max(1,min(memory,16)))}
        if profile == .tuned {e["BAMBUSCAN_WINE_ROOT"]=path.path}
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
