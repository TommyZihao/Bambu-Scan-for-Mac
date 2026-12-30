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
    @Published var askDownload = false
    @Published var busy = false
    @Published var message = ""
    @Published var problem: String?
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
    private var wantsQuality = false
    private var qualityStamp = ""
    private let inspections = DispatchQueue(label: "S1.Inspections", qos: .utility)
    @Published var backingUp = false
    @Published var backupText = ""
    @Published var backupFailed = false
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
        let shouldLaunch = !began && automatically && !CommandLine.arguments.contains("--dashboard")
            && !NSEvent.modifierFlags.contains(.option)
        began = true
        refresh(launchAfterCheck: shouldLaunch ? profile : nil, launchAuto: shouldLaunch && profile == nil)
    }

    func resetBackupTrigger() {
        trigger = BackupTrigger()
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
            link = launch == nil ? .idle : .waiting
        }
        let force = session != launch || full
        session = launch
        let monitor = self.monitor, links = self.links, backup = ProjectBackup.root(in: Runtime.support)
        let verifyIdle = reconnect.isArmed && launch == nil
        polling.async {
            let mac = full ? S1Install.findMac() : nil
            let rosetta = full && Runtime.rosetta
            let recommended = full ? Diagnostics.recommended(mac: mac) : nil
            let device = Device.inspect()
            let link = links.recent(base: Runtime.base, since: launch, usbID: device.attachment, force: force)
            let stats = monitor.recent(base: Runtime.base, force: force)
            let speckle = SpeckleStatus.recent(base: Runtime.base)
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
                if let recommended {
                    self.mac = mac
                    self.rosetta = rosetta
                    self.automaticProfile = recommended
                }
                let active = Runtime.activeApp
                self.running = active != nil
                guard Runtime.startTime(of: active) == launch, active?.processIdentifier == pid else {
                    self.link = self.running ? .waiting : .idle
                    self.history = PerformanceHistory()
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
                    self.waitingForHandshake = self.running
                    self.refresh(full: full, launchAfterCheck: launchAfterCheck, launchAuto: launchAuto)
                    return
                }
                self.link = link
                self.waitingForHandshake = self.grace.waiting(now: Date(), session: launch,
                    usbID: device.attachment, online: link == .online)
                if self.waitingForHandshake { self.link = .waiting }
                self.stats = stats
                if self.speckle != speckle { self.speckle = speckle }
                self.history.update(now: Date(), launch: launch, live: live, end: stats?.end,
                                    complete: self.recentInfrared != nil || stats?.complete == true || stats?.paused == true,
                                    fps: stats?.recentFPS, warning: stats?.trackingWarning)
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
                if let target = launchAuto ? recommended : launchAfterCheck,
                   self.rosetta, !self.setup, !self.running {
                    self.launch(launchAuto ? nil : target)
                }
                let enabled = self.recentInfrared == nil && UserDefaults.standard.bool(forKey: "autoBackup")
                if self.trigger.update(stats, enabled: enabled, running: self.running),
                   let stats, let launch, Runtime.startTime(of: Runtime.activeApp) == launch {
                    self.backup(after: stats, since: launch)
                }
            }
        }
    }

    func backup(after scan: ScanStats? = nil, since launch: Date? = nil, attempt: Int = 0) {
        let automatic = scan != nil
        guard !backingUp else {
            if automatic && attempt < 3 { retry(scan, launch, attempt) }
            return
        }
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
                if let scan, let launch {
                    guard let fresh = ScanStats.recent(base: Runtime.base),
                          fresh.identity == scan.identity, fresh.complete,
                          (SpeckleStatus.recent(base: Runtime.base)?.timestamp ?? "") <= fresh.end else {
                        throw HelperFailure("未确认本次暂停，已跳过。请在保存后手动备份。")
                    }
                    guard let range = fresh.backupWindow(base: Runtime.base, since: launch) else {
                        throw ProjectBackup.Failure.changed
                    }
                    window = range
                }
                let result = try ProjectBackup.snapshot(projects: Runtime.projects, support: Runtime.support,
                                                        automatic: automatic, window: window)
                DispatchQueue.main.async {
                    self.backingUp = false
                    self.backupFolder = ProjectBackup.root(in: Runtime.support)
                    self.hasBackups = true
                    self.backupText = (result.created ? "已备份  " : "已有相同备份  ") + result.url.lastPathComponent
                }
            } catch {
                DispatchQueue.main.async {
                    self.backingUp = false
                    if automatic, attempt < 3, let reason = error as? ProjectBackup.Failure,
                       [.busy, .changed, .empty].contains(reason) {
                        self.backupText = "尚未匹配到唯一且稳定的项目，稍后重试…"
                        self.retry(scan, launch, attempt)
                    } else {
                        self.backupFailed = true
                        self.backupText = (automatic ? "自动备份未完成。 " : "") + error.localizedDescription
                    }
                }
            }
        }
    }

    private func retry(_ scan: ScanStats?, _ launch: Date?, _ attempt: Int) {
        // Reserve the gap between attempts so reconnect cannot rotate logs mid-backup.
        // A retry queued behind a different backup must not release its reservation.
        let reserved = !backingUp
        if reserved { backingUp = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if reserved { self.backingUp = false }
            self.backup(after: scan, since: launch, attempt: attempt + 1)
        }
    }

    func makeWorkingCopy() {
        guard !backingUp else { return }
        let panel = NSOpenPanel()
        panel.title = "从本机备份创建独立工作副本"
        panel.message = "请选择含 project.bspr 的整个项目文件夹。副本会放在 Bambu Scan 的 D 盘，原始备份将保留。"
        panel.prompt = "创建副本"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = hasBackups ? backupFolder : Runtime.support
        guard panel.runModal() == .OK, let source = panel.url, !backingUp else { return }
        backingUp = true
        backupFailed = false
        backupText = "正在导出独立工作副本…"
        snapshots.async {
            do {
                let copy = try ProjectBackup.workingCopy(project:source, exports:Runtime.exports)
                DispatchQueue.main.async {
                    self.backingUp = false
                    self.backupText = "已创建工作副本。请从 Bambu Scan 打开 D:\\\(copy.lastPathComponent)\\project.bspr"
                    NSWorkspace.shared.activateFileViewerSelecting([copy])
                }
            } catch {
                DispatchQueue.main.async {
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

    func launch(_ manual: Profile?, reconnectID: UInt64? = nil) {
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
                    Launcher.open(mac,environment:env) { error in self.finish(error) }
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
        return "\(s.identity)/\(s.frames)/\(s.matchedMarkers)/\(s.zeroMarkers)/\(s.observedFailures)/\(s.complete)/\(s.paused)"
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
