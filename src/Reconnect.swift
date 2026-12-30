import Foundation

/// Allow the built-in USB retry to finish before suggesting a separate launch.
/// A previous success ends the grace period for that device/session.
struct HandshakeGrace {
    // Cold starts can take over 30 s including the built-in connection retries.
    static let duration: TimeInterval = 40
    private var session: Date?
    private var usbID: UInt64?
    private var since: Date?

    func remaining(now: Date) -> Int {
        guard let since, (0..<Self.duration).contains(now.timeIntervalSince(since)) else { return 0 }
        return Int(ceil(Self.duration - now.timeIntervalSince(since)))
    }

    mutating func waiting(now: Date, session: Date?, usbID: UInt64?, online: Bool) -> Bool {
        if session != self.session || usbID != self.usbID {
            self.session = session
            self.usbID = usbID
            since = now
        }
        guard let session, session <= now, let usbID, usbID != 0, !online, let since,
              (0..<Self.duration).contains(now.timeIntervalSince(since)) else {
            self.since = nil
            return false
        }
        return true
    }
}

/// One explicit request, bound to the original app launch and USB attachment.
/// The caller owns all process and device checks, including the final launch.
struct ReconnectPlan: Sendable {
    private struct Request: Sendable {
        let armed: Date
        let session: Date
        let usbID: UInt64
        var checked: Date
        var firstIdle: Date?
    }

    private var request: Request?
    private var noticeSince: Date?
    private(set) var message: String?
    var isArmed: Bool { request != nil }

    private static let exitPrompt = "请保存项目并正常退出 Bambu Scan。助手会尝试重连一次。"

    mutating func arm(now: Date, session: Date, usbID: UInt64) {
        cancel()
        guard now.timeIntervalSince(session).isFinite, session <= now else {
            stop("无法核对软件启动时间。", now: now)
            return
        }
        guard usbID != 0 else {
            stop("无法确认当前连接的扫描仪。", now: now)
            return
        }
        request = Request(armed: now, session: session, usbID: usbID, checked: now)
        message = Self.exitPrompt
    }

    mutating func cancel() {
        request = nil
        noticeSince = nil
        message = nil
    }

    private mutating func stop(_ reason: String, now: Date) {
        request = nil
        noticeSince = now
        message = "已取消重连。" + reason
    }

    /// Poll even after cancellation so the short-lived explanation clears.
    /// A true result consumes the request before control returns to the caller.
    mutating func tick(now: Date, session: Date?, usbID: UInt64?, online: Bool,
                       idle: Bool, blocked: Bool) -> Bool {
        guard var pending = request else {
            if let noticeSince, !(0..<10).contains(now.timeIntervalSince(noticeSince)) { cancel() }
            return false
        }
        let elapsed = now.timeIntervalSince(pending.armed)
        let gap = now.timeIntervalSince(pending.checked)
        // A wall-clock jump and a long interruption in monitoring are
        // indistinguishable here. Require a fresh user action after either.
        if elapsed >= 300 {
            stop("等待已满 5 分钟。", now: now)
        } else if !gap.isFinite || gap < 0 || gap > 30 {
            stop("系统时间变化或检查中断，请重新确认连接。", now: now)
        } else if usbID == nil {
            stop("未检测到原来的 USB 连接。", now: now)
        } else if usbID != pending.usbID {
            stop("扫描仪的 USB 连接已改变。", now: now)
        } else if online {
            stop("扫描仪已在线。", now: now)
        } else if let session, session != pending.session {
            stop("Bambu Scan 已重新打开。", now: now)
        } else {
            pending.checked = now
            if blocked || session != nil || !idle {
                pending.firstIdle = nil
                if blocked {
                    message = "等待体检、安装或备份完成。"
                } else if session != nil {
                    message = Self.exitPrompt
                } else {
                    message = "等待 Bambu Scan 的后台进程退出。"
                }
            } else if let firstIdle = pending.firstIdle, now.timeIntervalSince(firstIdle) >= 1 {
                cancel()
                return true
            } else {
                // Repeated manual refreshes must not turn one exit observation
                // into two immediate checks or reset the entire quiet interval.
                if pending.firstIdle == nil { pending.firstIdle = now }
                message = "已检测到退出，正在再次确认可以重连。"
            }
            request = pending
        }
        return false
    }
}
