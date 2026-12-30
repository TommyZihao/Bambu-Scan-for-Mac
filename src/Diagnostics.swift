import Darwin
import Foundation
import Metal

enum DiagnosticLevel: String, Sendable {
    case ok = "通过", info = "提示", warning = "注意", error = "需处理"
}

struct DiagnosticItem: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let advice: String
    let level: DiagnosticLevel
}

struct DiagnosticReport {
    let items: [DiagnosticItem]
    let recommended: Profile
    let reason: String
    let canRepair: Bool
    let repairTitle: String

    var headline: String {
        if items.contains(where: { $0.level == .error }) { return "有项目需要处理" }
        if items.contains(where: { $0.level == .warning }) { return "有项目需要留意" }
        return "启动环境检查通过"
    }

    // Only the fixed vocabulary generated below is shareable. Never append URLs,
    // raw errors, timestamps, device properties, log lines or environment values.
    var summary: String {
        let lines = items.map {
            "[\($0.level.rawValue)] \($0.title) · \($0.detail)" + ($0.advice.isEmpty ? "" : " · " + $0.advice)
        }
        return (["S1 扫描助手 · \(headline)", "自动选择「\(recommended.label)」 · \(reason)"] + lines)
            .joined(separator: "\n")
    }
}

/// Synchronous, uncached checks for a background queue. No downloads, launches,
/// USB requests, project access or repairs as a side effect of checking.
enum Diagnostics {
    enum Verification { case verified, missing, mismatch }
    typealias CopyState = Runtime.CopyState
    enum Discovery { case scanning, unavailable, noScanner, found }
    enum ConnectionError: String {
        case wired = "2E01-0001-0005-0010"
        case handshake = "4295032886"
        case hotspot = "2E01-0001-0003-001C"
    }
    struct Hints {
        var error: ConnectionError?
        var failed: Bool { error != nil }
        var discovery: Discovery?
    }
    struct Environment {
        var system: OperatingSystemVersion
        var arm: Bool
        var metal: Bool
        var rosetta: Bool
        var memory: Int
        var free: Int64
        var mac: Verification
        var exe: Verification
        var original: Bool
        var payload: Bool
        var copy: CopyState
        var reserved: Bool

        var platform: Bool { arm && system.majorVersion >= 26 && metal && rosetta }
        var approved: Bool { platform && mac == .verified && exe == .verified && original }
        var canStage: Bool {
            approved && payload && free >= Diagnostics.minimum &&
                (copy == .missing || copy == .damaged) && !reserved
        }
        var profile: Profile {
            guard approved else { return .original }
            guard payload, copy == .ready || (copy == .missing && canStage) else { return .safe }
            return Profile.recommended(memory: memory)
        }
        var reason: String {
            guard platform else { return "请先补齐系统条件，暂不启用优化。" }
            guard approved else { return "版本或原件未通过校验，暂不启用优化。" }
            if memory < 32 { return "统一内存不足 32 GiB，优先控制编译并发。" }
            if profile == .safe { return "独立组件暂不可用，保留兼容层原有调度。" }
            return "统一内存至少 32 GiB，可启用 USB 重连和红外内存兼容。"
        }
    }

    private static let minimum: Int64 = 1_000_000_000
    private static let previous = "wine.previous"
    private static let fm = FileManager.default

    static func recommended(mac: URL?) -> Profile {
        environment(mac: mac).profile
    }

    static func check(links: LinkMonitor = LinkMonitor()) -> DiagnosticReport {
        let env = environment(mac: S1Install.findMac())
        let app = Runtime.activeApp
        let launch = Runtime.startTime(of: app)
        let device = Device.inspect()
        let sample = links.observation(base: Runtime.base, since: launch, usbID: device.attachment, force: true)
        let link = sample.state
        let hints = link == .online ? Hints() : recentHints(base: Runtime.base, since: sample.since)
        let usb = Device.inspect()
        let current = Runtime.activeApp
        let same = app?.processIdentifier == current?.processIdentifier && launch == Runtime.startTime(of: current) && device.attachment == usb.attachment
        let state: LinkState = current == nil ? .idle : (same && launch != nil ? link : .waiting)
        return report(env, busy: current != nil || !idle(), usb: usb.description, link: state,
                      failed: same && hints.failed, version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                      discovery: same ? hints.discovery : nil, error: hints.error ?? .wired)
    }

    static func report(_ env: Environment, busy: Bool, usb: String, link: LinkState,
                       failed: Bool, version: String?, discovery: Discovery? = nil,
                       error: ConnectionError = .wired) -> DiagnosticReport {
        var items = [DiagnosticItem]()
        func add(_ id: String, _ title: String, _ level: DiagnosticLevel, _ detail: String, _ advice: String = "") {
            items.append(DiagnosticItem(id: id, title: title, detail: detail, advice: advice, level: level))
        }
        let os = env.system
        let build = version.flatMap { matches($0, #"^[0-9]{1,4}(\.[0-9]{1,4}){1,3}\z"#) ? $0 : nil }
        let system = "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(env.memory) GiB"
        let hardware = env.arm && os.majorVersion >= 26 && env.metal
        add("system", "系统与内存", hardware ? .ok : .error,
            system + (hardware ? " · Apple 芯片 · Metal 3" : ""),
            hardware ? "" : "需要 Apple 芯片、macOS 26 或更高版本及 Metal 3。")
        add("rosetta", "Rosetta 2", env.rosetta ? .ok : .error,
            env.rosetta ? "可运行 x86_64 程序" : "无法运行 x86_64 程序",
            env.rosetta ? "" : "请安装 Rosetta 2 后重新检查。")

        let free = env.free
        let insufficient = free >= 0 && free < minimum && env.copy != .ready
        let storage = free < 0 ? "可用空间未知" : "可用约 \(free / 1_000_000_000) GB"
        add("disk", "磁盘空间", free >= 20_000_000_000 ? .ok : .warning, storage,
            insufficient ? "创建独立副本至少需要 1 GB。建议预留 20 GB。" :
                (free < 20_000_000_000 ? "建议预留至少 20 GB，较大项目需要更多空间。" : ""))

        switch env.mac {
        case .verified:
            add("mac", "macport", env.original ? .ok : .error,
                env.original ? "0.1.2 · 签名与原版组件校验通过" : "0.1.2 · 原版组件校验未通过",
                env.original ? "" : "请核对原版来源，助手不会修改原件。")
        case .missing:
            add("mac", "macport", .error, "未找到兼容层", "请先安装 macport 0.1.2。")
        case .mismatch:
            add("mac", "macport", .error, "签名或版本与 0.1.2 不符", "请核对来源。保留现有应用，暂停安装。")
        }
        switch env.exe {
        case .verified:
            add("exe", "Bambu Scan", .ok, "01.00.00.50 · 主程序 SHA-256 校验通过")
        case .missing:
            add("exe", "Bambu Scan", .error, "未找到拓竹主程序", "请导入 01.00.00.50 安装包。")
        case .mismatch:
            add("exe", "Bambu Scan", .warning, "主程序与 01.00.00.50 的摘要不符",
                "请核对来源与版本。确认可信后可用原版设置。")
        }
        add("payload", "助手 \(build ?? "版本未知")", env.payload ? .ok : .warning,
            env.payload ? "USB、内存与 GPU 组件签名和摘要均通过" : "内置桥接库校验未通过",
            env.payload ? "" : "请重新获取可信的助手安装包。")
        let repairable = env.canStage && !busy
        let action = env.copy == .damaged ? "修复独立副本" : "准备独立副本"
        switch env.copy {
        case .ready:
            add("copy", "独立 Wine 副本", .ok, "三个组件与 Wine 主程序校验通过",
                env.reserved ? "上次修复的旧副本仍保留在 wine.previous。" : "")
        case .unsafe:
            add("copy", "独立 Wine 副本", .warning, "目录含链接或类型异常", "请先核对目录，助手不会替换。")
        case .missing, .damaged:
            let broken = env.copy == .damaged
            let tip: String
            if env.reserved { tip = "请先在访达核对并移走 wine.previous，助手不会覆盖它。" }
            else if !env.approved || !env.payload { tip = "请先完成安装并通过前置校验。" }
            else if busy { tip = "如需准备副本，请先保存并正常退出 Bambu Scan。" }
            else if free < minimum { tip = "请确认至少有 1 GB 可用空间。" }
            else { tip = broken ? "修复时保留一个旧副本，原版不变。" : "仅均衡优化需要，可在启动前准备。" }
            add("copy", "独立 Wine 副本", broken || env.reserved ? .warning : .info,
                broken ? "副本校验未通过" : "尚未准备", tip)
        }

        let status = safeUSB(usb)
        let wired = status.hasPrefix("S1")
        let slow = status.hasSuffix(" Mbps") || matches(status, #"^S1 · USB [0-4] Gbps\z"#)
        add("usb", "有线设备", slow ? .warning : (wired ? .ok : .info), status,
            slow ? "请用原装线直连 USB 3 接口。" : (wired ? "" : "无线连接或离线处理无需 USB。"))
        if let discovery, link != .online, link != .idle {
            switch discovery {
            case .scanning:
                add("wifi", "近期无线搜索", .info, "软件已返回网络列表，可能来自缓存")
            case .unavailable:
                add("wifi", "近期无线搜索", .warning, "未检测到可用网络或无线搜索失败",
                    "请检查 Wi-Fi 是否开启，并核对定位与本地网络权限。")
            case .noScanner:
                add("wifi", "近期无线搜索", .warning, "搜索列表中未见 S1，可能有缓存",
                    "请确认 S1 已开启无线连接，靠近 Mac 后重新搜索。")
            case .found:
                add("wifi", "近期无线搜索", .info, "发现可选设备，尚待确认握手",
                    "请在 Bambu Scan 内选择对应的 S1，等待软件显示在线。")
            }
        }
        let wireless = !wired && link == .online
        let failure = failed && link != .online && link != .idle
        let tip: String
        if failure && error == .hotspot {
            tip = "软件连接热点时曾报错。请从 Mac 的 Wi-Fi 菜单加入 S1 热点，再等软件显示在线。期间可能无法上网。"
        } else if failure && wired && error == .handshake {
            tip = "软件找到设备，握手曾失败。请保持直连，等待自动重试。"
        } else if failure && wired { tip = "近期出现连接错误，可等待软件重试，核对供电和线缆。" }
        else if failure { tip = "连接曾失败。若用热点，请核对定位与本地网络权限，Wi-Fi 上网可能中断。" }
        else if link == .unknown { tip = "近期日志缺少完整状态，请在 Bambu Scan 中核对。" }
        else if wireless { tip = "已握手，可能使用无线连接。可在 Bambu Scan 核对。" }
        else if !wired && link != .idle { tip = "使用热点时请核对定位与本地网络权限，Wi-Fi 上网可能中断。" }
        else { tip = wired && !slow ? Device.advice(status: status, link: link) : "" }
        add("link", "软件握手", failure || link == .offline ? .warning : (link == .online ? .ok : .info),
            failure ? "\(link.rawValue) · \(error.rawValue)" : link.rawValue, tip)
        return DiagnosticReport(items: items, recommended: env.profile, reason: env.reason,
                                canRepair: repairable, repairTitle: action)
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }

    private static func safeUSB(_ status: String) -> String {
        if status == "S1 已接入 USB" || status == "未检测到有线 S1" ||
            matches(status, #"^S1 · USB [0-9]{1,6} [GM]bps\z"#) { return status }
        return "USB 状态未知"
    }

    static func recentFailure(base: URL, since launch: Date?, now: Date = Date()) -> Bool {
        recentHints(base: base, since: launch, now: now).failed
    }

    // Interpret one bounded snapshot in file order. Never retain Wi-Fi names,
    // addresses or counts. An online event supersedes earlier discovery errors.
    static func recentHints(base: URL, since launch: Date?, now: Date = Date()) -> Hints {
        var hints = Hints()
        guard let launch, launch <= now else { return hints }
        let file = base.appendingPathComponent("Logs/wine.log")
        guard Runtime.real(file, type: S_IFREG) else { return hints }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return hints }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return hints }
        let count = min(Int(info.st_size), 256 << 10)
        let offset = info.st_size - off_t(count)
        var bytes = Data(count: count)
        let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, offset) }
        var current = stat()
        guard n == count, lstat(file.path, &current) == 0, current.st_ino == info.st_ino,
              current.st_dev == info.st_dev, current.st_size == info.st_size,
              current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
              let end = bytes.lastIndex(of: 10) else { return hints }
        let start = offset == 0 ? 0 : (bytes.firstIndex(of: 10) ?? end) + 1
        guard start < end else { return hints }
        let markers = ["2E01-0001-0005-0010", "4295294992", "4295032886", "4295163932", "[DeviceHomeSync] toolbar device status changed:",
                       "[WirelessDiscovery] "].map { Data($0.utf8) }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = .autoupdatingCurrent
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        clock.isLenient = false
        var listDate: Date?
        for line in bytes[start..<end].split(separator: 10) where line.count <= 4096 {
            guard markers.contains(where: { line.range(of: $0) != nil }),
                  let text = String(data: line, encoding: .utf8),
                  matches(text, #"^\[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}\]"#),
                  let date = clock.date(from: String(text.dropFirst().prefix(23))),
                  date >= launch, date <= now, now.timeIntervalSince(date) <= 120 else { continue }
            if text.contains("[DeviceHomeSync] toolbar device status changed:"),
               LinkState.parse(Data(line) + Data([10])) == .online {
                hints = Hints()
                listDate = nil
            } else if let marker = text.range(of: "[WirelessDiscovery] ") {
                let row = text[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if row.hasPrefix("GetAllWifiList ") {
                    hints.discovery = nil
                    listDate = nil
                    guard matches(row, #"^GetAllWifiList total_wifi_count: [0-9]{1,9}, succeeded: (true|false)\z"#) else { continue }
                    listDate = date
                    hints.discovery = row.hasSuffix("false") || row.contains("count: 0,") ? .unavailable : .scanning
                } else if row.hasPrefix("nearby page updated, ") {
                    let scan = hints.discovery
                    hints.discovery = nil
                    guard matches(row, #"^nearby page updated, input_count: [0-9]{1,9}, delivered_count: [0-9]{1,9}, dialog_visible: true\z"#) else { continue }
                    let fields = row.components(separatedBy: ", ")
                    guard let input = Int(fields[1].dropFirst("input_count: ".count)),
                          let delivered = Int(fields[2].dropFirst("delivered_count: ".count)),
                          input >= delivered else { continue }
                    if delivered > 0 { hints.discovery = .found }
                    else if let listDate, (0...5).contains(date.timeIntervalSince(listDate)) {
                        // An empty dialog alone says nothing about the Wi-Fi adapter.
                        if scan == .unavailable { hints.discovery = .unavailable }
                        else if scan == .scanning || scan == .noScanner { hints.discovery = .noScanner }
                    }
                }
            } else if matches(text, #"\[WirelessConnectFlowController\.cpp:HandleConnectFailure:[0-9]+\] \[WirelessConnect\] attempt finished, [^\r\n]*, error_code: 4295163932\r?\z"#) {
                hints.error = .hotspot
            } else if matches(text, #"\bGetLastError\b[ ():=\t]+4295294992\b"#) ||
                matches(text, #"(?i)(connect|error|failed).*\b2E01-0001-0005-0010\b"#) {
                hints.error = .wired
            } else if matches(text, #"(?i)\bfailed to connect device\b.*\bGetLastError\b[ ():=\t]+4295032886\b"#) {
                hints.error = .handshake
            }
        }
        return hints
    }

    private static func matchesDigest(_ file: URL, _ digest: String) -> Bool {
        Runtime.real(file, type: S_IFREG) && (try? Runtime.checksum(file)) == digest
    }

    private static func environment(mac: URL?) -> Environment {
        #if arch(arm64)
        let arm = true
        #else
        let arm = false
        #endif
        let name = "Bambu Scan (macport).app"
        let candidates = [URL(fileURLWithPath: "/Applications"), fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        let installed = mac != nil || candidates.contains { Runtime.exists($0.appendingPathComponent(name)) }
        var env = Environment(system: ProcessInfo.processInfo.operatingSystemVersion, arm: arm,
                              metal: Runtime.metal?.supportsFamily(.metal3) == true, rosetta: Runtime.rosetta,
                              memory: Runtime.ram, free: Runtime.free, mac: installed ? .mismatch : .missing,
                              exe: .missing, original: false, payload: false, copy: .missing, reserved: false)
        if Runtime.exists(Runtime.exe) {
            env.exe = matchesDigest(Runtime.exe, Runtime.appDigest) ? .verified : .mismatch
        }
        let validDigest = Runtime.components.allSatisfy { matches($0.hash, #"^[a-f0-9]{64}\z"#) }
        env.payload = validDigest && Runtime.components.allSatisfy { $0.verified($0.payload) }
        guard let mac, Runtime.real(mac, type: S_IFDIR), S1Install.verifiedMac(mac) else { return env }
        env.mac = .verified
        let source = mac.appendingPathComponent("Contents/Resources/wine")
        let loader = source.appendingPathComponent("bin/wine")
        env.original = Runtime.originalsMatch(source) &&
            Runtime.real(loader, type: S_IFREG) && fm.isExecutableFile(atPath: loader.path)
        guard validDigest else { return env }
        env.copy = Runtime.copyState(Runtime.root, source: source)
        if env.copy != .unsafe {
            env.reserved = Runtime.exists(Runtime.root.deletingLastPathComponent().appendingPathComponent(previous))
        }
        return env
    }

    static func runningComponent(_ image: String, prefix: String, system: String, user: String) -> Bool {
        image.hasPrefix(prefix) || image.hasPrefix(system) || image.hasPrefix(user) ||
            (image.contains("/s1-session-") && image.contains("/wine/")) ||
            image.hasSuffix("/Bambu Scan.exe") || image.hasSuffix("/bambuscan-engine")
    }

    // A terminated launcher may still have Wine children. Check this user's
    // executable paths only, without arguments, environment or project names.
    static func idle() -> Bool {
        guard !Runtime.isRunning else { return false }
        let kind = UInt32(PROC_UID_ONLY)
        let needed = proc_listpids(kind, getuid(), nil, 0)
        guard needed > 0 else { return false }
        let stride = MemoryLayout<pid_t>.stride
        var ids = [pid_t](repeating: 0, count: Int(needed) / stride + 64)
        let filled = ids.withUnsafeMutableBytes { proc_listpids(kind, getuid(), $0.baseAddress, Int32($0.count)) }
        guard filled > 0, filled < ids.count * stride else { return false }
        let prefix = Runtime.fmSupport.path + "/macport-"
        let bundle = "/Applications/Bambu Scan (macport).app/Contents/"
        let userBundle = fm.homeDirectoryForCurrentUser.path + bundle
        var bytes = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in ids.prefix(Int(filled) / stride) where pid > 0 {
            let n = proc_pidpath(pid, &bytes, UInt32(bytes.count))
            if n <= 0 { continue }
            let image = String(decoding: bytes.prefix(Int(n)), as: UTF8.self)
            if runningComponent(image, prefix: prefix, system: bundle, user: userBundle) { return false }
        }
        return !Runtime.isRunning
    }

    static func repair() throws -> String {
        let unavailable = HelperFailure("未通过版本、空间或空闲检查。请保存并退出 Bambu Scan，重新体检后再试。")
        guard idle(), let mac = S1Install.findMac() else { throw unavailable }
        let env = environment(mac: mac)
        guard env.canStage else { throw unavailable }
        let root = Runtime.root
        let parent = root.deletingLastPathComponent()
        let source = mac.appendingPathComponent("Contents/Resources/wine")
        do {
            try Runtime.ensurePrerequisites(minimum)
            guard idle() else { throw unavailable }
            try Runtime.prepareParent(for: root)
            try publish(in: parent, replacing: env.copy == .damaged, prepare: { stage in
                guard idle() else { throw unavailable }
                try Runtime.prepare(mac: mac, at: stage)
            }, verify: { Runtime.copyState($0, source: source) == .ready && idle() }, allowed: {
                // The occupied reservation now holds the candidate, not a backup.
                let current = environment(mac: mac)
                return current.approved && current.payload && current.copy == env.copy
            })
        } catch let error as HelperFailure { throw error }
        catch { throw HelperFailure("未能准备独立副本。请检查可用空间及目录权限后重新体检。") }
        return env.copy == .damaged ? "独立副本已修复。原副本保留在相邻的 wine.previous。" : "独立副本已准备并通过校验。"
    }

    // One reserved slot per compatibility directory. With RENAME_SWAP the
    // damaged copy becomes the backup without deleting or merging anything.
    // Keep a failed candidate for inspection rather than deleting a changed tree.
    static func publish(in parent: URL, replacing: Bool, prepare: (URL) throws -> Void,
                        verify: (URL) -> Bool, allowed: () -> Bool) throws {
        let stopped = HelperFailure("目录或运行状态有变化，已停止。请核对 wine.previous 后重新体检。")
        guard Runtime.real(parent, type: S_IFDIR, owned: true) else { throw stopped }
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw stopped }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw stopped }
        let stage = parent.appendingPathComponent(previous)
        let destination = parent.appendingPathComponent("wine")
        func identity(_ name: String) -> ino_t? {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { return nil }
            return info.st_ino
        }
        func unchangedParent() -> Bool {
            var info = stat(), held = stat()
            return Runtime.real(parent, type: S_IFDIR, owned: true) && fstat(fd, &held) == 0 &&
                lstat(parent.path, &info) == 0 && info.st_ino == held.st_ino && info.st_dev == held.st_dev
        }
        let original = identity("wine")
        guard unchangedParent(), !Runtime.exists(stage), Runtime.exists(destination) == replacing,
              (original != nil) == replacing else { throw stopped }
        try prepare(stage)
        guard let candidate = identity(previous), unchangedParent(), allowed(), verify(stage),
              unchangedParent(), identity(previous) == candidate, identity("wine") == original else { throw stopped }
        let flags = replacing ? RENAME_SWAP : RENAME_EXCL
        guard renameatx_np(fd, previous, fd, "wine", UInt32(flags)) == 0 else { throw stopped }
    }
}
