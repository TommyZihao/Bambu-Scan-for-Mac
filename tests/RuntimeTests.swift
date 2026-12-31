import Foundation

@main enum RuntimeTests {
    static func main() throws {
        if CommandLine.arguments.dropFirst().elementsEqual(["--signed-components"]) {
            do { try testSignedComponents() }
            catch {
                FileHandle.standardError.write(Data("Signed fixture failed: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        precondition(Profile.recommended(memory: 16) == .safe)
        precondition(Profile.recommended(memory: 31) == .safe)
        precondition(Profile.recommended(memory: 32) == .tuned)
        precondition(Profile.recommended(memory: 48) == .tuned)
        let root = URL(fileURLWithPath:"/test space/独立目录")
        for language in ["zh-Hans-CN", "zh_CN", "zh-Hans", "zh-SG"] {
            precondition(Runtime.environment(.original,language:language).isEmpty)
            for profile in [Profile.tuned, .safe] {
                var env = Runtime.environment(profile,memory:48,path:root,language:language)
                precondition(env.removeValue(forKey:"LC_CTYPE") == "zh_CN.UTF-8")
                precondition(env.removeValue(forKey:"LC_ALL") == "")
                precondition(env == Runtime.environment(profile,memory:48,path:root,language:nil))
            }
        }
        for language in ["zh-TW","zh-Hant-HK","ja-JP","en-US","de-DE",""] {
            precondition(!Runtime.usesChinesePaths(language))
        }
        precondition(Runtime.environment(.original,memory:48,path:root,language:"en-US").isEmpty)
        precondition(Runtime.environment(.safe,memory:48,path:root,language:"en-US") == ["BAMBUSCAN_ASSUME_RAM_GB":"16"])
        precondition(Runtime.environment(.safe,memory:8,path:root,language:"en-US") == ["BAMBUSCAN_ASSUME_RAM_GB":"8"])
        precondition(Runtime.environment(.tuned,memory:48,path:root,language:"en-US") == [
            "BAMBUSCAN_ASSUME_RAM_GB":"16", "BAMBUSCAN_WINE_ROOT":root.path, "S1_PHYSICAL_BUDGET":"1"])
        // Regression against macport 0.1.2's admission formula for a pair of 10 MiB units.
        let unit = 10 * (1 << 20) * 717
        precondition(unit * 2 < (48 << 30) / 3 && unit > (16 << 30) / 3)
        print("PASS three launch profiles and compile budget")

        let on = "[DeviceHomeSync] toolbar device status changed: status=1, online=true, scan_status=0\r\n"
        let off = "[DeviceHomeSync] toolbar device status changed: status=-1, online=false, scan_status=0\r\n"
        precondition(LinkState.parse(Data((off+on).utf8)) == .online)
        precondition(LinkState.parse(Data((on+off+"online=true\n").utf8)) == .offline)
        precondition(LinkState.parse(Data((off+on.dropLast(2)).utf8)) == .offline)
        precondition(LinkState.parse(Data("connected=true\n".utf8)) == .unknown)
        for field in ["not_online=true", "is_online=false", "online=trueish", "online=false0",
                      "note=online=true", "online=true, online=false", "online=1", "online=true other"] {
            let line = on.replacingOccurrences(of: "online=true", with: field)
            precondition(LinkState.parse(Data(line.utf8)) == .unknown)
        }
        let exact = on.replacingOccurrences(of: "online=true", with: "not_online=false, online=true")
        precondition(LinkState.parse(Data(exact.utf8)) == .online)
        precondition(LinkState.load(base:root,since:nil) == .idle)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at:scratch.appendingPathComponent("Logs"),withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:scratch)}
        let log = scratch.appendingPathComponent("Logs/wine.log")
        let launch = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .current,
                                    year: 2024, month: 2, day: 29, hour: 13, minute: 12, second: 34,
                                    nanosecond: 500_000_000).date!
        func record(_ ms: String, _ status: String) -> String {
            "[2024-02-29 13:12:34." + ms + "] [info] [36] [SubWinTools.cpp:SlotDeviceStatusChange:3298] " +
                status.dropLast(2) + ", home_block\r\n"
        }
        func state(_ contents: String) throws -> LinkState {
            try Data(contents.utf8).write(to: log)
            return LinkState.load(base: scratch, since: launch)
        }
        let fresh = record("500", on)
        let stale = record("499", on)
        let left = record("501", off)
        let tests: [(String, LinkState)] = [
            (fresh, .online), (fresh + left, .offline), (stale + "new log message\n", .waiting),
            (stale + left, .offline), (on, .unknown), (fresh + String(left.dropLast(2)), .online),
            ("[2024-02-29 13:12:34.501] [info] unrelated\n" + on, .unknown),
            (fresh.replacingOccurrences(of: "02-29", with: "02-30"), .unknown),
            (fresh.replacingOccurrences(of: "online=true", with: "other_online=true"), .unknown),
            ("[123] " + fresh, .online),
            (fresh + String(repeating: "x", count: 65_480) + "\n", .online),
            (fresh + String(repeating: "log\n", count: 50_000), .online),
            (fresh + String(repeating: "log\n", count: 1 << 20), .unknown)
        ]
        for (contents, expected) in tests {
            let actual = try state(contents)
            precondition(actual == expected, "Device state expected \(expected), got \(actual)")
        }
        precondition(LinkState.load(base:scratch,since:Date.distantFuture) == .waiting)
        try testLinkPolling(base: scratch, launch: launch, fresh: fresh, left: left, stale: stale)
        try fm.moveItem(at: log, to: scratch.appendingPathComponent("other.log"))
        try fm.createSymbolicLink(at: log, withDestinationURL: scratch.appendingPathComponent("other.log"))
        precondition(LinkState.load(base: scratch, since: launch) == .waiting)
        print("PASS exact device fields, launch time, chunk boundaries, read cap and symlink rejection")

        let wired = "S1 · USB 5 Gbps"
        let absent = "未检测到有线 S1"
        precondition(Device.advice(status: absent, link: .idle).contains("离线"))
        precondition(Device.advice(status: absent, link: .idle).contains("实验性"))
        precondition(Profile.tuned.summary.contains("USB 3 直连"))
        precondition(Device.advice(status: absent, link: .online).contains("已握手"))
        precondition(Device.advice(status: wired, link: .waiting).contains("等待"))
        precondition(Device.advice(status: wired, link: .idle).contains("启动"))
        precondition(Device.advice(status: wired, link: .offline).contains("开机"))
        precondition(Device.advice(status: "S1 · USB 480 Mbps", link: .offline).contains("直连"))
        for usb in [wired, absent, "S1 · USB 480 Mbps", "USB 状态未知", "S1 已接入 USB"] {
            for link in [LinkState.idle, .offline, .waiting, .unknown, .online] {
                let text = Device.advice(status: usb, link: link)
                precondition(!text.isEmpty && text.count <= 35 && !text.contains("\n"))
            }
        }
        print("PASS USB speed, offline use and handshake guidance")

        let dummy = ScanStats(start:"PRIVATE",end:"PRIVATE",frames:19,seconds:1.0,fps:18.0,markerMax:0,
                              failures:19,pointPeak:0,complete:true,tailFailures:-1)
        precondition(!dummy.csv.contains("PRIVATE") && dummy.csv.hasSuffix("\n1,19,1.0,18.0,0,19,0\n"))
        precondition(dummy.advice != nil)
        let badURL = scratch.appendingPathComponent("Unknown.app")
        try fm.createDirectory(at:badURL,withIntermediateDirectories:true)
        precondition(!S1Install.verifiedMac(badURL))
        precondition(!Runtime.verifiedBridge(in:badURL))
        do {
            try Runtime.prepare(mac:badURL,at:scratch.appendingPathComponent("forbidden"))
            fatalError("unexpected acceptance of unsigned application")
        } catch is HelperFailure {}
        precondition(!fm.fileExists(atPath:scratch.appendingPathComponent("forbidden").path))
        print("PASS CSV privacy and rejection of unexpected runtime")
        try testCopyLayout(in: scratch)
    }

    /// The fixture bundle carries three different signed, inert libraries.
    /// No loader or library is executed. Only the regular runtime verifier runs.
    static func testSignedComponents() throws {
        func require(_ ok: Bool, _ reason: String) throws {
            if !ok { throw HelperFailure(reason) }
        }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source")
        let wine = scratch.appendingPathComponent("helper/version/wine")
        let loader = source.appendingPathComponent("bin/wine")
        let copy = wine.appendingPathComponent("bin/wine")
        let parts = Runtime.components
        try require(parts.count == 3 && Set(parts.map(\.hash)).count == 3, "missing or repeated fixture digest")
        try Runtime.prepareParent(for: wine)
        for file in [loader, copy, wine.appendingPathComponent(parts[0].path)] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("synthetic loader".utf8).write(to: loader)
        try fm.copyItem(at: loader, to: copy)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
        for part in parts {
            guard let payload = part.payload else { throw HelperFailure("missing \(part.name) resource") }
            try require(payload.path == payload.resolvingSymlinksInPath().path, "redirected \(part.name) resource")
            try require(try Runtime.checksum(payload) == part.hash, "bundle digest mismatch for \(part.name)")
            try require(part.verified(payload), "unverified signed fixture: \(part.name)")
            try fm.copyItem(at: payload, to: wine.appendingPathComponent(part.path))
        }
        for mode in [0o700, 0o755] {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: wine.path)
            try require(Runtime.verifiedBridge(in: wine), "rejected signed components with mode \(mode)")
            try require(Runtime.copyState(wine, source: source) == .ready, "valid copy not ready")
        }
        try Data("other loader".utf8).write(to: loader)
        try require(Runtime.copyState(wine, source: source) == .damaged, "wrong loader accepted")
        try Data("synthetic loader".utf8).write(to: loader)
        try require(Runtime.copyState(wine, source: source) == .ready, "restored loader rejected")
        print("PASS signed component reuse and loader mismatch")

        for i in parts.indices {
            let expected = parts[i], other = parts[(i + 1) % parts.count]
            let file = wine.appendingPathComponent(expected.path)
            let saved = scratch.appendingPathComponent("saved.so")
            try fm.moveItem(at: file, to: saved)
            try require(Runtime.copyState(wine, source: source) == .damaged, "missing \(expected.name) accepted")
            try fm.copyItem(at: wine.appendingPathComponent(other.path), to: file)
            // The replacement passes signature verification under its own key.
            // A verifier checking only presence or code signatures would miss it.
            try require(other.verified(file) && !expected.verified(file), "unexpected identity for \(other.name)")
            try require(!Runtime.verifiedBridge(in: wine), "swapped \(expected.name) verified")
            try require(Runtime.copyState(wine, source: source) == .damaged, "swapped \(expected.name) accepted")
            try fm.removeItem(at: file)
            try fm.moveItem(at: saved, to: file)
            try require(Runtime.copyState(wine, source: source) == .ready, "restored \(expected.name) rejected")
            print("PASS missing, swapped and restored signed \(expected.name)")
        }
    }

    static func testCopyLayout(in scratch: URL) throws {
        let fm = FileManager.default
        let helper = scratch.appendingPathComponent("helper")
        let version = helper.appendingPathComponent("macport-test")
        let wine = version.appendingPathComponent("wine")
        let source = scratch.appendingPathComponent("source")
        let bin = wine.appendingPathComponent("bin/wine")
        let libraries = Runtime.components.map { wine.appendingPathComponent($0.path) }
        precondition(libraries.count == 3 && Set(libraries).count == 3)
        let hashes = Runtime.components.map(\.sourceHash)
        for i in hashes.indices {
            var changed = hashes
            changed[i] = String(repeating: "0", count: 64)
            precondition(Runtime.copyKey(hashes) != Runtime.copyKey(changed))
        }
        let lib = libraries[0]
        let original = source.appendingPathComponent("bin/wine")
        func mode(_ url: URL, _ bits: Int) throws {
            try fm.setAttributes([.posixPermissions: bits], ofItemAtPath: url.path)
        }
        func refuse() {
            precondition(Runtime.copyState(wine, source: source) == .unsafe)
            precondition(!Runtime.verifiedBridge(in: wine))
            do {
                try Runtime.prepareParent(for: wine)
                fatalError("accepted a redirected or writable runtime")
            } catch {}
        }
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: helper, withDestinationURL: source)
        refuse()
        precondition(!fm.fileExists(atPath: source.appendingPathComponent("macport-test").path))
        try fm.removeItem(at: helper)
        precondition(Runtime.copyState(wine, source: source) == .missing)
        try Runtime.prepareParent(for: wine)
        try fm.createDirectory(at: wine, withIntermediateDirectories: false)
        precondition(Runtime.copyState(wine, source: source) == .damaged)
        for file in [bin, lib, original] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("synthetic loader".utf8).write(to: original)
        try fm.copyItem(at: original, to: bin)
        try mode(bin, 0o755)
        // An unrelated Wine link must not invalidate the two checked paths.
        try fm.createSymbolicLink(at: wine.appendingPathComponent("unrelated"), withDestinationURL: source)
        for file in libraries { try fm.copyItem(at: Bundle.main.executableURL!, to: file) }
        for permissions in [0o755, 0o700] {
            for folder in [helper, version, wine] { try mode(folder, permissions) }
            try Runtime.prepareParent(for: wine)
            precondition(Runtime.copyLayout(wine) == .complete)
            // This standalone executable has no pinned component digests.
            precondition(Runtime.copyState(wine, source: source) == .damaged)
        }
        try Data("other loader".utf8).write(to: original)
        precondition(Runtime.copyState(wine, source: source) == .damaged)
        try Data("synthetic loader".utf8).write(to: original)
        for folder in [helper, version, wine] {
            try mode(folder, 0o775)
            refuse()
            try mode(folder, 0o755)
        }
        for component in [helper, version, wine, bin.deletingLastPathComponent(), bin,
                          wine.appendingPathComponent("lib/wine"), lib.deletingLastPathComponent()] + libraries {
            let saved = scratch.appendingPathComponent("saved")
            try fm.moveItem(at: component, to: saved)
            try fm.createSymbolicLink(at: component, withDestinationURL: saved)
            refuse() // identical bytes, different path type
            try fm.removeItem(at: component)
            try fm.moveItem(at: saved, to: component)
        }
        for file in libraries {
            let saved = scratch.appendingPathComponent("isolated")
            try fm.moveItem(at: file, to: saved)
            precondition(Runtime.copyLayout(wine) == .incomplete)
            try Data("different".utf8).write(to: file)
            precondition(Runtime.copyState(wine, source: source) == .damaged)
            try fm.removeItem(at: file)
            try fm.moveItem(at: saved, to: file)
        }
        try fm.removeItem(at: lib)
        try fm.createSymbolicLink(at: lib, withDestinationURL: scratch.appendingPathComponent("does-not-exist"))
        refuse()
        try fm.removeItem(at: lib)
        precondition(Runtime.copyState(wine, source: source) == .damaged)
        print("PASS existing runtime layout, permissions, nested links and dangling bridge")
    }

    static func testLinkPolling(base: URL, launch: Date, fresh: String, left: String, stale: String) throws {
        let file = base.appendingPathComponent("Logs/wine.log")
        let fm = FileManager.default
        let cap = 4 << 20
        var reads = 0
        let monitor = LinkMonitor { reads += $0 }
        func poll(_ since: Date? = launch, force: Bool = false) -> LinkState {
            reads = 0
            return monitor.recent(base: base, since: since, force: force)
        }
        func write(_ data: Data, at offset: UInt64? = nil, truncate: Bool = false) throws {
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            if truncate { try writer.truncate(atOffset: 0) }
            if let offset { try writer.seek(toOffset: offset) } else { try writer.seekToEnd() }
            try writer.write(contentsOf: data)
        }

        // A previous successful handshake must age out of the search window.
        try write(Data(fresh.utf8), truncate: true)
        precondition(poll() == .online)
        let block = Data(String(repeating: "log\n", count: 1 << 15).utf8)
        try write(block)
        precondition(poll() == .online)
        try write(Data(String(repeating: "log\n", count: (cap - block.count) / 4).utf8))
        precondition(poll() == .unknown && reads == cap)
        let cold = reads
        precondition(poll() == .unknown && reads <= 4096)
        let unchanged = reads
        let extra = Data("ordinary log line\n".utf8)
        try write(extra)
        precondition(poll() == .unknown && reads <= extra.count + 4096)
        let appended = reads
        precondition(poll(force: true) == .unknown && reads == cap)
        print("PASS device log bytes cold=\(cold) unchanged=\(unchanged) +\(extra.count)=\(appended) forced=\(reads)")

        try write(Data(fresh.utf8.dropLast()))
        precondition(poll() == .unknown && reads < 8192)
        try write(Data([10]))
        precondition(poll() == .online)
        try write(Data(left.utf8))
        precondition(poll() == .offline)
        try write(Data(fresh.replacingOccurrences(of: "online=true", with: "online=?").utf8))
        precondition(poll() == .unknown)
        try write(Data(stale.utf8))
        precondition(poll() == .waiting)

        // Same inode and size, unchanged tail, even the original mtime restored.
        try write(block, truncate: true)
        precondition(poll() == .unknown && reads == block.count)
        let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        try write(Data(fresh.utf8), at: 4096)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        precondition(poll() == .online)
        precondition(poll(launch.addingTimeInterval(1)) == .waiting)
        precondition(poll(nil) == .idle && reads == 0)
        precondition(poll() == .online)
        try write(Data(left.utf8), at: 4096)
        precondition(poll() == .offline)

        // The old EOF is now in the middle of an unrelated, longer log.
        try write(block, truncate: true)
        precondition(poll() == .unknown)
        try write(Data(fresh.utf8) + Data(repeating: 10, count: block.count + 2048), truncate: true)
        precondition(poll() == .online)
        try write(block, truncate: true)
        precondition(poll() == .unknown)
        try (Data(left.utf8) + block).write(to: file, options: .atomic)
        precondition(poll() == .offline)
        try write(block, truncate: true)
        precondition(poll() == .unknown)
        let alias = base.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: base)
        precondition(monitor.recent(base: alias, since: launch) == .waiting)
        precondition(poll() == .unknown && reads == block.count)

        // The timestamp and marker can straddle a block or a previous EOF.
        try write(Data(fresh.utf8.prefix(106)))
        precondition(poll() == .unknown)
        try write(Data(fresh.utf8.dropFirst(106)) + block.prefix(65_472))
        precondition(poll() == .online)
        let damaged = left.replacingOccurrences(of: "home_block", with: String(repeating: "x", count: 12_000))
        try write(Data(damaged.utf8) + block.prefix(55_000))
        precondition(poll() == .unknown)
        // A concurrent rewrite must not publish the online result already read.
        try write(Data(fresh.utf8), truncate: true)
        let racing = LinkMonitor { _ in try! write(Data(left.utf8), truncate: true) }
        precondition(racing.recent(base: base, since: launch) == .unknown)
        precondition(poll() == .offline)

        // Read again after an append. Prefer a new disconnect to the old handshake.
        for (update, expected) in [("battery update\n", LinkState.online), (left, .offline)] {
            try write(Data(fresh.utf8), truncate: true)
            var polls = 0
            let growing = LinkMonitor { _ in
                polls += 1
                if polls == 1 { try! write(Data(update.utf8)) }
            }
            precondition(growing.recent(base: base, since: launch) == expected && polls == 2)
        }
        var unstableReads = 0
        let unstable = LinkMonitor { _ in
            unstableReads += 1
            try! write(Data("battery update\n".utf8))
        }
        precondition(unstable.recent(base: base, since: launch) == .unknown && unstableReads == 2)
        print("PASS bounded retry after a concurrent heartbeat or device disconnect")

        // Bounded revalidation even for a rewrite preserving the old boundary.
        try write(block, truncate: true)
        precondition(poll() == .unknown)
        try write(Data(fresh.utf8), at: 4096)
        try write(extra)
        var found = false
        for _ in 0..<24 {
            let state = poll()
            if state == .online { found = true; break }
            precondition(state == .unknown)
        }
        precondition(found)
        print("PASS device polling across partial records, restarts, rewrites, rotation, symlinks and expiry")
    }
}
