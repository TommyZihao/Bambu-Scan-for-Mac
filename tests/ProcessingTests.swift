import Foundation

@main struct ProcessingTests {
    static func main() throws {
        let f = DateFormatter()
        f.locale = Locale(identifier:"en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let stamp = "2026-05-08 10:15:20.001"
        let t = f.date(from: stamp)!
        let header = "[\(stamp)] [info] [36] "
        let progress = header + "[ScreenSignalManager.cpp:SendSingleScanProgress:32] [SingleScan] Send device progress: method=SetSaveScanProgress, type=0, progress="
        let finish = progress + "88\r\n"
        let wrap = header + "[WorkPoint.cpp:WrapTextureCallback:80] Wraptexture Progress Type: "
        let export = header + "[Project.cpp:ExportOBJProgressCallback:74] export progress percentage: "
        func parse(_ text: String, age: Double = 2, start: Double = -1) -> Processing? {
            Processing.parse(Data(text.utf8), since: t.addingTimeInterval(start), now:t.addingTimeInterval(age))
        }
        precondition(parse(finish, age:432)?.note.contains("7 分 12 秒") == true)
        precondition(parse(finish + progress + "89")?.percent == 88)
        precondition(parse(finish + wrap + "4, Percentage: 3, foo\n")?.stage == "生成网格")
        precondition(parse(wrap + "65, Percentage: 51.975, foo\n") == Processing(stage:"贴图", percent:51, age:2))
        precondition(parse(export + "100\n")?.note.contains("核对") == true)
        precondition(parse(export + "100\n",age:60) == nil)
        precondition(parse(finish,age:1800) == nil && parse(finish,start:1) == nil && parse(finish,age:-1) == nil)
        precondition(parse(finish + header + "[WorkScan.cpp:SetScanStatus:1571] Scan status changed from 0 to 1\n") == nil)
        precondition(parse(finish + header + "[WorkScan.cpp:FinishScan:1408] failed\n") == nil)
        for value in ["NaN", "inf", "101", "-1", "", "7abc"] {
            precondition(parse(finish + export + value + "\n") == nil)
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Logs"),withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:base) }
        let file = base.appendingPathComponent("Logs/wine.log")
        func read() -> Processing? { Processing.read(base:base,since:t.addingTimeInterval(-1),now:t) }
        try Data((String(repeating:"a",count:530000) + "\n" + finish).utf8).write(to:file)
        precondition(read()?.percent == 88)
        var reads: [Int] = []
        func measured() -> Processing? {
            reads = []
            return Processing.read(base:base,since:t.addingTimeInterval(-1),now:t) { reads.append($0) }
        }
        precondition(measured()?.percent == 88 && reads == [16 * 1024])
        let padding = String(repeating:"x", count:530000) + "\n"
        // A record can straddle the small read, including either boundary of its timestamp.
        for split in [0, 3, 32, finish.utf8.count - 1, finish.utf8.count] {
            let suffix = String(repeating:"z",count:16 * 1024 - finish.utf8.count + split)
            try Data((padding + finish + suffix).utf8).write(to:file)
            precondition(measured()?.percent == 88 && reads.reduce(0,+) == 512 * 1024)
        }
        // A later transition, even just across the split, invalidates older progress.
        let transition = header + "[WorkScan.cpp:SetScanStatus:1571] Scan status changed from 0 to 1\n"
        try Data((padding + finish + transition + String(repeating:"z",count:16350)).utf8).write(to:file)
        precondition(measured() == nil && reads.reduce(0,+) == 512 * 1024)
        try Data((padding + finish + transition).utf8).write(to:file)
        precondition(measured() == nil && reads == [16 * 1024])
        try Data((padding + finish).utf8).write(to:file)
        let truncated = Processing.read(base:base,since:t.addingTimeInterval(-1),now:t) { _ in
            try! Data().write(to:file)
        }
        precondition(truncated == nil)
        try Data((padding + finish).utf8).write(to:file)
        let replaced = Processing.read(base:base,since:t.addingTimeInterval(-1),now:t) { _ in
            try! Data(finish.utf8).write(to:file,options:.atomic)
        }
        precondition(replaced == nil)
        try Data((finish + String(repeating:"a",count:530000)).utf8).write(to:file)
        precondition(read() == nil)
        try FileManager.default.removeItem(at:file)
        let other = base.appendingPathComponent("other")
        try Data(finish.utf8).write(to:other)
        try FileManager.default.createSymbolicLink(at:file,withDestinationURL:other)
        precondition(read() == nil)
        print("PASS processing stages, age, invalid and stale evidence, partial lines, bounded read and symlink refusal")
    }
}
