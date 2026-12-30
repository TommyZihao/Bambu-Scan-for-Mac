import CryptoKit
import Foundation

@main
struct StockTests {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let system = root.appendingPathComponent("Applications")
        let user = root.appendingPathComponent("Home 空格/Applications")
        let support = root.appendingPathComponent("Home 空格/Library/Application Support")
        let systemApp = system.appendingPathComponent(Stock.appName)
        let userApp = user.appendingPathComponent(Stock.appName)
        let original = userApp.appendingPathComponent("Contents/Resources/wine")
        let bytes = Data("synthetic executable".utf8)
        let pin = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let hashes = Array(repeating: pin, count: 3)
        let tuned = Stock.tunedRoot(support, hashes)
        func make(_ url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            precondition(fm.createFile(atPath: url.path, contents: bytes, attributes: [.posixPermissions: 0o700]))
        }
        func resolve(_ path: String? = nil, trust: (URL) -> Bool = { _ in true }) -> Stock? {
            Stock.resolve(directories: [system, user], support: support,
                          wineOverride: path, hashes: hashes, trusted: trust)
        }
        precondition(resolve() == nil)
        for group in [original, tuned] {
            for path in ["bin/wine", "bin/wineserver", "lib/wine/x86_64-unix/wine"] {
                try make(group.appendingPathComponent(path))
            }
        }
        for name in Stock.libraries {
            try make(tuned.appendingPathComponent("lib/wine/x86_64-unix/\(name).so"))
        }
        try make(userApp.appendingPathComponent("Contents/MacOS/bambuscan-engine"))
        try make(userApp.appendingPathComponent("Contents/Resources/bambu-scan-open-studio"))
        precondition(resolve() == nil, "PTX prewarm tool must be present")
        let compiler = userApp.appendingPathComponent("Contents/MacOS/bambuscan-ptx-compile")
        try make(compiler)
        precondition(resolve()?.compiler.path == compiler.path)
        precondition(resolve()?.wine.path == original.path)
        precondition(resolve(tuned.path)?.wine.path == tuned.path)
        precondition(resolve("", trust: { _ in true }) == nil)
        precondition(resolve(original.path) == nil)
        precondition(resolve(tuned.path + "/../wine") == nil)
        precondition(resolve(trust: Stock.verify) == nil, "Unsigned fixture must fail")
        try fm.createDirectory(at: system, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: systemApp, withDestinationURL: userApp)
        precondition(resolve()?.compiler.path == compiler.path)
        try bytes.prefix(2).write(to: tuned.appendingPathComponent("bin/wineserver"))
        precondition(resolve(tuned.path) == nil)
        try bytes.write(to: tuned.appendingPathComponent("bin/wineserver"))
        precondition(resolve(tuned.path) != nil)
        let component = tuned.appendingPathComponent("lib/wine/x86_64-unix/ntdll.so")
        try bytes.prefix(2).write(to: component)
        precondition(resolve(tuned.path) == nil)
        precondition(resolve() != nil)
        try fm.moveItem(at: compiler, to: root.appendingPathComponent("different"))
        try fm.createSymbolicLink(at: compiler, withDestinationURL: root.appendingPathComponent("different"))
        precondition(resolve() == nil)
        print("Synthetic stock, PTX, Wine, path, link, tamper and signature checks passed.")
    }
}
