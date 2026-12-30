import AppKit

// No scanner, global shortcuts, screen capture, notification APIs or visible panel.
@main
enum ScanNoticeTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        let focus = app.keyWindow
        let window = ScanNotice.makeWindow()
        precondition(window.styleMask.contains(.nonactivatingPanel))
        precondition(!window.canBecomeKey && !window.canBecomeMain)
        precondition(window.ignoresMouseEvents && !window.hidesOnDeactivate && !window.isVisible)
        precondition(window.collectionBehavior.contains(.fullScreenAuxiliary))
        precondition(window.level == .floating)
        let view = window.contentView!
        view.layoutSubtreeIfNeeded()
        precondition(view.fittingSize.width <= window.frame.width && view.fittingSize.height <= window.frame.height)
        precondition(app.keyWindow === focus)
        print("PASS scan cue stays non-key, mouse-transparent and within its panel")
    }
}
