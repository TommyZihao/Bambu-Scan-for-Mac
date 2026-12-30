import Foundation

@main private enum ScanRoundsTests {
    static func main() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let launch = formatter.date(from: "2031-10-01 12:00:00.000")!
        func stamp(_ i: Int) -> String { formatter.string(from: launch.addingTimeInterval(Double(i))) }
        func laser(_ i: Int, paused: Bool = true, lost: Bool = false, peak: Int = 125) -> ScanStats {
            ScanStats(start:stamp(i), end:stamp(i+1), frames:61, seconds:1, fps:60,
                      markerMax:10, failures:lost ? -1 : 0, pointPeak:peak, complete:paused && !lost,
                      tailFailures:-1, paused:paused, interrupted:lost)
        }
        var rows = ScanRounds()
        rows.observe(launch:launch, laser:laser(-7), match:nil)
        rows.observe(launch:launch, laser:laser(1, paused:false), match:nil)
        precondition(rows.rows.isEmpty)
        for i in 1...14 { rows.observe(launch:launch, laser:laser(i*3), match:nil) }
        precondition(rows.rows.count == 12 && rows.rows[0].start == stamp(9))
        rows.observe(launch:launch, laser:laser(42, peak:142), match:nil)
        precondition(rows.rows.last?.peak == 142 && rows.rows.last?.unit == "帧/秒")
        precondition(rows.csv.hasSuffix("laser,1.0,60.0,,0,142,0,\n"))
        rows.observe(launch:launch, laser:laser(42, lost:true), match:nil)
        rows.observe(launch:launch, laser:laser(42), match:nil)
        rows.observe(launch:launch, laser:laser(39), match:nil)
        precondition(rows.rows.count == 12 && rows.rows.last?.interrupted == true)
        precondition(rows.csv.hasSuffix("laser,1.0,60.0,,,125,1,\n") && !rows.csv.contains("2031-"))
        precondition(rows.csv.split(separator:"\n").allSatisfy { $0.split(separator:",",omittingEmptySubsequences:false).count == 8 })
        rows.observe(launch:nil, laser:nil, match:nil)
        precondition(rows.rows.count == 12)
        rows.observe(launch:launch.addingTimeInterval(60), laser:laser(42), match:nil)
        precondition(rows.rows.isEmpty)
        print("PASS pause comparison, stale data, session boundary, late updates and numeric export")
    }
}
