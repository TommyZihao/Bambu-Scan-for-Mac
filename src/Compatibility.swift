import Foundation

/// Offline reference for the tested client. A firmware check is never a scan result.
struct Compatibility: Equatable, Sendable {
    static let testedFirmware = "01.01.00.00"
    static let clientVersion = "01.00.00.50"
    static let portVersion = "0.1.2"
    enum State: String, Sendable {
        case pending = "等待当前设备握手"
        case unknown = "固件信息不全"
        case known = "与实测组合一致"
        case untested = "固件尚未实测"
        case software = "软件版本待核对"
        case blocked = "设备检查未通过"
    }
    var state: State
    let firmware: String?
    let clientOK: Bool
    let portOK: Bool
    let advice: String

    init(snapshot: ConnectionSnapshot?, clientOK: Bool, portOK: Bool) {
        self.clientOK = clientOK
        self.portOK = portOK
        let active = snapshot?.link == .online && snapshot?.evidence.connected == true
        let facts = active ? snapshot!.evidence : LinkEvidence()
        firmware = facts.firmwareVersion
        if facts.belowMinimum == true || facts.firmware == false || facts.license == false || facts.blocked == true {
            state = .blocked
            advice = facts.belowMinimum == true ? "客户端报告固件低于最低要求。请先核对拓竹的版本说明。" :
                "请在 Bambu Scan 核对固件与许可提示，先别开始采集。"
        } else if !clientOK || !portOK {
            state = .software
            advice = "到「体检」核对客户端与兼容层，暂不建议使用优化配置。"
        } else if !active {
            state = .pending
            advice = "请连接 S1 并等待上线。只显示当前会话的完整握手记录。"
        } else if firmware == nil || !facts.recognizedS1 || facts.firmware != true ||
                    facts.license != true || facts.blocked != false || facts.belowMinimum != false {
            state = .unknown
            advice = "当前记录不足以验证组合。请核对机身型号、版本及电脑上的设备提示。"
        } else if firmware == Self.testedFirmware {
            state = .known
            advice = "此前在 M3 Max 上完成过有线实扫。首次使用本版，请先短扫、暂停和保存。"
        } else {
            state = .untested
            advice = "握手通过，尚未验证采集和保存。建议先用 USB 直连，短扫后暂停、续扫、保存再打开。"
        }
    }
    var summary: String {
        let client = clientOK ? Self.clientVersion : "未确认"
        let port = portOK ? Self.portVersion : "未确认"
        return "S1 固件 \(firmware ?? "待确认") · Bambu Scan \(client) · macport \(port)\n\(state.rawValue) · \(advice)"
    }
}
