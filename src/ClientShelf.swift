import Foundation
import CryptoKit
import Darwin

/// Versioned copies of the application folder only. Never exchange the Wine prefix,
/// ProgramData, registry, scanner firmware, user projects or exports.
struct ClientShelf: Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        let version: String
        let seal: String
        var id: String { version + "-" + seal }
    }
    let active: URL
    let root: URL
    let versions: [String:String]
    static let local = ClientShelf(active: Runtime.exe.deletingLastPathComponent(),
                                   root: Runtime.fmSupport.appendingPathComponent("ClientShelf"),
                                   versions: [Runtime.appDigest: Compatibility.clientVersion])
    private var fm: FileManager { .default }
    private var unsafe: HelperFailure { HelperFailure("客户端目录或校验值异常。请保留原文件，重新核对版本。") }

    func list() -> [Entry] {
        guard Runtime.real(root, type:S_IFDIR, owned:true),
              let names = try? fm.contentsOfDirectory(atPath:root.path) else { return [] }
        return names.sorted().compactMap { name in
            let parts = name.split(separator:"-")
            guard parts.count == 2, versions.values.contains(String(parts[0])),
                  parts[1].range(of:#"^[a-f0-9]{64}\z"#,options:.regularExpression) != nil,
                  Runtime.real(root.appendingPathComponent(name), type:S_IFDIR, owned:true) else { return nil }
            return Entry(version:String(parts[0]), seal:String(parts[1]))
        }
    }

    func inspect(_ app: URL) throws -> Entry {
        let exe = app.appendingPathComponent("Bambu Scan.exe")
        guard Runtime.real(app,type:S_IFDIR,owned:true), Runtime.real(exe,type:S_IFREG),
              let version = versions[try Runtime.checksum(exe)] else { throw unsafe }
        // Build descendants from the verified root. Foundation enumerators
        // can change the /var spelling of temporary paths on macOS.
        var pending = [app], rows = [String]()
        while let dir = pending.popLast() {
            for child in try fm.contentsOfDirectory(atPath:dir.path) {
                guard rows.count < 25_000 else { throw unsafe }
                let file = dir.appendingPathComponent(child)
                let name = Data(file.path.dropFirst(app.path.count + 1).utf8).base64EncodedString()
                if Runtime.real(file,type:S_IFDIR) {
                    rows.append(name + ":D")
                    pending.append(file)
                } else {
                    guard Runtime.real(file,type:S_IFREG) else { throw unsafe }
                    rows.append(name + ":" + (try Runtime.checksum(file)))
                }
            }
        }
        guard !rows.isEmpty else { throw unsafe }
        let seal = SHA256.hash(data:Data(rows.sorted().joined(separator:"\n").utf8))
            .map { String(format:"%02x",$0) }.joined()
        return Entry(version:version, seal:seal)
    }

    /// No in-place write to an installed program. Refuse concurrent operations.
    func perform(select target: Entry?, idle: () -> Bool) throws -> String {
        let running = HelperFailure("请先保存并退出 Bambu Scan，等旧进程结束再试。")
        guard idle() else { throw running }
        if !Runtime.exists(root) {
            try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        }
        guard Runtime.real(root,type:S_IFDIR,owned:true), Runtime.real(active.deletingLastPathComponent(),type:S_IFDIR,owned:true) else { throw unsafe }
        let fd = open(root.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw unsafe }
        defer { close(fd) }
        guard flock(fd,LOCK_EX | LOCK_NB) == 0 else { throw HelperFailure("客户端版本库正在使用，请稍后再试。") }
        let current = try inspect(active)
        let destination = root.appendingPathComponent(current.id)
        if let target {
            guard list().contains(target) else { throw unsafe }
            let saved = root.appendingPathComponent(target.id)
            guard try inspect(saved) == target else { throw unsafe }
            if target == current { return "当前客户端与所选副本完全一致，无需切换。" }
            // Keep the original in a unique location even if publishing it under
            // the normal version key fails after the atomic exchange.
            let incoming = root.appendingPathComponent(".switch-" + UUID().uuidString)
            try fm.copyItem(at:saved,to:incoming)
            var exchanged = false
            defer { if !exchanged { try? fm.removeItem(at:incoming) } }
            guard try inspect(incoming) == target, try inspect(active) == current else { throw unsafe }
            guard idle() else { throw running }
            guard renamex_np(incoming.path,active.path,UInt32(RENAME_SWAP)) == 0 else {
                throw HelperFailure("文件系统不支持此次原子切换，原客户端保持不变。")
            }
            exchanged = true
            if renamex_np(incoming.path,destination.path,UInt32(RENAME_EXCL)) != 0 {
                let previous = root.appendingPathComponent("Previous-" + UUID().uuidString)
                if renamex_np(incoming.path,previous.path,UInt32(RENAME_EXCL)) != 0 {
                    return "切换成功。旧目录保留在版本库的 \(incoming.lastPathComponent) 中。"
                }
                return "已切换到 \(target.version)。原目录保留在版本库的 \(previous.lastPathComponent) 中。"
            }
            return "已切换到 \(target.version)，旧客户端已存入版本库。"
        }
        if Runtime.exists(destination) {
            guard try inspect(destination) == current else { throw unsafe }
            return "已核对本地副本，文件与当前客户端一致。"
        }
        let temp = root.appendingPathComponent(".save-" + UUID().uuidString)
        try fm.copyItem(at:active,to:temp)
        defer { try? fm.removeItem(at:temp) }
        guard try inspect(temp) == current, try inspect(active) == current else { throw unsafe }
        guard idle() else { throw running }
        guard renamex_np(temp.path,destination.path,UInt32(RENAME_EXCL)) == 0 else { throw unsafe }
        return "已保存并校验 Bambu Scan \(current.version) 的本地副本。"
    }
}
