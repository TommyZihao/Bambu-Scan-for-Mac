// swiftc -swift-version 5 src/Reconnect.swift tests/ReconnectTests.swift -o "$TMPDIR/reconnect-tests"
// "$TMPDIR/reconnect-tests"
import Foundation

private let launched = Date(timeIntervalSinceReferenceDate: 900)
private let device: UInt64 = 99

private func instant(_ offset: TimeInterval) -> Date {
    Date(timeIntervalSinceReferenceDate: 1_000 + offset)
}

private extension ReconnectPlan {
    static func armed() -> Self {
        var plan = Self()
        plan.arm(now: instant(0), session: launched, usbID: device)
        return plan
    }

    mutating func step(_ offset: TimeInterval, session: Date? = nil, usbID: UInt64? = device,
                       online: Bool = false, idle: Bool = true, blocked: Bool = false) -> Bool {
        tick(now: instant(offset), session: session, usbID: usbID, online: online, idle: idle, blocked: blocked)
    }
}

private func check(_ ok: Bool, _ description: String, line: Int = #line) {
    if !ok {
        FileHandle.standardError.write(Data("ReconnectTests failed at \(line): \(description)\n".utf8))
        exit(1)
    }
}

@main
private enum ReconnectTests {
    static func main() {
        var grace = HandshakeGrace()
        func waiting(_ t: Double, _ id: UInt64? = device, _ online: Bool = false, _ app: Date? = launched) -> Bool {
            grace.waiting(now: instant(t), session: app, usbID: id, online: online)
        }
        check(!waiting(0, nil) && waiting(1) && waiting(6), "expected a bounded retry after attach")
        check(grace.remaining(now: instant(6)) == 35, "incorrect remaining grace")
        check(!waiting(7, device, true) && !waiting(8), "new failure hidden after a successful handshake")
        check(grace.remaining(now: instant(8)) == 0, "stale grace after online")
        check(waiting(9, 100) && waiting(42, 100) && waiting(48.9, 100), "cold retry ended too early")
        check(!waiting(49, 100) && !waiting(51, 100), "timeout restarted without a new attachment")
        check(!waiting(52, 100, false, nil) && waiting(53, 100, false, instant(53)), "restart failed to refresh grace")
        check(!waiting(50, 100, false, instant(53)), "clock change prolonged grace")
        check(!waiting(54, nil) && waiting(55, 101) && waiting(88, 101), "reinsert did not receive a new grace period")
        check(!waiting(89, 101, true) && !waiting(90, 101), "successful retry left a stale wait")
        check(waiting(91, 102) && !waiting(131, 102), "replacement without an observed unplug")
        print("PASS USB handshake grace, success, restart and expiry")

        var plan = ReconnectPlan()
        check(!plan.isArmed && plan.message == nil, "unexpected initial state")
        check(!plan.step(0) && !plan.step(1), "idle system started on its own")
        plan = .armed()
        check(plan.isArmed && plan.message?.contains("保存") == true, "missing normal exit prompt")
        check(!plan.step(1, session: launched) && !plan.step(2, session: launched), "running app ignored")
        check(!plan.step(3, idle: false) && plan.message?.contains("后台") == true, "processes still active")
        check(!plan.step(4) && !plan.step(4) && !plan.step(4.2) && !plan.step(4.9),
              "rapid refreshes bypassed the consecutive idle requirement")
        check(plan.step(5), "two independent idle observations expected")
        check(!plan.isArmed && plan.message == nil, "consumed action still displayed")
        check(!plan.step(6) && !plan.step(7) && !plan.step(8, session: instant(6)), "unrequested retry")
        print("PASS explicit action, normal exit and one-shot dispatch")

        for interruption in 0...2 {
            plan = .armed()
            check(!plan.step(1), "first observation launched")
            switch interruption {
            case 0:
                check(!plan.step(2, idle: false), "old process reappeared")
            case 1:
                check(!plan.step(2, session: launched), "old app reappeared")
            default:
                check(!plan.step(2, blocked: true) && !plan.step(3, blocked: true), "busy operation ignored")
                check(plan.message?.contains("备份") == true, "busy reason missing")
            }
            check(plan.isArmed && !plan.step(4) && plan.step(5), "idle count survived an interruption")
        }
        print("PASS consecutive confirmations and busy operations")

        for reason in ["未检测", "改变", "在线", "重新打开"] {
            plan = .armed()
            check(!plan.step(1), "first observation launched")
            let issued: Bool
            switch reason {
            case "未检测": issued = plan.step(2, usbID: nil)
            case "改变": issued = plan.step(2, usbID: device + 1)
            case "在线": issued = plan.step(2, online: true, blocked: true)
            default: issued = plan.step(2, session: instant(1), idle: false, blocked: true)
            }
            check(!issued && !plan.isArmed && plan.message?.contains(reason) == true, "lost cancellation reason")
            check(!plan.step(3) && !plan.step(4), "reappearing device or app rearmed automatically")
            check(!plan.step(12) && plan.message == nil, "stale explanation")
        }
        print("PASS USB loss, replacement, online and app restart")

        for offset in [4.0, 36.0] {
            plan = .armed()
            check(!plan.step(5), "first observation launched")
            check(!plan.step(offset) && !plan.isArmed && plan.message?.contains("时间") == true, "clock jump")
            check(!plan.step(offset + 1) && !plan.step(offset + 2), "clock jump rearmed")
        }
        plan = .armed()
        for t in stride(from: 30, through: 270, by: 30) {
            check(!plan.step(Double(t), blocked: true) && plan.isArmed, "premature timeout")
        }
        check(!plan.step(299) && plan.isArmed && !plan.step(300), "issued action at timeout")
        check(!plan.isArmed && plan.message?.contains("5 分钟") == true, "timeout reason missing")
        check(!plan.step(299) && plan.message == nil, "old message after clock rollback")
        print("PASS elapsed limit, clock changes and long gaps")

        plan = .armed()
        check(!plan.step(1), "first observation launched")
        plan.cancel()
        check(!plan.isArmed && plan.message == nil && !plan.step(2) && !plan.step(3), "user cancel ignored")
        plan.arm(now: instant(4), session: instant(5), usbID: device)
        check(!plan.isArmed, "accepted launch time in future")
        plan.arm(now: instant(5), session: launched, usbID: 0)
        check(!plan.isArmed, "accepted missing registry identity")
        plan.arm(now: instant(6), session: launched, usbID: device)
        check(!plan.step(7), "new arm skipped first confirmation")
        plan.arm(now: instant(8), session: instant(8), usbID: device + 1)
        check(!plan.step(9, usbID: device + 1) && plan.step(10, usbID: device + 1),
              "new explicit request inherited old state")
        print("PASS manual cancellation and fresh request")
    }
}
