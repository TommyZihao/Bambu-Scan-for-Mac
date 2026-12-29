import AppKit
import CryptoKit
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
    static func verifiedBridge(in wine: URL) -> Bool {
        let lib = wine.appendingPathComponent(bridgePath)
        return !bridgeHash.isEmpty && fm.isExecutableFile(atPath:wine.appendingPathComponent("bin/wine").path)
            && (try? checksum(lib)) == bridgeHash
            && command("/usr/bin/codesign",["--verify","--strict",lib.path])
    }
    static func prepare(mac:URL,at destination:URL = root) throws {
        guard S1Install.verifiedMac(mac) else {throw HelperFailure("兼容层签名与 v0.1.2 不符。请核对来源与版本。")}
        let src = mac.appendingPathComponent("Contents/Resources/wine")
        guard try checksum(src.appendingPathComponent(bridgePath)) == originalDigest else {
            throw HelperFailure("原版桥接组件不匹配，已停止准备。")
        }
        guard let bridge = Bundle.main.url(forResource:"cudart64_12",withExtension:"so"),
              !bridgeHash.isEmpty, try checksum(bridge) == bridgeHash else {throw HelperFailure("助手内置组件未通过校验。")}
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at:parent,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        guard parent.standardizedFileURL.path == parent.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw HelperFailure("运行目录含重定向。请使用原版设置。")
        }
        if fm.fileExists(atPath:destination.path) {
            guard verifiedBridge(in:destination),try checksum(destination.appendingPathComponent("bin/wine")) == checksum(src.appendingPathComponent("bin/wine")) else {
                throw HelperFailure("独立副本校验失败。可先改用“稳健编译”，原版未改动。")
            }
            return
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
        guard verifiedBridge(in:tmp),try checksum(src.appendingPathComponent(bridgePath)) == originalDigest else {
            throw HelperFailure("组件验证失败，未启用均衡优化。")
        }
        try fm.moveItem(at:tmp,to:destination)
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
