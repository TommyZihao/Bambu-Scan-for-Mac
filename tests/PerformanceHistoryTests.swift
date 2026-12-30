import Foundation
@main enum TestPerformanceHistory {
    static func main() {
        var history = PerformanceHistory()
        let f = DateFormatter()
        f.locale = Locale(identifier:"en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let first = f.date(from:"2030-02-02 10:30:15.200")!
        let launch = first.addingTimeInterval(-10)
        let live = LiveMetrics(cpuPercent: 180, residentBytes: 2<<30, systemGPUPercent: 30, processCount: 3)
        func add(_ offset: Double, _ frame: Double, _ complete: Bool = false) {
            history.update(now:first.addingTimeInterval(offset), launch:launch, live:live,
                           end:f.string(from:first.addingTimeInterval(frame)), complete:complete,
                           fps:60, warning:"test")
        }
        add(0,-12)
        precondition(history.samples.last?.input == nil)
        add(3,2)
        precondition(history.samples.last?.input == 60 && history.samples.last?.gib == 2 && history.warning != nil)
        history.resetInput()
        precondition(history.samples.allSatisfy { $0.input == nil } && history.samples.last?.cpu == 180 && history.warning == nil)
        add(3,2)
        precondition(history.samples.last?.input == 60)
        add(6,2)
        precondition(history.samples.last?.input == nil && history.warning == nil)
        add(9,8,true)
        precondition(history.samples.last?.input == nil)
        for i in 4...60 {add(Double(i*3), Double(i*3))}
        precondition(history.samples.count == 31)
        add(0,-7)
        precondition(history.samples.count == 1 && history.samples[0].input == nil)
        history.update(now:first, launch:nil, live:live, end:nil, complete:false, fps:60, warning:"test")
        precondition(history.samples[0].cpu == nil && history.samples[0].gpu == 30 && history.warning == nil)
        print("PASS bounded history, missing and stale frames, pause, restarts and clock changes")
    }
}
