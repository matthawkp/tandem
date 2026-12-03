import AppKit
import NetFS

/// Sets up Time Machine to back up to the folder the display Mac shares (`BackupShare`).
///
/// Only an app with Full Disk Access may choose Time Machine's disk for it (`tmutil
/// setdestination`), so the choosing is left to Time Machine settings, which is also where
/// backups can be encrypted. This connects to the folder over the cable, so it's in the list
/// there, opens them, and says what to choose and what to sign in with.
///
/// Its box is shown without `runModal`, which would stop the main queue, and with it the pointer
/// on the other Mac (CursorTracker polls on the main queue), for as long as the box is open.
@available(macOS 14, *)
final class TimeMachineSetup: NSObject {
    private var working = false
    private var shown: NSAlert?
    private var answer: ((Int) -> Void)?

    func offer(_ share: BackupShare, from peer: String) {
        guard !working else { return }
        working = true
        DispatchQueue.global(qos: .userInitiated).async {
            let already = Self.backsUp(to: share)
            let connected = already || Self.connect(to: share)
            DispatchQueue.main.async {
                self.working = false
                self.explain(share, peer: peer, already: already, connected: connected)
            }
        }
    }

    private func explain(_ share: BackupShare, peer: String, already: Bool, connected: Bool) {
        let alert = NSAlert()
        let limit = BackupShare.describe(bytes: share.limit)
        if already {
            alert.messageText = "Time Machine already backs up to your \(peer)"
            alert.informativeText = "It backs up over the Thunderbolt cable while the two are connected, up to \(limit)."
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Open Time Machine Settings")
            return show(alert) { button in if button == 1 { Self.openSettings() } }
        }
        alert.messageText = "Choose “\(share.share)” in Time Machine"
        var text = "Your \(peer) is sharing a folder for backups, up to \(limit), over the Thunderbolt cable.\n\n"
            + "In Time Machine settings, click Add Backup Disk, choose “\(share.share)”, and turn on Encrypt Backup if you'd like. "
            + "If it asks you to connect, use this name and password; the password is copied, ready to paste."
        if !connected {
            text += "\n\nTandem couldn't connect to the folder just now. If it isn't in the list, unplug the cable and plug it in again, then try once more."
        }
        alert.informativeText = text
        alert.accessoryView = Self.credentials(share)
        alert.addButton(withTitle: "Open Time Machine Settings")
        alert.addButton(withTitle: "Cancel")
        show(alert) { button in
            guard button == 0 else { return }
            let board = NSPasteboard.general
            board.clearContents()
            board.setString(share.password, forType: .string)
            // Clipboard managers that know this type don't keep it.
            board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            Self.openSettings()
        }
    }

    /// Shows the alert's window as an ordinary floating panel; `then` gets the button pressed,
    /// counting from 0. Return and Esc work as in any alert.
    private func show(_ alert: NSAlert, then: @escaping (Int) -> Void) {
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
        alert.window.level = .floating
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    @objc private func pressed(_ button: NSButton) {
        let answer = self.answer
        shown?.window.orderOut(nil)
        shown = nil
        self.answer = nil
        answer?(button.tag)
    }

    /// The name and password, to read or select.
    private static func credentials(_ share: BackupShare) -> NSView {
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        let text = NSTextField(labelWithString: "Name:      \(share.user)\nPassword:  \(share.password)")
        text.font = font
        text.isSelectable = true
        text.frame = NSRect(x: 0, y: 0, width: 300, height: 36)
        return text
    }

    private static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension")!)
    }

    // MARK: Off the main thread

    /// Time Machine has this folder among its disks already. Reading its list needs no permission.
    private static func backsUp(to share: BackupShare) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        process.arguments = ["destinationinfo"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.split(separator: "\n").contains { line in
            line.hasPrefix("URL") && line.localizedCaseInsensitiveContains(share.host)
        }
    }

    /// Connects to the folder, as the Finder's Connect to Server would, without asking anything.
    /// It then shows among the disks Time Machine settings offer. True if it's connected.
    private static func connect(to share: BackupShare) -> Bool {
        guard let url = share.url else { return false }
        // kNAUIOptionKey and kNAUIOptionNoUI, which Swift can't see (they're CFSTR macros).
        let options = NSMutableDictionary(dictionary: ["UIOption": "NoUI"])
        var mountPoints: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(url as CFURL, nil, share.user as CFString, share.password as CFString,
                                       options, nil, &mountPoints)
        let points = mountPoints?.takeRetainedValue() as? [String] ?? []
        guard status == 0 || status == EEXIST else {
            log("backups: couldn't connect to \(url.absoluteString): error \(status)")
            return false
        }
        log("backups: connected to \(url.absoluteString)\(points.isEmpty ? "" : " at \(points.joined(separator: ", "))")")
        return true
    }
}
