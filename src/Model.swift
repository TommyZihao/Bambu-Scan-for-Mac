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
    @Published var askDownload = false
    @Published var busy = false
    @Published var message = ""
    @Published var problem: String?
    @Published var live = LiveMetrics.empty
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

    func start(profile: Profile, automatically: Bool) {
        let shouldLaunch = !began && automatically && !CommandLine.arguments.contains("--dashboard")
            && !NSEvent.modifierFlags.contains(.option)
        began = true
        refresh(launchAfterCheck: shouldLaunch ? profile : nil)
    }

    func resetBackupTrigger() {
        trigger = BackupTrigger()
    }
    var setup: Bool { mac == nil || !installed }
    var needsMac: Bool { mac == nil }

    func refresh(full: Bool = true, launchAfterCheck: Profile? = nil) {
        guard !refreshing, !busy else { return }
        refreshing = true
        let launch = Runtime.activeApp?.launchDate
        running = Runtime.isRunning
        if session != launch {
            resetBackupTrigger()
            link = launch == nil ? .idle : .waiting
        }
        let force = session != launch || full
        session = launch
        let monitor = self.monitor, links = self.links, backup = ProjectBackup.root(in: Runtime.support)
        polling.async {
            let mac = full ? S1Install.findMac() : nil
            let rosetta = full && Runtime.rosetta
            let link = links.recent(base: Runtime.base, since: launch, force: force)
            let stats = monitor.recent(base: Runtime.base, force: force)
            let live = LiveMetrics.sample()
            let previous = Runtime.support.appendingPathComponent("BambuScan Backups")
            let current = (try? FileManager.default.contentsOfDirectory(atPath: backup.path)) ?? []
            let folder = current.contains(where: { !$0.hasPrefix(".") }) ? backup : previous
            let hasBackups = folder.resolvingSymlinksInPath().path == folder.path &&
                FileManager.default.fileExists(atPath: folder.path)
            let device = Device.status()
            DispatchQueue.main.async {
                self.refreshing = false
                guard !self.busy else { return }
                if full {self.mac = mac; self.rosetta = rosetta}
                self.device = device
                let active = Runtime.activeApp
                self.running = active != nil
                self.link = active?.launchDate == launch ? link : (self.running ? .waiting : .idle)
                self.stats = stats
                if live != self.live { self.live = live }
                self.backupFolder = folder
                self.hasBackups = hasBackups
                self.installed = Runtime.hasEXE
                self.ready = true
                if let launchAfterCheck, self.rosetta, !self.setup, !self.running {
                    self.launch(launchAfterCheck)
                }
                let enabled = UserDefaults.standard.bool(forKey: "autoBackup")
                if self.trigger.update(stats, enabled: enabled, running: self.running),
                   let stats, let launch, Runtime.activeApp?.launchDate == launch {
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
                  launch != nil, Runtime.activeApp?.launchDate == launch else { return }
        }
        backingUp = true
        backupFailed = false
        backupText = automatic ? "正在核对暂停记录和项目文件…" : "正在备份最近写入的扫描项目…"
        snapshots.async {
            do {
                var window: ClosedRange<Date>?
                if let scan, let launch {
                    guard let fresh = ScanStats.recent(base: Runtime.base),
                          fresh.identity == scan.identity, fresh.complete else {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard self.session == launch, UserDefaults.standard.bool(forKey: "autoBackup") else {
                if !self.backingUp { self.backupText = "" }
                return
            }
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

    func launch(_ profile: Profile) {
        guard let mac, !busy, !Runtime.isRunning else {refresh();return}
        busy = true
        message = "正在校验运行环境…"
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                let env = try Runtime.checkLaunch(profile, mac:mac)
                DispatchQueue.main.async {
                    Launcher.open(mac,environment:env) { error in self.finish(error) }
                }
            } catch {DispatchQueue.main.async {self.finish(error)}}
        }
    }

    func export() {
        guard let stats else {return}
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "S1-scan.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        if panel.runModal() == .OK, let file = panel.url {
            do {try stats.csv.write(to:file,atomically:true,encoding:.utf8)}
            catch { problem = error.localizedDescription }
        }
    }
    func folder(_ path: URL) {
        guard FileManager.default.fileExists(atPath:path.path), NSWorkspace.shared.open(path) else {
            problem = "文件夹还未创建。请在 Bambu Scan 中保存或导出项目后重试。"
            return
        }
    }
}
