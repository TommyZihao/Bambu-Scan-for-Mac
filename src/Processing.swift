import Foundation
import Darwin

/// Display-only evidence. A callback never authorizes backup, reconnect or exit.
struct Processing: Equatable, Sendable {
    let stage: String
    let percent: Int?
    let age: Int

    var note: String {
        if percent == 100 { return "本阶段上报 100%。请在 Bambu Scan 核对结果和保存状态。" }
        if age < 45 { return "最近一次上报在 \(age) 秒前。请以 Bambu Scan 为准。" }
        let elapsed = age < 60 ? "\(age) 秒" : "\(age / 60) 分 \(age % 60) 秒"
        return "已有 \(elapsed) 未上报进度。大项目可能间隔数分钟，单凭这一项无法判断是否卡住。"
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
    private static let markers = [
        "[ScreenSignalManager.cpp:SendSingleScanProgress:", "[WorkPoint.cpp:WrapTextureCallback:",
        "[Project.cpp:ExportOBJProgressCallback:", "[WorkScan.cpp:SetScanStatus:",
        "[ScanService.cpp:FinishScan:", "[WorkScan.cpp:FinishScan:", "[MeshService.cpp:ApplyTexture:"
    ].map { Data($0.utf8) }

    static func read(base: URL, since launch: Date?, now: Date,
                     onRead: ((Int) -> Void)? = nil) -> Self? {
        guard let launch else { return nil }
        let file = base.appendingPathComponent("Logs/wine.log")
        guard file.path == file.resolvingSymlinksInPath().path else { return nil }
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size > 0 else { return nil }
        // A busy job usually reports near EOF. Fetch the rest of the bounded
        // window only across long gaps. Anchor both reads to the original EOF.
        let count = min(512 * 1024, Int(before.st_size))
        let tailCount = min(count, 16 * 1024)
        func readBlock(_ length: Int, at offset: off_t) -> Data? {
            var bytes = Data(count: length)
            guard bytes.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, length, offset) }) == length else { return nil }
            onRead?(length)
            return bytes
        }
        func lines(_ bytes: Data, offset: off_t) -> Data {
            guard offset > 0 else { return bytes }
            guard let lf = bytes.firstIndex(of: 10) else { return Data() }
            return bytes[(lf + 1)...]
        }
        let tailOffset = before.st_size - off_t(tailCount)
        guard let tail = readBlock(tailCount, at: tailOffset) else { return nil }
        var data = lines(tail, offset: tailOffset)
        var marker = latestMarker(data)
        // Even a cancellation or expired callback supersedes all older progress.
        if marker == nil && count > tailCount {
            let offset = before.st_size - off_t(count)
            guard var prefix = readBlock(count - tailCount, at: offset) else { return nil }
            prefix.append(tail)
            data = lines(prefix, offset: offset)
            marker = latestMarker(data)
        }
        guard lstat(file.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              after.st_size >= before.st_size else { return nil }
        return decode(data, marker: marker, since: launch, now: now)
    }

    static func parse(_ data: Data, since launch: Date, now: Date) -> Self? {
        decode(data, marker: latestMarker(data), since: launch, now: now)
    }

    private static func latestMarker(_ data: Data) -> (Int, Int)? {
        guard let end = data.lastIndex(of: 10) else { return nil }
        var start = data.startIndex
        var kind: Int?
        for (index, marker) in markers.enumerated() {
            if let hit = data.range(of: marker, options: .backwards, in: start..<end) {
                start = hit.lowerBound
                kind = index
            }
        }
        return kind.map { (start, $0) }
    }

    private static func decode(_ data: Data, marker: (Int, Int)?, since launch: Date, now: Date) -> Self? {
        guard let (start, kind) = marker, let lf = data[start...].prefix(1024).firstIndex(of: 10) else { return nil }
        let header = data[..<start].suffix(128)
        let first = header.lastIndex(of: 10).map { $0 + 1 } ?? header.startIndex
        guard let row = String(data: data[first..<lf], encoding: .utf8),
              row.range(of: #"^\[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}\] \[info\] \[\d+\] \[\w+\.cpp:\w+:\d+\] "#, options: .regularExpression) != nil,
              let stamp = clock.date(from: String(row.dropFirst().prefix(23))), stamp >= launch, stamp <= now else { return nil }
        let age = Int(now.timeIntervalSince(stamp))
        guard age < 1800 else { return nil }
        let stage: String, key: String
        switch kind {
        case 0:
            stage = "完成扫描"
            key = "] [SingleScan] Send device progress: method=SetSaveScanProgress, type=0, progress="
        case 1:
            if row.contains("Type: 4,") { stage = "生成网格" }
            else if row.contains("Type: 65,") { stage = "贴图" }
            else { return nil }
            key = ", Percentage: "
        case 2:
            stage = "导出 OBJ"
            key = "] export progress percentage: "
        case 4 where row.contains("] Calling finish post"):
            return Self(stage: "完成扫描", percent: nil, age: age)
        case 6 where row.contains("] Texture mesh data id ") && row.contains(" start"):
            return Self(stage: "贴图", percent: nil, age: age)
        default: return nil // New scan, transition, cancellation or unrecognized result.
        }
        guard let keyRange = row.range(of: key),
              let token = row[keyRange.upperBound...].split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == "\r" }).first,
              let value = Double(token), (0...100).contains(value), value < 100 || age < 60 else { return nil }
        return Self(stage: stage, percent: Int(value), age: age)
    }
}
