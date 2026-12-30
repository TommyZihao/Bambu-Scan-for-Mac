import AppKit
import SwiftUI

/// A passive cue over the scan window. No global hotkey, synthesized input,
/// notification permission or action on the scanner. Never takes key focus.
@MainActor
final class ScanNotice {
    private var panel: NSPanel?
    private var last: (start: String, count: Int)?
    private var deadline: Timer?

    func update(_ sync: ScreenSync?, start: String?) {
        guard let sync, let start else {
            hide()
            if start != last?.start { last = nil }
            return
        }
        guard !NSApp.isActive, !NSApp.isHidden, let screen = NSScreen.main else { hide(); return }
        if let last, last.start == start, sync.requests <= last.count { return }
        last = (start, sync.requests)
        let window = panel ?? Self.makeWindow()
        panel = window
        let bounds = screen.visibleFrame
        window.setFrameTopLeftPoint(NSPoint(x: bounds.midX - window.frame.width / 2, y: bounds.maxY - 24))
        window.orderFrontRegardless()
        deadline?.invalidate()
        deadline = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    private func hide() {
        deadline?.invalidate()
        deadline = nil
        panel?.orderOut(nil)
    }

    static func makeWindow() -> NSPanel {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 452, height: 82),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.title).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 5) {
                Text("Mac 仍在采集，S1 又发来「开始」").font(.headline)
                Text("如需暂停，请在电脑上点一次「暂停扫描」，等待确认。")
                    .font(.callout).foregroundStyle(.white.opacity(0.88))
            }
        }
        .foregroundStyle(.white)
        .frame(width:452, height:82)
        .background(Color(white:0.12), in: RoundedRectangle(cornerRadius:16)))
        return window
    }
}
