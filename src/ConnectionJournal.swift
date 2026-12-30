import Foundation

/// Never retain free-form logs, network names, addresses, IDs, or wall-clock time.
struct ConnectionSnapshot: Equatable {
    enum USB: String { case attached = "USB 已接入", missing = "未见有线 S1", unknown = "USB 未知" }
    let usb: USB
    let link: LinkState
    let discovery: Diagnostics.Discovery?
    let error: Diagnostics.ConnectionError?
    let evidence: LinkEvidence

    init(device: String, link: LinkState, evidence: LinkEvidence, hints: Diagnostics.Hints) {
        usb = device.hasPrefix("S1") ? .attached : device == "未检测到有线 S1" ? .missing : .unknown
        self.link = link
        let active = link != .idle
        discovery = active && link != .online ? hints.discovery : nil
        error = active && link != .online ? hints.error : nil
        var facts = active ? evidence : LinkEvidence()
        // A kernel handshake by itself never proves the toolbar is online.
        if link != .online || facts.connected != true {
            facts.firmware = nil
            facts.license = nil
            facts.blocked = nil
            facts.wirelessHandshake = false
        }
        if usb != .missing { facts.wirelessHandshake = false }
        self.evidence = facts
    }

    var search: String {
        if link == .online { return "已在线，跳过搜索记录检查" }
        switch discovery {
        case .scanning: return "已返回网络列表，可能有缓存"
        case .unavailable: return "未返回可用网络"
        case .noScanner: return "搜索列表中未见 S1"
        case .found: return "发现候选设备"
        case nil: return "暂无搜索记录"
        }
    }
    var handshake: String {
        if link == .idle { return "未启动" }
        if evidence.wirelessHandshake { return "无线握手已确认" }
        if link == .online { return usb == .attached ? "软件显示在线" : "软件显示在线，连接方式待核对" }
        if link == .offline { return "软件显示离线" + (error.map { " · 曾报错 " + $0.rawValue } ?? "") }
        if let error { return "曾报错 " + error.rawValue }
        if evidence.connected == true { return "已收到响应，等待软件确认" }
        if evidence.connected == false { return "上次握手未成功" }
        if evidence.discovered { return "已发现设备，等待握手" }
        return "暂无握手记录"
    }
    var needsAttention: Bool {
        evidence.firmware == false || evidence.license == false || evidence.blocked == true
    }
    var checks: String {
        func label(_ value: Bool?) -> String {
            guard let value else { return "未知" }
            return value ? "通过" : "未通过"
        }
        let blocked = evidence.blocked == true ? " · 设备受限" : ""
        return "固件" + label(evidence.firmware) + " · 许可" + label(evidence.license) + blocked
    }
    var summary: String {
        [usb.rawValue, link.rawValue, search, handshake, "失败记录 \(evidence.failedAttempts)", checks]
            .joined(separator: " / ")
    }
}

struct ConnectionJournal {
    struct Event {
        let seconds: Int
        let snapshot: ConnectionSnapshot
        var text: String { "+\(seconds)s　\(snapshot.summary)" }
    }
    private var start: TimeInterval?
    private(set) var elapsed = 0
    private(set) var events: [Event] = []
    var recording: Bool { start != nil }
    private static let duration = 900
    private static let limit = 300

    mutating func begin(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard now.isFinite, !recording else { return }
        events.removeAll(keepingCapacity: true)
        elapsed = 0
        start = now
    }
    mutating func stop() { start = nil }
    mutating func observe(_ snapshot: ConnectionSnapshot, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let start else { return }
        let delta = now - start
        guard delta.isFinite, delta >= Double(elapsed) else { stop(); return }
        elapsed = Int(min(Double(Self.duration), delta))
        guard delta < Double(Self.duration) else { stop(); return }
        if events.last?.snapshot != snapshot {
            events.append(Event(seconds: elapsed, snapshot: snapshot))
            if events.count >= Self.limit { stop() }
        }
    }
    var report: String {
        let header = "S1 连接状态变化 · 采样跨度 \(elapsed) 秒\n只记录观察到的状态，未确认实际网络路径。失败记录来自近期日志，可能随日志轮换减少。\n"
        return header + events.map(\.text).joined(separator: "\n") + "\n"
    }
}
