import Foundation

@main
enum Test {
    static func main() {
        let facts = LinkEvidence(firmware:true, license:true, blocked:false, failedAttempts:1,
                                 connected:true, discovered:true)
        let hints = Diagnostics.Hints(error:.wired, discovery:.found)
        func snapshot(_ state: LinkState, _ device: String = "S1 private-123") -> ConnectionSnapshot {
            .init(device:device, link:state, evidence:facts, hints:hints)
        }
        let offline = snapshot(.offline), online = snapshot(.online)
        let noUSB = snapshot(.online, "未检测到有线 S1")
        precondition(noUSB.handshake.contains("待核对") && noUSB.usb == .missing)
        var wifi = facts
        wifi.wirelessHandshake = true
        func checked(_ state: LinkState, _ name: String = "未检测到有线 S1") -> ConnectionSnapshot {
            ConnectionSnapshot(device:name, link:state, evidence:wifi, hints:hints)
        }
        precondition(checked(.online).handshake == "无线握手已确认")
        precondition(!checked(.offline).evidence.wirelessHandshake)
        precondition(!checked(.online, "S1 已接入 USB").evidence.wirelessHandshake)
        precondition(!checked(.online, "USB 状态未知").evidence.wirelessHandshake)
        let air = checked(.online), lost = checked(.offline), unknown = checked(.unknown)
        let first = Date(timeIntervalSince1970: 1234), second = first.addingTimeInterval(120)
        var recovery = WirelessRecovery()
        func phase(_ value: ConnectionSnapshot, _ when: Double, scanning: Bool = true, stalled: Bool = false,
                   session: Date? = first) -> WirelessRecovery.Phase? {
            recovery.observe(value, session:session, scanning:scanning, stalled:stalled, now:when)
        }
        precondition(phase(lost, 0) == nil && phase(noUSB, 1, stalled:true) == nil && phase(lost, 2) == nil)
        precondition(phase(air, 3, stalled:true) == .silent && phase(air, 6) == nil)
        precondition(phase(unknown, 9) == nil && phase(lost, 12) == .waiting)
        for time in stride(from: 15.0, through: 99.0, by: 3) { precondition(phase(lost, time) == .waiting) }
        precondition(phase(lost, 102) == .prolonged && phase(air, 105) == nil)
        precondition(phase(lost, 108) == .waiting && phase(lost, 109, session:second) == nil)
        precondition(phase(air, 110) == nil && phase(online, 111) == nil && phase(lost,112) == nil)
        precondition(phase(air, 113) == nil && phase(lost, 110) == nil)
        precondition(phase(air, 114) == nil && phase(lost, 130) == nil)
        precondition(phase(air, 131) == nil && phase(unknown, 132) == nil && phase(unknown, 141) == nil && phase(lost, 144) == nil)
        precondition(phase(air, 145) == nil && phase(noUSB, 146) == nil && phase(lost, 147) == nil)
        precondition(phase(air, 150) == nil && phase(air, 153, scanning:false, stalled:true) == nil)
        precondition(phase(lost, 156, scanning:false) == nil)
        precondition(phase(air, 159) == nil && phase(lost, 162, scanning:false) == .waiting)
        var journalWithTraffic = ConnectionJournal()
        journalWithTraffic.begin(now:0)
        var sample = air
        sample.traffic = .active
        journalWithTraffic.observe(sample, now:1)
        journalWithTraffic.observe(sample, now:2)
        sample.traffic = .low
        journalWithTraffic.observe(sample, now:3)
        sample.wirelessPhase = .silent
        journalWithTraffic.observe(sample, now:4)
        precondition(journalWithTraffic.events.count == 3 && journalWithTraffic.report.contains("整张网卡"))
        precondition(journalWithTraffic.report.contains("停更") && !journalWithTraffic.report.contains("private"))
        sample.wirelessPhase = nil
        sample.repeatedStart = true
        journalWithTraffic.observe(sample, now:5)
        journalWithTraffic.observe(sample, now:6)
        journalWithTraffic.observe(air, now:7)
        precondition(journalWithTraffic.events.count == 5 && journalWithTraffic.report.contains("重复启动"))
        precondition(!air.summary.contains("重复启动"))
        print("PASS wireless drop, silence, retry guidance, reset and qualitative receive bands")
        wifi.connected = false
        precondition(!checked(.online).evidence.wirelessHandshake)
        precondition(offline.evidence.firmware == nil && offline.error == .wired)
        let lateDisconnect = ConnectionSnapshot(device:"S1", link:.offline, evidence:facts, hints:.init())
        precondition(offline.handshake.contains("离线") && lateDisconnect.handshake == "软件显示离线")
        precondition(online.evidence.license == true && online.error == nil)
        precondition(online.discovery == nil && online.search.contains("跳过"))
        precondition(offline.discovery == .found && !offline.search.contains("跳过"))
        precondition(snapshot(.idle).discovery == nil && snapshot(.idle).evidence == LinkEvidence())
        let unconfirmed = ConnectionSnapshot(device:"private", link:.online,
            evidence:LinkEvidence(firmware:true,license:true,blocked:true), hints:hints)
        precondition(unconfirmed.usb == .unknown && unconfirmed.checks == "固件未知 · 许可未知")
        let blocked = ConnectionSnapshot(device:"S1",link:.online,
            evidence:LinkEvidence(firmware:true, license:true, blocked:true, connected:true), hints:hints)
        precondition(blocked.needsAttention && !unconfirmed.needsAttention && !online.needsAttention)
        var journal = ConnectionJournal()
        journal.observe(offline, now:100)
        precondition(journal.events.isEmpty)
        journal.begin(now:100)
        journal.observe(offline, now:101)
        journal.observe(offline, now:102)
        journal.observe(online, now:103)
        journal.observe(noUSB, now:105)
        journal.observe(unconfirmed, now:106)
        precondition(journal.events.map(\.seconds) == [1,3,5,6] && !journal.report.contains("private"))
        journal.observe(online, now:1000)
        precondition(!journal.recording && journal.elapsed == 900 && journal.events.count == 4)
        journal.begin(now:100)
        journal.observe(online, now:99)
        precondition(!journal.recording && journal.events.isEmpty)
        journal.begin(now:0)
        for i in 0...300 { journal.observe(i % 2 == 0 ? offline : online, now:Double(i)) }
        precondition(!journal.recording && journal.events.count == 300)
        journal.begin(now:1000)
        journal.stop()
        journal.observe(offline, now:1001)
        precondition(journal.events.isEmpty)
        print("PASS offline connection timeline, no USB inference, status precedence, redaction and limits")
    }
}
