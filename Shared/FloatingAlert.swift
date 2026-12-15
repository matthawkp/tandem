import AppKit

/// Keep the main queue running while a decision is pending. In particular, the sender's
/// cursor tracker needs it even while the user is reading a confirmation.
final class FloatingAlert: NSObject, NSWindowDelegate {
    private var shown: NSAlert?
    var isShowing: Bool { shown != nil }
    private var answer: ((Int) -> Void)?

    /// Shows the alert's window as an ordinary floating panel; `then` gets the button pressed,
    /// counting from 0. Return and Esc work as in any alert.
    func show(_ alert: NSAlert, then: @escaping (Int) -> Void) {
        shown?.window.delegate = nil
        shown?.window.orderOut(nil)
        alert.layout()
        for (index, button) in alert.buttons.enumerated() {
            button.tag = index
            button.target = self
            button.action = #selector(pressed(_:))
        }
        shown = alert
        answer = then
        NSApp.activate(ignoringOtherApps: true)
        alert.window.delegate = self
        alert.window.level = .floating
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    @objc private func pressed(_ button: NSButton) {
        guard shown?.buttons.contains(where: { $0 === button }) == true else { return }
        finish(button.tag)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === shown?.window else { return }
        finish(-1)
    }

    private func finish(_ index: Int) {
        let answer = self.answer
        shown?.window.delegate = nil
        shown?.window.orderOut(nil)
        shown = nil
        self.answer = nil
        answer?(index)
    }
}
