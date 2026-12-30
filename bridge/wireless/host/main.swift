import AppKit
import Foundation

// This companion has no installer, reset action or login callback handler.
@MainActor
final class HostDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var preparing = false
    private var status: NSStatusItem?
    private var permission: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard Stock.shared != nil else {
            fail("未找到通过校验的 macport 0.1.2 或 Wine 运行组件。请返回扫描助手进行体检。")
            return
        }
        for identifier in [Stock.id, Stock.hostID] {
            if NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
                !$0.isTerminated && $0.processIdentifier != getpid()
            }) {
                fail("请保存项目并退出已运行的 Bambu Scan，再从扫描助手启动。")
                return
            }
        }
        guard AppPaths.shared.isAppInstalled, Preflight.run().isReady else {
            fail("请先使用 S1 扫描助手完成安装及系统检查。")
            return
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status = item
        item.button?.title = "S1 · 正在准备着色器…"
        item.button?.toolTip = "S1 Wireless Lab"
        let menu = NSMenu()
        menu.delegate = self
        permission = menu.addItem(withTitle: "Wi-Fi Location", action: #selector(managePermission), keyEquivalent: "")
        permission?.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 S1 Wireless Lab", action: #selector(quit), keyEquivalent: "").target = self
        item.menu = menu
        preparing = true
        LocationPermissionController.shared.requestIfNeeded()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try WineManager.shared.launchBambuScan { code in
                    DispatchQueue.main.async {
                        self.preparing = false
                        if code != 0 && code != 15 {
                            self.fail("Bambu Scan 已退出（\(code)）。请在扫描助手中检查连接和运行环境。")
                        } else {
                            NSApp.terminate(nil)
                        }
                    }
                }
                DispatchQueue.main.async {
                    self.preparing = false
                    self.status?.button?.title = ""
                    self.status?.button?.image = NSImage(systemSymbolName: "wifi", accessibilityDescription: "S1 Wireless Lab")
                    self.status?.length = NSStatusItem.squareLength
                }
            } catch {
                DispatchQueue.main.async {
                    self.preparing = false
                    self.fail("请确认原版已退出，使用扫描助手检查安装和运行环境后重试。")
                }
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        permission?.title = LocationPermissionController.shared.isAuthorized
            ? "Wi-Fi Location: Authorized" : "Wi-Fi Location: Grant Access..."
    }

    @objc private func managePermission() { LocationPermissionController.shared.requestOrOpenSettings() }
    @objc private func quit() { NSApp.terminate(nil) }

    private func fail(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "S1 Wireless Lab"
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        NSApp.terminate(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let pid = WineManager.shared.runningWinePID {
            NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        preparing ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        WineManager.shared.shutdownAll()
    }
}

guard Bundle.main.bundleIdentifier == Stock.hostID,
      CommandLine.arguments.dropFirst().allSatisfy({ $0.hasPrefix("-psn_") }) else { exit(2) }
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = HostDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
