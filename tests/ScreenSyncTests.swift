// swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,Infrared,ScreenSync}.swift tests/ScreenSyncTests.swift -o "$TMPDIR/screen-tests"
// "$TMPDIR/screen-tests"                         # isolated synthetic logs
// "$TMPDIR/screen-tests" --replay YYYYMMDD_HHMMSS  # optional local in-memory replay
import Darwin
import Foundation

private let clock: DateFormatter = {
    let d = DateFormatter()
    d.locale = Locale(identifier: "en_US_POSIX")
    d.timeZone = .current
    d.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return d
}()
private let origin = clock.date(from: "2032-02-29 12:00:00.000")!
private func time(_ seconds: Double) -> Date { origin.addingTimeInterval(seconds) }
private func row(_ t: Double, _ text: String, _ level: String = "info") -> String {
    "[\(clock.string(from: time(t)))] [\(level)] [36] \(text)\r\n"
}
private func command(_ t: Double, _ message: Int, _ id: Int, _ name: String = "StartScan") -> String {
    row(t, #"[KernelDevice.cpp:OnDeivceEvent:123] Device receive request msgid=\#(message), json={"id":\#(id),"jsonrpc":"2.0","method":"\#(name)","params":{}}"#, "debug")
}
private func status(_ t: Double, _ before: Int, _ after: Int) -> String {
    row(t, "[WorkScan.cpp:SetScanStatus:123] Scan status changed from \(before) to \(after)")
}
private func match(_ t: Double, _ index: Int) -> String {
    "[42] [\(clock.string(from: time(t)))] [plugin_match_speckle] [info] [plugin_match_speckle.cpp:123] " +
    "save frame data with main thread, match result=true, color_image_frame_id:\(index), alg_success_frame_index:\(index),save_color_image_index:-1\r\n"
}

@main private enum ScreenSyncTests {
    static func main() throws {
        if CommandLine.arguments.count > 1 {
            guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--replay",
                  replay(CommandLine.arguments[2]) else {
                print("No replayable intervals in the selected local session")
                exit(1)
            }
            return
        }
        let first = command(1, 11, 21)
        let setup = status(2, 1, 6) + status(3, 6, 6)
            + row(4, "scan_mode 2, curr_regist_mode 4, light_source_mode 0, laser_line_mode -1,")
            + status(5, 6, 7)
        let scan = first + setup
        let extra = command(10, 12, 22)
        func inspect(_ text: String, since: Double = 0, start: Double = 5, last: Double = 10.5,
                     now: Double = 11) -> Int {
            ScreenSync.diagnose(Data(text.utf8), since: time(since), start: time(start),
                                match: time(last), now: time(now))?.requests ?? 0
        }
        precondition(inspect(scan) == 0)
        precondition(inspect(scan + extra) == 1)
        precondition(inspect(scan + extra + extra) == 1)
        precondition(inspect(scan + extra + command(10.3, 13, 23)) == 2)
        for repeatRow in [command(10, 11, 21), command(10, 12, 21), command(10, 11, 22),
                          command(10, 10, 20), command(6, 12, 22), command(10.6, 12, 22),
                          command(12, 12, 22), command(10, 12, 22, "PauseScan"),
                          extra.replacingOccurrences(of: "OnDeivceEvent", with: "SendDeviceMessage"),
                          extra.replacingOccurrences(of: "OnDeivceEvent", with: "parseRequest"),
                          extra.replacingOccurrences(of: "KernelDevice", with: "Spoof"),
                          extra.replacingOccurrences(of: "[debug]", with: "[info]"),
                          extra.replacingOccurrences(of: #""id":22"#, with: #""id":22,"id":23"#),
                          extra.replacingOccurrences(of: "{}", with: "[]"),
                          String(extra.dropLast()), "prefix " + extra] {
            precondition(inspect(scan + repeatRow) == 0)
        }
        print("PASS ordinary scan, trusted inbound requests, retries, malformed and outgoing messages")
        // Requests during preparation or at the onset of capture must not
        // hide independent requests later in the same scan.
        let preparing = first + status(2, 1, 6) + command(2.1, 12, 22)
            + status(3, 6, 6) + command(4.8, 13, 23) + status(5, 6, 7)
        let busy = preparing + command(5.4, 14, 24)
            + row(5.7, "[SubWinTools.cpp:SlotPauseScanTaskFinished:1] error_code=0, scan_status=7")
            + command(5.93, 15, 25)
        let later = command(10, 16, 26)
        precondition(inspect(busy) == 0)
        precondition(inspect(busy + later) == 1)
        precondition(inspect(busy + later + command(10.2, 17, 27)) == 2)
        precondition(inspect(busy + command(10, 15, 25)) == 0)
        precondition(inspect(busy + command(10, 16, 25)) == 0)
        precondition(inspect(busy + later, since: 1.5) == 0)
        precondition(inspect(busy + command(9, 16, 26, "PauseScan") + later) == 0)
        precondition(inspect(scan + command(6.999, 12, 22) + later) == 1)
        precondition(inspect(scan + command(5.4, 12, 21) + later) == 1)
        precondition(inspect(scan + command(5.4, 12, 20) + later) == 0)
        precondition(inspect(scan + command(5.4, 12, 21) + command(10, 12, 22)) == 0)
        let envelope = first + status(2, 1, 6) + command(3, 12, 21) + status(5, 6, 7)
        precondition(inspect(envelope + later) == 1)
        precondition(inspect(envelope + command(10, 13, 21)) == 0)
        precondition(inspect(scan + command(7, 12, 22)) == 1)
        precondition(inspect(preparing + later) == 1)
        precondition(inspect(status(2, 1, 6) + command(4, 13, 23) + status(5, 6, 7) + later) == 0)
        let stale = first + status(2, 1, 6) + command(22, 12, 22) + status(23, 6, 7)
        precondition(inspect(stale + command(26, 13, 23), start: 23, last: 27, now: 28) == 0)
        print("PASS startup retries remain silent without masking later conflicts or extending the original start")
        precondition(inspect(setup + extra) == 0)
        precondition(inspect(scan + extra, since: 1.001) == 0)
        precondition(inspect(scan + extra, start: 5.1) == 0)
        precondition(inspect(scan + extra, last: 10) == 0)
        precondition(inspect(scan + extra, now: 14) == 0)
        precondition(inspect(scan + extra, last: 28, now: 29) == 0)
        precondition(inspect(scan + extra, last: 12, now: 11) == 0)
        for end in [status(10.1, 7, 8), status(10.1, 7, 0), status(10.1, 6, 7),
                    row(10.1, "[WorkScan.cpp:PauseScan:123] Pause scan."),
                    row(10.1, "[KernelDevice.cpp:OnDeivceStatus:12] Device offline."),
                    row(10.1, "[SubWinTools.cpp:SlotDeviceStatusChange:12] [DeviceHomeSync] toolbar device status changed: online=false"),
                    row(10.1, "[SubWinTools.cpp:SlotPauseScanTaskFinished:10] Async scan pause finished: error_code=0, scan_status=8, online=true, home_blocked=false"),
                    row(10.1, "[ProjectService.cpp:NewProject:12] changed"),
                    row(10.1, "[KernelProject.cpp:CloseProjects:12] closed"),
                    command(10.1, 13, 23, "SyncDeviceStatus"), command(10.1, 13, 23, "PauseScan"), "incomplete"] {
            precondition(inspect(scan + extra + end) == 0)
        }
        precondition(inspect(first + row(1.5, "[ProjectService.cpp:SwitchProject:10] switch") + setup + extra) == 0)
        precondition(inspect(scan + extra + status(11, 7, 8) + command(12, 15, 25) + status(13, 8, 6)
                             + status(14, 6, 7), start: 14, last: 18, now: 19) == 0)
        print("PASS same session and active interval only, silence, disconnect, pause and project changes")

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("WinePrefix/drive_c/users").appendingPathComponent(NSUserName())
            .appendingPathComponent("AppData/Local/BambuScan/Log/20320229_120000")
        let file = root.appendingPathComponent("Logs/wine.log")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((match(6, 0) + match(8, 1) + match(10.5, 2)).utf8).write(to: dir.appendingPathComponent("plugin_match_speckle.log"))
        let filler = String(repeating: row(8.5, "[KernelDevice.cpp:LogDeviceBattery:100] unchanged"), count: 3000)
        try Data((scan + filler + extra).utf8).write(to: file)
        let ir = InfraredMonitor().recent(base: root, since: origin, now: time(11))
        precondition(ir?.hasConfirmedLiveMatches == true)
        func sample() -> ScreenSync? { ScreenSync.read(base: root, since: origin, infrared: ir, now: time(11)) }
        precondition(sample()?.requests == 1 && sample()?.message.contains("Mac") == true)
        precondition(ScreenSync.read(base: root, since: nil, infrared: ir, now: time(11)) == nil)
        precondition(ScreenSync.read(base: root, since: origin, infrared: nil, now: time(11)) == nil)
        try Data((scan + extra + status(10.6, 7, 8)).utf8).write(to: file)
        precondition(sample() == nil)
        try Data((scan + String(repeating: filler, count: 10) + extra).utf8).write(to: file)
        precondition(sample() == nil)
        try Data((scan + extra).utf8).write(to: file)
        let other = root.appendingPathComponent("other")
        try fm.moveItem(at: file, to: other)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        precondition(sample() == nil)
        print("PASS live matcher gate, bounded history, log replacement and symlink refusal")
    }

    // Explicit opt-in only. Read existing regular files into RAM. No raw rows,
    // filenames, timestamps or request identifiers leave this replay.
    private static func replay(_ session: String) -> Bool {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/BambuScan")
        func read(_ file: URL, limit: Int) -> Data? {
            guard file.path == file.resolvingSymlinksInPath().path else { return nil }
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0,
                  st.st_size <= limit else { return nil }
            var data = Data(count: Int(st.st_size))
            guard data.withUnsafeMutableBytes({ readLogBytes(fd, offset: 0, into: $0) }) else { return nil }
            return data
        }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmmss"
        guard let dir = ScanStats.sessions(root: base).first(where: { $0.lastPathComponent == session }),
              let launch = df.date(from: session),
              let wine = read(base.appendingPathComponent("Logs/wine.log"), limit: 12 << 20),
              let plugin = read(dir.appendingPathComponent("plugin_match_speckle.log"), limit: 16 << 20) else { return false }
        let success = Data("match result=true,".utf8)
        let times: [Date] = plugin.split(separator: 10).compactMap { row in
            guard row.range(of: success) != nil,
                  let marker = row.prefix(48).range(of: Data("[20".utf8), options: .backwards) else { return nil }
            return clock.date(from: String(decoding: row[(marker.lowerBound + 1)...].prefix(23), as: UTF8.self))
        }
        var latest: Date?, probes: [(start: Date, now: Date, stopped: Bool)] = []
        var lines: [(stamp: String, offset: Int)] = []
        for line in wine.split(separator: 10) where line.starts(with: "[20".utf8) && line.count >= 25 &&
            line[line.startIndex + 24] == 93 && line.endIndex < wine.count {
            let stamp = String(decoding: line.dropFirst().prefix(23), as: UTF8.self)
            lines.append((stamp, line.endIndex + 1))
            let transition = line.range(of: Data("WorkScan.cpp:SetScanStatus:".utf8)) != nil
            let request = line.range(of: Data("KernelDevice.cpp:OnDeivceEvent:".utf8)) != nil &&
                line.range(of: Data(#""method":"StartScan""#.utf8)) != nil
            guard transition || request, let t = clock.date(from: stamp), t >= launch else { continue }
            if transition, line.range(of: Data("changed from 6 to 7".utf8)) != nil {
                latest = t
                probes.append((t, t.addingTimeInterval(3), false))
            } else if let start = latest {
                probes.append((start, t.addingTimeInterval(1), transition))
                if transition { latest = nil }
            }
        }
        var results = [Int](), stopped = [Int]()
        for p in probes {
            let cutoff = clock.string(from: p.now)
            guard let end = lines.last(where: { $0.stamp <= cutoff })?.offset,
                  let match = times.last(where: { $0 >= p.start && $0 <= p.now }) else { continue }
            let n = ScreenSync.diagnose(wine[..<end].suffix(2 << 20), since: launch, start: p.start,
                                        match: match, now: p.now)?.requests ?? 0
            if p.stopped { stopped.append(n) } else { results.append(n) }
        }
        print("Replay active repeat counts \(results), after exit \(stopped)")
        return !results.isEmpty && !stopped.contains(where: { $0 > 0 })
    }
}
