import AppKit

/// A settings button in the screen's bottom-right corner, shown while peeking from this Mac's own
/// keyboard, so this Mac's settings can be reached while it's a display: otherwise they're only
/// on the waiting screen and in the other Mac's Tandem menu. It sits above the picture, which lets
/// clicks through while peeking.
final class SettingsCorner {
    var onClick: (NSView) -> Void = { _ in }
    /// The settings menu is open from it, so it stays until that closes.
    var holding = false

    private let panel: NSPanel
    private let button: NSButton
    private let target = Target()
    private static let size: CGFloat = 48
    private static let inset: CGFloat = 32

    init() {
        let frame = NSRect(x: 0, y: 0, width: Self.size, height: Self.size)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        // Above the picture, which is raised to floating while peeking.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary, .canJoinAllSpaces]

        let disc = NSView(frame: frame)
        disc.wantsLayer = true
        disc.layer?.cornerRadius = Self.size / 2
        disc.layer?.backgroundColor = NSColor(white: 0, alpha: 0.55).cgColor
        disc.layer?.borderColor = NSColor(white: 1, alpha: 0.25).cgColor
        disc.layer?.borderWidth = 1

        button = FirstClickButton(frame: frame)
        button.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Tandem Settings")?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .regular))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = NSColor(white: 1, alpha: 0.9)
        button.toolTip = "Tandem Settings"
        disc.addSubview(button)
        panel.contentView = disc

        target.clicked = { [weak self] in
            guard let self else { return }
            self.onClick(self.button)
        }
        button.target = target
        button.action = #selector(Target.click)
    }

    func show(on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main else { return }
        let frame = screen.frame
        panel.setFrameOrigin(NSPoint(x: frame.maxX - Self.size - Self.inset, y: frame.minY + Self.inset))
        panel.orderFrontRegardless()
    }

    /// Whether a point, in CoreGraphics' coordinates (from the top left of the main screen), is on
    /// the button while it shows.
    func contains(_ point: CGPoint) -> Bool {
        guard panel.isVisible, let main = NSScreen.screens.first else { return false }
        let frame = panel.frame
        return CGRect(x: frame.minX, y: main.frame.maxY - frame.maxY, width: frame.width, height: frame.height).contains(point)
    }

    func hide() {
        guard !holding else { return }
        panel.orderOut(nil)
    }

    /// The panel is never the key window, so the button takes the first click rather than
    /// leaving it to make the window key.
    private final class FirstClickButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class Target: NSObject {
        var clicked: () -> Void = {}
        @objc func click() { clicked() }
    }
}
