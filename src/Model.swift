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
    private var refreshing = false
    var setup: Bool { mac == nil || !installed }
    var needsMac: Bool { mac == nil }

    func refresh(full: Bool = true) {
        guard !refreshing, !busy else { return }
        refreshing = true
        let launch = Runtime.activeApp?.launchDate
        running = Runtime.isRunning
        DispatchQueue.global(qos: .utility).async {
            let mac = full ? S1Install.findMac() : nil
            let rosetta = full && Runtime.rosetta
            let link = LinkState.load(base:Runtime.base,since:launch)
            let stats = ScanStats.recent(base:Runtime.base)
            let device = Device.status()
            DispatchQueue.main.async {
                self.refreshing = false
                guard !self.busy else { return }
                if full {self.mac = mac; self.rosetta = rosetta}
                self.device = device
                self.link = link
                if self.stats?.complete != true || stats?.start != self.stats?.start || stats?.complete == true {
                    self.stats = stats
                }
                self.installed = Runtime.hasEXE
                self.running = Runtime.isRunning
                self.ready = true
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
