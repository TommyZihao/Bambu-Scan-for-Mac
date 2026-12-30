import CryptoKit
import Darwin
import Foundation

/// Resolve the original app once per process, before starting any shared service.
/// Never fall back to a sibling executable, a download cache, or a system Wine.
struct Stock: Sendable {
    static let id = "io.github.bambus1.macport"
    static let hostID = "io.github.tommyzihao.s1scanhelper.wlanlab.host"
    static let appName = "Bambu Scan (macport).app"
    static let pins = ["S1BridgeDigest", "S1USBDigest", "S1MemoryDigest"]
    static let libraries = ["cudart64_12", "wineusb", "ntdll"]
    static let shared: Stock? = {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return resolve(directories: [URL(fileURLWithPath: "/Applications"),
                                     fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")],
                       support: support, wineOverride: ProcessInfo.processInfo.environment["BAMBUSCAN_WINE_ROOT"],
                       hashes: pins.compactMap { Bundle.main.object(forInfoDictionaryKey: $0) as? String },
                       trusted: verify)
    }()

    let contents: URL
    let wine: URL
    var engine: URL { contents.appendingPathComponent("MacOS/bambuscan-engine") }
    var compiler: URL { contents.appendingPathComponent("MacOS/bambuscan-ptx-compile") }
    var studio: URL { contents.appendingPathComponent("Resources/bambu-scan-open-studio") }

    private static func real(_ url: URL, _ type: mode_t, privateDirectory: Bool = false) -> Bool {
        var statbuf = stat()
        guard url.isFileURL, url.path == url.resolvingSymlinksInPath().path,
              lstat(url.path, &statbuf) == 0, statbuf.st_mode & S_IFMT == type else { return false }
        return !privateDirectory || (statbuf.st_uid == getuid() && statbuf.st_mode & 0o022 == 0)
    }

    static func verify(_ url: URL) -> Bool {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        let requirement = #"identifier "io.github.bambus1.macport" and cdhash H"b00f5644dc2923478e3a74626fb71ab8fbcc88f3""#
        check.arguments = ["--verify", "--strict", "--deep", "-R=" + requirement, url.path]
        check.standardInput = FileHandle.nullDevice
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        do {
            try check.run()
            check.waitUntilExit()
            return check.terminationReason == .exit && check.terminationStatus == 0
        } catch { return false }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ url: URL) -> String? {
        guard real(url, S_IFREG), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return hash(data)
    }

    static func tunedRoot(_ support: URL, _ hashes: [String]) -> URL {
        let key = hash(Data(hashes.joined(separator: "/").utf8)).prefix(20)
        return support.appendingPathComponent("S1ScanHelper/macport-0.1.2-\(key)/wine")
    }

    static func resolve(directories: [URL], support: URL, wineOverride: String?, hashes: [String],
                        trusted: (URL) -> Bool) -> Stock? {
        let candidates = directories.map { $0.appendingPathComponent(appName, isDirectory: true) }
        guard let app = candidates.first(where: { real($0, S_IFDIR) && trusted($0) }) else { return nil }
        let contents = app.appendingPathComponent("Contents")
        let original = contents.appendingPathComponent("Resources/wine")
        let wine: URL
        if let wineOverride {
            guard hashes.count == libraries.count, hashes.allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else {
                return nil
            }
            wine = tunedRoot(support, hashes)
            let parent = wine.deletingLastPathComponent()
            guard wineOverride == wine.path,
                  [wine, parent, parent.deletingLastPathComponent()].allSatisfy({ real($0, S_IFDIR, privateDirectory: true) })
            else { return nil }
            for (name, pin) in zip(libraries, hashes) {
                guard digest(wine.appendingPathComponent("lib/wine/x86_64-unix/\(name).so")) == pin else { return nil }
            }
        } else {
            wine = original
        }
        let stock = Stock(contents: contents, wine: wine)
        for item in [stock.engine, stock.compiler, stock.studio] {
            guard real(item, S_IFREG), FileManager.default.isExecutableFile(atPath: item.path) else { return nil }
        }
        for path in ["bin/wine", "bin/wineserver", "lib/wine/x86_64-unix/wine"] {
            let loader = wine.appendingPathComponent(path)
            guard real(loader, S_IFREG), FileManager.default.isExecutableFile(atPath: loader.path) else { return nil }
            if wineOverride != nil {
                guard let expected = digest(original.appendingPathComponent(path)), digest(loader) == expected else { return nil }
            }
        }
        return stock
    }
}
