import Foundation

@main enum ProtectionTests {
    static func main() {
        for (value, expected): (Int64, StorageStatus.Level) in [
            (-1,.unknown),(0,.critical),(5_000_000_000,.critical),
            (5_000_000_001,.low),(19_999_999_999,.low),(20_000_000_000,.normal),(.max,.normal)
        ] {
            let state = StorageStatus(bytes:value)
            precondition(state.level == expected && !state.label.isEmpty)
            precondition((state.warning == nil) == (expected == .normal))
        }
        print("PASS disk space thresholds, reserve, missing capacity and large volumes")
        let start = Date()
        var watch = InputWatch()
        func read(_ sec: Double, _ token: String?, _ fresh: Bool, _ points: Int = 0,
                  done: Bool = false, session: Date? = nil) -> String? {
            watch.warning(now:start.addingTimeInterval(sec), session:session ?? start, freshFrame:fresh,
                          end:token, pointPeak:points, finished:done)
        }
        precondition(read(0,"previous",false) == nil && read(9,"previous",false) == nil)
        precondition(read(10,"a",true) == nil && read(13,"b",true) == nil)
        precondition(read(16,"c",true) == nil && read(19,"d",true)?.contains("未见点云") == true)
        precondition(read(22,"e",true,120) == nil)
        precondition(read(25,"e",false,120) == nil && read(28,"e",false,120)?.contains("新激光帧") == true)
        precondition(watch.stalled)
        precondition(read(31,"f",true,120)?.contains("峰值") == true)
        precondition(!watch.stalled)
        precondition(read(34,"g",true,124) == nil && read(40,"g",false,124,done:true) == nil)
        precondition(read(43,"h",true) == nil && read(54,"h",false) == nil)
        precondition(read(55,"i",true) == nil && read(54,"i",false) == nil)
        precondition(read(60,"j",true) == nil && read(67,"j",false,session:start.addingTimeInterval(61)) == nil)
        precondition(read(70,"k",true) == nil && read(77,nil,false) == nil)
        print("PASS live input alerts, progress, pause, sample gaps, clock changes and restarts")
    }
}
