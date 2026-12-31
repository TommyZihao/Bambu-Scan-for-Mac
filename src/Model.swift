import SwiftUI
import Combine
import UniformTypeIdentifiers

@MainActor
final class ScanModel: ObservableObject {
    @Published var ready = false
    @Published var running = false
    @Published var mac: URL?
    @Published var installed = false
    @Published var rosetta = false
    @Published var device = "正在检测 USB"
    @Published var link = LinkState.idle
    @Published var stats: ScanStats?
    @Published var speckle: SpeckleStatus?
    var recentInfrared: SpeckleStatus? {
        guard let speckle, speckle.timestamp > (stats?.end ?? "") else { return nil }
        return speckle
    }
    @Published private(set) var infrared: InfraredStats?
    @Published private(set) var rounds = ScanRounds()
    var showingInfrared: Bool { infrared != nil || recentInfrared != nil }
    @Published private(set) var storage = StorageStatus(bytes: -1)
    @Published private(set) var flowWarning: String?
    @Published private(set) var flowStatus: String?
    @Published private(set) var connection: ConnectionSnapshot?
    @Published private(set) var onlineAtPause = false
    @Published private(set) var screenSync: ScreenSync?
    private let scanNotice = ScanNotice()
    private var recovery = WirelessRecovery()
    private let traffic = WirelessTraffic()
    private var journalGeneration = 0
    @Published private(set) var wifiStatus = WiFiActivity.Status.off
    private let wifiObserver = WiFiObserver()
    private var dashboardOpen = false
    @Published private(set) var journal = ConnectionJournal()
    @Published private(set) var retrySeconds = 0
    private var wantsConnection = false
    private var watch = InputWatch()
    private let irMonitor = InfraredMonitor()
    private var irTrigger = InfraredBackupTrigger()
    @Published var askDownload = false
    @Published var busy = false
    @Published var message = ""
    @Published var problem: String?
    @Published private(set) var processing: Processing?
    @Published var live = LiveMetrics.empty
    @Published var reconnect = ReconnectPlan()
    @Published private(set) var wiredID: UInt64?
    private var armedProfile: Profile?
    private var grace = HandshakeGrace()
    @Published private(set) var waitingForHandshake = false
    @Published var history = PerformanceHistory()
    @Published var quality: ScanQuality?
    @Published var analyzing = false
    @Published var analysisNote = ""
    @Published var diagnostic: DiagnosticReport?
    @Published var checking = false
    @Published var diagnosticNote = ""
    @Published var automaticProfile = Profile.recommended(memory: Runtime.ram)
    @Published private(set) var clientOK = false
    @Published private(set) var portOK = false
    @Published private(set) var clients = [ClientShelf.Entry]()
    @Published private(set) var clientNote = ""
    var compatibility: Compatibility {
        Compatibility(snapshot:connection, clientOK:clientOK, portOK:portOK)
    }
    func manageClient(_ target: ClientShelf.Entry?) {
        guard !busy, !checking, !backingUp, !running, !reconnect.isArmed else { return }
        busy = true
        message = "正在逐项校验客户端文件…"
        clientNote = ""
        inspections.async {
            do {
                let result = try ClientShelf.local.perform(select:target, idle:Diagnostics.idle)
                DispatchQueue.main.async {
                    self.clients = ClientShelf.local.list()
                    self.clientNote = result
                    self.finish()
                }
            } catch { DispatchQueue.main.async { self.finish(error) } }
        }
    }
    private var wantsQuality = false
    private var qualityStamp = ""
    private let inspections = DispatchQueue(label: "S1.Inspections", qos: .utility)
    @Published var backingUp = false
    @Published var backupText = ""
    @Published var backupFailed = false
    @Published var missedPause = false
    private var pending = PendingPause()
    private var backupGeneration = 0
    @Published var hasBackups = false
    @Published var backupFolder = ProjectBackup.root(in: Runtime.support)
    private let monitor = ScanMonitor()
    private let links = LinkMonitor()
    private let polling = DispatchQueue(label: "S1.Metrics", qos: .utility)
    private let snapshots = DispatchQueue(label: "S1.Backup", qos: .utility)
    private var trigger = BackupTrigger()
    private var session: Date?
    private var began = false
    private var refreshing = false

    func start(profile: Profile?, automatically: Bool) {
        dashboardOpen = true
        let shouldLaunch = !began && automatically && !CommandLine.arguments.contains("--dashboard")
            && !NSEvent.modifierFlags.contains(.option)
        began = true
        refresh(launchAfterCheck: shouldLaunch ? profile : nil, launchAuto: shouldLaunch && profile == nil)
    }

    func resetBackupTrigger() {
        backupGeneration &+= 1
        if pending.take() != nil { missedPause = true }
        trigger = BackupTrigger()
        irTrigger = InfraredBackupTrigger()
    }

    func selectConnection(_ selected: Bool) {
        wantsConnection = selected
        updateWiFiStatus()
        if selected { refresh(full:false) }
    }

    private func updateWiFiStatus() {
        let enabled = dashboardOpen && connection?.usb == .missing &&
            (journal.recording || wantsConnection || (running && link == .online && connection?.evidence.wirelessHandshake == true))
        let status = wifiObserver.update(enabled: enabled)
        if status != wifiStatus { wifiStatus = status }
    }

    func dashboardClosed() {
        dashboardOpen = false
        stopWiFiObservation()
    }

    private func stopWiFiObservation() {
        wifiStatus = wifiObserver.update(enabled: false)
        recovery = WirelessRecovery()
        onlineAtPause = false
        screenSync = nil
        scanNotice.update(nil, start:nil)
        let sampler = traffic
        polling.async { sampler.reset() }
    }

    func toggleJournal() {
        journalGeneration &+= 1
        let sampler = traffic
        polling.async { sampler.reset() }
        if journal.recording { journal.stop() }
        else {
            journal.begin()
            refresh(full:false)
        }
        updateWiFiStatus()
    }

    var setup: Bool { mac == nil || !installed }
    var needsMac: Bool { mac == nil }

    func refresh(full: Bool = true, launchAfterCheck: Profile? = nil, launchAuto: Bool = false) {
        guard !refreshing, !busy else { return }
        refreshing = true
        let app = Runtime.activeApp
        let launch = Runtime.startTime(of: app), pid = app?.processIdentifier
        running = app != nil
        if session != launch {
            resetBackupTrigger()
            processing = nil
            connection = nil
            stopWiFiObservation()
            watch = InputWatch()
            flowWarning = nil
            flowStatus = nil
            link = launch == nil ? .idle : .waiting
        }
        let force = session != launch || full
        session = launch
        let monitor = self.monitor, links = self.links, backup = ProjectBackup.root(in: Runtime.support)
        let details = wantsConnection || journal.recording
        let sampler = traffic, recording = journal.recording, generation = journalGeneration
        let dashboardVisible = dashboardOpen
        let irMonitor = self.irMonitor
        let verifyIdle = reconnect.isArmed && launch == nil
        polling.async {
            let mac = force ? S1Install.findMac() : nil
            let env = force ? Diagnostics.environment(mac:mac) : nil
            let clients = force ? ClientShelf.local.list() : []
            let device = Device.inspect()
            let now = Date()
            let observation = links.observationWithPause(base: Runtime.base, since: launch, usbID: device.attachment, now: now, force: force)
            let link = observation.state
            // Keep the header consistent across tabs when the toolbar is online without USB.
            let needEvidence = details || (link == .online && (dashboardVisible || device.attachment == nil))
            let evidence = needEvidence ? LinkEvidence.read(base: Runtime.base, since: observation.since, now: now,
                includeWirelessHistory: link == .online && device.description == "未检测到有线 S1") : LinkEvidence()
            let receive: WirelessTraffic.State?
            if dashboardVisible && device.description == "未检测到有线 S1" &&
                (recording || (link == .online && evidence.wirelessHandshake)) {
                receive = sampler.sample().state
            } else {
                sampler.reset()
                receive = nil
            }
            let hints = details && link != .online
                ? Diagnostics.recentHints(base: Runtime.base, since: observation.since, now: now) : Diagnostics.Hints()
            let storage = StorageStatus(bytes: Runtime.free)
            let ir = irMonitor.recent(base: Runtime.base, since: launch, force: force)
            let blue = monitor.sample(base: Runtime.base, force: force, session: launch,
                infraredStart: ir?.canReuseBlueHistory == true ? ir?.start : nil, infraredMatch: ir?.end)
            let stats = blue.stats
            let currentIR = ir.flatMap { $0.end > (stats?.end ?? "") ? $0 : nil }
            let sync = dashboardVisible && (link == .online || link == .unknown)
                ? ScreenSync.read(base: Runtime.base, since: observation.since,
                                  infrared: currentIR, now: Date()) : nil
            let speckle = currentIR == nil ? SpeckleStatus.recent(base: Runtime.base) : nil
            let processing = dashboardVisible ? Processing.read(base: Runtime.base, since: launch, now: Date()) : nil
            let live = LiveMetrics.sample()
            let previous = Runtime.support.appendingPathComponent("BambuScan Backups")
            let current = (try? FileManager.default.contentsOfDirectory(atPath: backup.path)) ?? []
            let folder = current.contains(where: { !$0.hasPrefix(".") }) ? backup : previous
            let hasBackups = folder.resolvingSymlinksInPath().path == folder.path &&
                FileManager.default.fileExists(atPath: folder.path)
            let idle = verifyIdle && Diagnostics.idle()
            DispatchQueue.main.async {
                self.refreshing = false
                guard !self.busy else { return }
                if let env {
                    self.mac = mac
                    self.rosetta = env.rosetta
                    self.automaticProfile = env.profile
                    self.clientOK = env.exe == .verified
                    self.portOK = env.mac == .verified && env.original
                    self.clients = clients
                }
                let active = Runtime.activeApp
                self.running = active != nil
                guard Runtime.startTime(of: active) == launch, active?.processIdentifier == pid else {
                    self.link = self.running ? .waiting : .idle
                    self.connection = nil
                    self.stopWiFiObservation()
                    self.history = PerformanceHistory()
                    self.processing = nil
                    self.live = .empty
                    self.refresh(full: full)
                    return
                }
                // The peripheral can change while reading large logs. Never publish
                // that snapshot or consume a queued relaunch for another device.
                let current = Device.inspect()
                self.device = current.description
                self.wiredID = current.attachment
                guard device.attachment == current.attachment else {
                    self.link = self.running ? .waiting : .idle
                    self.connection = nil
                    self.stopWiFiObservation()
                    self.waitingForHandshake = self.running
                    self.refresh(full: full, launchAfterCheck: launchAfterCheck, launchAuto: launchAuto)
                    return
                }
                let sampled = Date()
                if self.processing != processing { self.processing = processing }
                self.link = link
                self.waitingForHandshake = self.grace.waiting(now: sampled, session: launch,
                    usbID: device.attachment, online: link == .online)
                self.retrySeconds = self.grace.remaining(now: sampled)
                if self.waitingForHandshake { self.link = .waiting }
                self.onlineAtPause = self.link == .unknown && observation.pauseOnlineAt != nil
                self.storage = storage
                let previouslyIR = self.showingInfrared
                let previouslyCombined = self.infrared?.combined
                self.stats = stats
                if self.speckle != speckle { self.speckle = speckle }
                self.infrared = currentIR
                let usingIR = self.showingInfrared
                if previouslyIR != usingIR || previouslyCombined != currentIR?.combined { self.history.resetInput() }
                var updatedRounds = self.rounds
                updatedRounds.observe(launch: launch, laser: usingIR || blue.historyOnly ? nil : stats, match: currentIR)
                if self.rounds != updatedRounds { self.rounds = updatedRounds }
                let finished = stats?.complete == true || stats?.paused == true || stats?.pauseFailed == true || stats?.interrupted == true
                self.history.update(now: sampled, launch: launch, live: live,
                    end: usingIR ? self.infrared?.timestamp : stats?.end,
                    complete: usingIR ? self.infrared?.state != .scanning : finished,
                    fps: usingIR ? self.infrared?.recentRate : stats?.recentFPS,
                    warning: usingIR ? nil : stats?.trackingWarning)
                let blueWarning = self.watch.warning(now: sampled, session: launch,
                    freshFrame: self.history.samples.last?.input != nil, end: stats?.end,
                    pointPeak: stats?.pointPeak ?? -1, finished: usingIR || finished)
                let currentFailure = stats.flatMap { s in
                    (s.pauseFailed || s.interrupted) && !blue.historyOnly &&
                        ScanMonitor.belongsToLaunch(s.start, session: launch, now: sampled) ? s.coverageAdvice : nil
                }
                self.flowWarning = usingIR ? self.infrared?.warning : (currentFailure ?? blueWarning ?? self.history.warning)
                if usingIR {
                    self.flowStatus = currentIR?.flowStatus
                } else if currentFailure != nil {
                    self.flowStatus = stats?.pauseFailed == true ? "暂停异常" : "扫描曾中断"
                } else {
                    self.flowStatus = self.watch.stalled ? "未见新激光帧" : nil
                }
                var snapshot = ConnectionSnapshot(device: current.description, link: self.link, evidence: evidence, hints: hints)
                let stalled = usingIR
                    ? currentIR?.state == .scanning && (currentIR?.silentSeconds ?? 0) >= 5
                    : self.watch.stalled
                let scanning = usingIR ? currentIR?.state == .scanning :
                    !blue.historyOnly && !finished && (stats?.frames ?? 0) > 0
                if self.dashboardOpen {
                    snapshot.wirelessPhase = self.recovery.observe(snapshot, session: observation.since,
                                                                   scanning: scanning, stalled: stalled)
                    if self.journalGeneration == generation { snapshot.traffic = receive }
                    let advisory = scanning && !stalled && !self.waitingForHandshake ? sync : nil
                    if self.screenSync != advisory { self.screenSync = advisory }
                    self.scanNotice.update(advisory, start:scanning ? currentIR?.start : nil)
                    snapshot.repeatedStart = advisory != nil
                }
                self.connection = needEvidence || snapshot.wirelessPhase != nil || snapshot.repeatedStart ? snapshot : nil
                if recording && self.journal.recording && self.journalGeneration == generation {
                    self.journal.observe(snapshot)
                }
                self.updateWiFiStatus()
                if self.wantsQuality { self.loadQuality(force: false) }
                if live != self.live { self.live = live }
                self.backupFolder = folder
                self.hasBackups = hasBackups
                self.installed = Runtime.hasEXE
                self.ready = true
                if self.reconnect.isArmed || self.reconnect.message != nil {
                    let ready = self.reconnect.tick(now:Date(),session:launch,usbID:device.attachment,
                        online:self.link == .online, idle:idle, blocked:self.busy || self.backingUp || self.checking)
                    if ready, let target = self.armedProfile, let key = device.attachment {
                        self.armedProfile = nil
                        self.launch(target, reconnectID:key)
                        return
                    }
                    if !self.reconnect.isArmed { self.armedProfile = nil }
                }
                if let target = launchAuto ? env?.profile : launchAfterCheck,
                   self.rosetta, !self.setup, !self.running {
                    self.launch(launchAuto ? nil : target)
                }
                let enabled = UserDefaults.standard.bool(forKey: "autoBackup")
                let blueReady = self.trigger.update(stats, enabled: enabled && !usingIR && !blue.historyOnly, running: self.running)
                let irReady = self.irTrigger.update(self.infrared, enabled: enabled && usingIR, running: self.running)
                if let launch, Runtime.startTime(of: Runtime.activeApp) == launch {
                    if irReady, let ir = self.infrared { self.backup(after: .infrared(ir), since: launch) }
                    else if blueReady, let stats { self.backup(after: .blue(stats), since: launch) }
                }
            }
        }
    }

    func backup(after scan: PausedScan? = nil, since launch: Date? = nil, attempt: Int = 0) {
        let automatic = scan != nil
        guard !backingUp else {
            if let scan, let launch, pending.store(scan, since:launch) { missedPause = true }
            return
        }
        let generation = backupGeneration
        if automatic {
            guard UserDefaults.standard.bool(forKey: "autoBackup"),
                  launch != nil, session == launch, Runtime.startTime(of: Runtime.activeApp) == launch else {
                backupFailed = true
                backupText = "自动备份未完成。扫描会话已结束或自动备份已关闭，请检查项目并手动备份。"
                return
            }
        }
        backingUp = true
        backupFailed = false
        backupText = automatic ? "正在核对暂停记录和项目文件…" : "正在备份最近写入的扫描项目…"
        snapshots.async {
            do {
                var window: ClosedRange<Date>?
                var validate: (() -> Bool)?
                if let scan, let launch {
                    guard let range = scan.window(base: Runtime.base, since: launch) else {
                        throw ProjectBackup.Failure.changed
                    }
                    window = range
                    validate = {
                        UserDefaults.standard.bool(forKey: "autoBackup") &&
                        Runtime.startTime(of: Runtime.activeApp) == launch &&
                        scan.window(base: Runtime.base, since: launch) == range
                    }
                }
                let result = try ProjectBackup.snapshot(projects: Runtime.projects, support: Runtime.support,
                    automatic: automatic, window: window, validatePause: validate)
                DispatchQueue.main.async {
                    defer { self.drainPendingPause() }
                    self.backingUp = false
                    self.backupFolder = ProjectBackup.root(in: Runtime.support)
                    self.hasBackups = true
                    self.backupText = (result.created ? "已备份并校验  " : "已核对相同备份  ") + result.url.lastPathComponent
                }
            } catch {
                DispatchQueue.main.async {
                    defer { self.drainPendingPause() }
                    self.backingUp = false
                    if automatic, generation == self.backupGeneration, !self.pending.waiting, attempt < 3, let reason = error as? ProjectBackup.Failure,
                       [.busy, .changed, .empty].contains(reason) {
                        self.backupText = "尚未匹配到唯一且稳定的项目，稍后重试…"
                        self.retry(scan, launch, attempt, generation:generation)
                    } else {
                        self.backupFailed = true
                        self.backupText = (automatic ? "自动备份未完成。 " : "") + error.localizedDescription
                    }
                }
            }
        }
    }

    private func drainPendingPause() {
        guard !backingUp, let next = pending.take() else { return }
        if backupFailed { missedPause = true }
        backup(after:next.scan, since:next.launch)
    }

    private func retry(_ scan: PausedScan?, _ launch: Date?, _ attempt: Int, generation: Int) {
        // Keep reconnect and manual jobs out of the retry gap.
        backingUp = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            self.backingUp = false
            if self.pending.waiting || self.backupGeneration != generation {
                self.missedPause = true
                self.backupFailed = true
                self.backupText = "暂停记录或备份设置已变化，已取消上次自动备份。"
                self.drainPendingPause()
                return
            }
            self.backup(after: scan, since: launch, attempt: attempt + 1)
        }
    }

    func makeWorkingCopy(verifyOnly: Bool = false) {
        guard !backingUp else { return }
        let panel = NSOpenPanel()
        panel.title = verifyOnly ? "校验本机备份" : "从本机备份创建独立工作副本"
        panel.message = verifyOnly ? "请选择含 project.bspr 的项目文件夹。只检查文件，不创建副本。" : "请选择含 project.bspr 的整个项目文件夹。副本会放在 Bambu Scan 的 D 盘，原始备份将保留。"
        panel.prompt = verifyOnly ? "校验备份" : "创建副本"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = hasBackups ? backupFolder : Runtime.support
        guard panel.runModal() == .OK, let source = panel.url, !backingUp else { return }
        backingUp = true
        backupFailed = false
        backupText = verifyOnly ? "正在逐文件校验备份…" : "正在校验并创建独立工作副本…"
        snapshots.async {
            do {
                if verifyOnly {
                    let check = try ProjectBackup.verify(project: source)
                    DispatchQueue.main.async {
                        defer { self.drainPendingPause() }
                        self.backingUp = false
                        self.backupFailed = !check.verified
                        let size = ByteCountFormatter.string(fromByteCount:check.bytes, countStyle:.file)
                        let result = check.verified ? "SHA-256 校验通过" : "无原始校验单，仅确认文件可读"
                        self.backupText = "\(result) · \(check.files) 个文件 · \(size)。请在 Bambu Scan 中验证能否打开。"
                    }
                    return
                }
                let restored = try ProjectBackup.restore(project: source, exports: Runtime.exports)
                let copy = restored.url
                DispatchQueue.main.async {
                    defer { self.drainPendingPause() }
                    self.backingUp = false
                    self.backupFailed = !restored.verification.verified
                    let result = restored.verification.verified ? "校验通过" : "无原始校验单，无法核实原件"
                    self.backupText = "\(result)。已创建工作副本，请从 Bambu Scan 打开 D:\\\(copy.lastPathComponent)\\project.bspr"
                    NSWorkspace.shared.activateFileViewerSelecting([copy])
                }
            } catch {
                DispatchQueue.main.async {
                    defer { self.drainPendingPause() }
                    self.backingUp = false
                    self.backupFailed = true
                    self.backupText = error.localizedDescription
                }
            }
        }
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = needsMac ? "选择 BambuScan-0.1.2-arm64.dmg" : "选择官方 01.00.00.50 安装程序"
        panel.allowedContentTypes = [UTType(filenameExtension: needsMac ? "dmg" : "exe") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let file = panel.url {install(file)}
    }

    func finish(_ error: Error? = nil) {
        busy = false
        message = ""
        if let error {problem = error.localizedDescription}
        refresh()
    }

    func install(_ file: URL? = nil) {
        guard !busy, !Runtime.isRunning else {refresh();return}
        let current = mac
        busy = true
        message = "正在检查环境…"
        let report: (String) -> Void = { text in DispatchQueue.main.async { self.message = text } }
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                try Runtime.ensurePrerequisites(current == nil ? 2_000_000_000 : 12_000_000_000)
                if let current {
                    try S1Install.importSoftware(mac:current, local:file, progress:report)
                } else {
                    _ = try S1Install.fetchMac(local:file,progress:report)
                }
                DispatchQueue.main.async {self.finish()}
            } catch { DispatchQueue.main.async {self.finish(error)} }
        }
    }

    private func resolve(_ manual: Profile?) -> Profile? {
        if let manual { return manual }
        guard automaticProfile != .original else {
            problem = "自动检查未通过，请在「体检」中核对版本后手动选择配置。"
            return nil
        }
        return automaticProfile
    }

    func toggleReconnect(_ manual: Profile?) {
        if reconnect.isArmed {
            reconnect.cancel()
            armedProfile = nil
            return
        }
        guard let session, Runtime.startTime(of: Runtime.activeApp) == session,
              !busy, !checking, !backingUp, !waitingForHandshake, link != .online, let id = wiredID,
              Device.inspect().attachment == id else { refresh(); return }
        guard let profile = resolve(manual) else { return }
        reconnect.arm(now:Date(),session:session,usbID:id)
        armedProfile = profile
    }

    func launch(_ manual: Profile?, reconnectID: UInt64? = nil, wireless: Bool = false) {
        guard let mac, !busy, !Runtime.isRunning else {refresh();return}
        guard let profile = resolve(manual) else { return }
        reconnect.cancel()
        armedProfile = nil
        busy = true
        message = "正在校验运行环境…"
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                let env = try Runtime.checkLaunch(profile, mac:mac)
                if let reconnectID {
                    guard Diagnostics.idle(), Device.inspect().attachment == reconnectID else {
                        throw HelperFailure("连接已变化或旧进程仍在运行，已取消重连。")
                    }
                }
                DispatchQueue.main.async {
                    if let reconnectID, self.backingUp || Device.inspect().attachment != reconnectID {
                        self.finish(HelperFailure("备份进行中或 USB 连接已变化，已取消重连。"))
                        return
                    }
                    Launcher.open(mac,environment:env,wireless:wireless) { error in self.finish(error) }
                }
            } catch {DispatchQueue.main.async {self.finish(error)}}
        }
    }

    func export() {
        guard let stats else {return}
        save(stats.csv, name: "S1-scan.csv")
    }

    func save(_ body: String, name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [name.hasSuffix(".csv") ? .commaSeparatedText : .plainText]
        if panel.runModal() == .OK, let file = panel.url {
            do { try body.write(to: file, atomically: true, encoding: .utf8) }
            catch { problem = error.localizedDescription }
        }
    }

    func selectQuality(_ selected: Bool) {
        wantsQuality = selected
        if selected { loadQuality(force: true) }
    }

    private var currentStamp: String {
        guard let s = stats else { return "" }
        return "\(s.identity)/\(s.frames)/\(s.matchedMarkers)/\(s.zeroMarkers)/\(s.observedFailures)/\(s.complete)/\(s.paused)/\(s.interrupted)/\(s.pauseFailed)"
    }

    func loadQuality(force: Bool) {
        guard !analyzing else { return }
        guard let stats else {
            quality = nil
            qualityStamp = ""
            analysisNote = "暂无蓝光激光帧记录。"
            return
        }
        let stamp = currentStamp
        guard force || stamp != qualityStamp else { return }
        analyzing = true
        quality = nil
        analysisNote = ""
        inspections.async {
            let report = ScanQuality.recent(base: Runtime.base, matching: stats)
            DispatchQueue.main.async {
                self.analyzing = false
                guard self.currentStamp == stamp else {
                    if self.wantsQuality { self.loadQuality(force: true) }
                    return
                }
                self.quality = report
                self.qualityStamp = report == nil ? "" : stamp
                self.analysisNote = report == nil ? "记录有变化，暂停后可重新分析。" : ""
            }
        }
    }

    func inspect(repair: Bool = false) {
        guard !checking, !busy, !repair || (!running && !backingUp && diagnostic?.canRepair == true) else { return }
        checking = true
        diagnosticNote = ""
        if repair { busy = true; message = "正在准备独立运行副本…" }
        let links = self.links
        inspections.async {
            let outcome: String
            if repair {
                do { outcome = try Diagnostics.repair() }
                catch { outcome = error.localizedDescription }
            } else { outcome = "" }
            let result = Diagnostics.check(links: links)
            DispatchQueue.main.async {
                self.diagnostic = result
                self.automaticProfile = result.recommended
                self.checking = false
                self.diagnosticNote = outcome
                if repair { self.finish() }
            }
        }
    }
    func folder(_ path: URL) {
        guard FileManager.default.fileExists(atPath:path.path), NSWorkspace.shared.open(path) else {
            problem = "文件夹还未创建。请在 Bambu Scan 中保存或导出项目后重试。"
            return
        }
    }
}
