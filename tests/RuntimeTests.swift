import Foundation

@main enum RuntimeTests {
    static func main() throws {
        let root = URL(fileURLWithPath:"/test space/独立目录")
        precondition(Runtime.environment(.original,memory:48,path:root).isEmpty)
        precondition(Runtime.environment(.safe,memory:48,path:root) == ["BAMBUSCAN_ASSUME_RAM_GB":"16"])
        precondition(Runtime.environment(.safe,memory:8,path:root) == ["BAMBUSCAN_ASSUME_RAM_GB":"8"])
        precondition(Runtime.environment(.tuned,memory:48,path:root) == [
            "BAMBUSCAN_ASSUME_RAM_GB":"16", "BAMBUSCAN_WINE_ROOT":root.path])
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
        precondition(LinkState.load(base:root,since:nil) == .idle)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at:scratch.appendingPathComponent("Logs"),withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:scratch)}
        let log = scratch.appendingPathComponent("Logs/wine.log")
        try Data(on.utf8).write(to:log)
        precondition(LinkState.load(base:scratch,since:Date.distantPast) == .online)
        precondition(LinkState.load(base:scratch,since:Date.distantFuture) == .waiting)
        print("PASS device status, stale session and incomplete record")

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
    }
}
