import AppKit

enum Launcher {
    @MainActor static func open(_ url: URL, environment: [String:String], wireless: Bool = false,
                                done: @escaping (Error?) -> Void) {
        guard !Runtime.isRunning else {
            done(HelperFailure("Bambu Scan 已运行。请先保存项目并退出，再切换配置。"))
            return
        }
        // All launch paths share this veto, including the CLI and auto-open.
        // Quitting the launcher does not guarantee the Wine prefix is free.
        guard Diagnostics.idle() else {
            done(HelperFailure("尚未确认旧的扫描进程已退出，请稍后刷新再启动。"))
            return
        }
        let selected: URL
        if wireless {
            #if S1_WIRELESS_HOST
            guard let host = WirelessLab.verifiedHost() else {
                done(HelperFailure("无线启动器未通过校验，未启动。"))
                return
            }
            selected = host
            #else
            done(HelperFailure("此构建未包含无线启动器。"))
            return
            #endif
        } else { selected = url }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        config.environment = environment
        NSWorkspace.shared.openApplication(at: selected, configuration: config) { app, error in
            DispatchQueue.main.async {
                done(error ?? (app == nil ? HelperFailure("未能启动 Bambu Scan。") : nil))
            }
        }
    }

    /// Maintenance commands deliberately never download or install applications.
    @MainActor static func commandLine() {
        let args = CommandLine.arguments
        guard args.count == 2, ["--check","--connection","--compatibility","--infrared","--ir-cadence","--matching","--prepare","--stats","--diagnose","--quality","--speckle","--launch-tuned","--launch-safe","--launch-original","--launch-wireless"].contains(args[1]) else {return}
        do {
            if args[1] == "--connection" || args[1] == "--compatibility" {
                let env = args[1] == "--compatibility" ? Diagnostics.environment(mac:S1Install.findMac()) : nil
                let launch = Runtime.startTime(of: Runtime.activeApp)
                let device = Device.inspect()
                let now = Date()
                let observation = LinkMonitor().observation(base: Runtime.base, since: launch, usbID: device.attachment, now: now)
                let facts = LinkEvidence.read(base: Runtime.base, since: observation.since, now: now,
                    includeWirelessHistory: observation.state == .online && device.description == "未检测到有线 S1")
                let hints = observation.state == .online ? Diagnostics.Hints()
                    : Diagnostics.recentHints(base: Runtime.base, since: observation.since, now: now)
                guard launch == Runtime.startTime(of: Runtime.activeApp), device.attachment == Device.inspect().attachment else {
                    throw HelperFailure("会话或设备正在变化，请稍后再试。")
                }
                let snapshot = ConnectionSnapshot(device:device.description, link:observation.state, evidence:facts, hints:hints)
                if let env {
                    print(Compatibility(snapshot:snapshot, clientOK:env.exe == .verified,
                                        portOK:env.mac == .verified && env.original).summary)
                } else { print(snapshot.summary) }
                exit(0)
            }
            if ["--infrared", "--ir-cadence", "--matching"].contains(args[1]) {
                let launch = Runtime.startTime(of: Runtime.activeApp)
                guard let ir = InfraredMonitor().recent(base: Runtime.base, since: launch) else {
                    throw HelperFailure("暂无可核对的红外散斑或蓝光混合跟踪记录。")
                }
                if args[1] == "--matching" { print(ir.matchingCSV, terminator:""); exit(0) }
                guard !ir.combined else { throw HelperFailure("最近一段为蓝光混合跟踪，请用 --matching。") }
                print(args[1] == "--ir-cadence" ? ir.cadenceCSV : ir.csv, terminator:"")
                exit(0)
            }
            if args[1] == "--diagnose" {
                print(Diagnostics.check().summary)
                exit(0)
            }
            if args[1] == "--speckle" {
                guard let status = SpeckleStatus.recent(base:Runtime.base) else {throw HelperFailure("暂无可核对的匹配记录。")}
                print("最近一次匹配成功记录的帧索引为 \(status.index)。无法据此确认保存帧数或项目完整性。")
                exit(0)
            }
            if args[1] == "--quality" {
                guard let q = ScanQuality.recent(base:Runtime.base) else {throw HelperFailure("暂无可用的蓝光扫描记录。")}
                print(q.text,terminator:"")
                exit(0)
            }
            if args[1] == "--stats" {
                guard let s = ScanStats.recent(base:Runtime.base) else {throw HelperFailure("暂无可用的激光扫描记录。")}
                print(s.csv,terminator:"")
                exit(0)
            }
            let mac = S1Install.findMac()
            print("\(Runtime.metal?.name ?? "未知 GPU") · \(Runtime.ram) GB · \(Device.status())")
            print("Rosetta=\(Runtime.rosetta) macport=\(mac != nil) exe=\(Runtime.hasEXE) running=\(Runtime.isRunning) bridge=\(Runtime.verifiedBridge(in:Runtime.root))")
            guard let mac else {throw HelperFailure("缺少匹配的兼容层。")}
            if args[1] == "--check" {
                #if S1_WIRELESS_HOST
                guard WirelessLab.verifiedHost() != nil else { throw HelperFailure("无线测试副本未通过校验。") }
                print("无线测试启动器校验通过。")
                #endif
                try Runtime.ensurePrerequisites(0)
                guard Runtime.hasEXE,try Runtime.checksum(Runtime.exe) == Runtime.appDigest else {throw HelperFailure("拓竹软件版本不匹配。")}
                exit(0)
            }
            let profile: Profile = args[1] == "--launch-original" ? .original : args[1] == "--launch-safe" ? .safe : .tuned
            let env = try Runtime.checkLaunch(profile,mac:mac)
            if args[1] == "--prepare" { print("独立运行目录校验通过。");exit(0) }
            open(mac, environment:env, wireless: args[1] == "--launch-wireless") { error in
                if let error {print(error.localizedDescription);exit(1)}
                print("已请求启动 · \(profile.label)")
                exit(0)
            }
            RunLoop.main.run(until:Date().addingTimeInterval(60))
            throw HelperFailure("等待启动超时。请查看兼容层窗口。")
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
