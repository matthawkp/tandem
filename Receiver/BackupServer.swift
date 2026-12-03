import Foundation
import Security
import SystemConfiguration
import dnssd

/// Time Machine backups of the other Mac, kept on this one and sent over the cable. A folder is
/// shared over SMB for Time Machine (`BackupScripts`), and a host name that only the Thunderbolt
/// link answers to (`BridgeHostName`) keeps the backups off Wi-Fi.
///
/// Main thread, except where it says.
final class BackupServer {
    /// The folder is shared and File Sharing is on, as last found out (`refresh`).
    private(set) var isSharing = false
    /// macOS is asking for the password, or the scripts are running.
    private(set) var busy = false
    /// The folder is shared, but File Sharing wouldn't come on, so it's for someone to turn on in
    /// System Settings.
    private(set) var needsFileSharing = false
    let hostName = BridgeHostName()

    /// The size limit, in GB.
    var limit: Int {
        get {
            if let chosen = UserDefaults.standard.object(forKey: "backupLimitGB") as? Int { return chosen }
            let disk = Self.disk()
            return BackupScripts.defaultLimit(diskBytes: disk.size, freeBytes: disk.free) ?? 0
        }
        set { UserDefaults.standard.set(newValue, forKey: "backupLimitGB") }
    }

    var limitChoices: [Int] { BackupScripts.limitChoices(diskBytes: Self.disk().size) }

    /// Sharing backups is what turned File Sharing on, so stopping turns it off again.
    private var turnedOnFileSharing: Bool {
        get { UserDefaults.standard.bool(forKey: "backupsTurnedOnFileSharing") }
        set { UserDefaults.standard.set(newValue, forKey: "backupsTurnedOnFileSharing") }
    }

    /// Finds out again, and calls `changed` if it's different now.
    func refresh(changed: @escaping () -> Void = {}) {
        DispatchQueue.global(qos: .utility).async {
            let now = Self.readIsSharing()
            DispatchQueue.main.async { if self.found(now) { changed() } }
        }
    }

    /// Shares the folder, asking for an administrator's password on this Mac. `done` says whether
    /// it's shared now.
    func turnOn(done: @escaping (Bool) -> Void) {
        guard !busy else { return }
        let gb = limit
        guard gb > 0 else {
            log("backups: this disk is too small to share")
            return done(false)
        }
        // Kept as it is now, rather than following the free space.
        limit = gb
        busy = true
        let limit = Int64(gb) * BackupScripts.gigabyte
        let prompt = "Tandem wants to share a folder on this \(Machine.kind) for Time Machine backups."
        DispatchQueue.global(qos: .userInitiated).async {
            let fileSharingWasOn = Self.fileSharingIsOn()
            var ran = false
            if let password = Self.password() {
                ran = Self.runAsAdministrator(BackupScripts.setUp(password: password, limit: limit), prompt: prompt)
            }
            let now = Self.readIsSharing()
            let fileSharingOff = ran && Self.shareIsOn() && !Self.fileSharingIsOn()
            DispatchQueue.main.async {
                self.busy = false
                if ran && !fileSharingWasOn { self.turnedOnFileSharing = true }
                self.needsFileSharing = fileSharingOff
                _ = self.found(now)
                log("backups: \(now ? "sharing \(BackupScripts.folder), up to \(self.limit) GB" : fileSharingOff ? "shared, but File Sharing is off" : "not shared")")
                done(now)
            }
        }
    }

    func turnOff(done: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        let fileSharingOff = turnedOnFileSharing
        let prompt = "Tandem wants to stop sharing the folder for Time Machine backups."
        DispatchQueue.global(qos: .userInitiated).async {
            let ran = Self.runAsAdministrator(BackupScripts.tearDown(fileSharingOff: fileSharingOff), prompt: prompt)
            let now = Self.readIsSharing()
            DispatchQueue.main.async {
                self.busy = false
                if ran && fileSharingOff { self.turnedOnFileSharing = false }
                _ = self.found(now)
                log("backups: \(now ? "still shared" : "stopped sharing")")
                done()
            }
        }
    }

    /// A new limit. While the folder is shared that needs the password again, as the limit is kept
    /// in the folder, which only the backup account can change.
    func setLimit(_ gb: Int, done: @escaping () -> Void) {
        guard !busy, gb != limit else { return }
        guard isSharing else {
            limit = gb
            return done()
        }
        busy = true
        let prompt = "Tandem wants to change how much space Time Machine backups can take."
        DispatchQueue.global(qos: .userInitiated).async {
            let ran = Self.runAsAdministrator(BackupScripts.setLimit(Int64(gb) * BackupScripts.gigabyte), prompt: prompt)
            DispatchQueue.main.async {
                self.busy = false
                if ran {
                    self.limit = gb
                    log("backups: limit now \(gb) GB")
                }
                done()
            }
        }
    }

    /// What the other Mac needs to back up here, while the folder is shared.
    func share() -> BackupShare? {
        guard isSharing, let password = Self.password() else { return nil }
        return BackupShare(host: hostName.name, share: BackupScripts.shareName, user: BackupScripts.account,
                           password: password, limit: Int64(limit) * BackupScripts.gigabyte)
    }

    /// True if it changed.
    private func found(_ sharing: Bool) -> Bool {
        if sharing { needsFileSharing = false }
        hostName.isOn = sharing
        guard sharing != isSharing else { return false }
        isSharing = sharing
        return true
    }

    // MARK: Off the main thread

    private static func readIsSharing() -> Bool {
        shareIsOn() && fileSharingIsOn()
    }

    private static func shareIsOn() -> Bool {
        let share = run("/usr/bin/dscl", [".", "-read", "/SharePoints/\(BackupScripts.shareName)", "timeMachineBackup"])
        return share.status == 0 && share.output.contains(": 1")
    }

    private static func fileSharingIsOn() -> Bool {
        run("/bin/launchctl", ["print", "system/com.apple.smbd"]).status == 0
    }

    private static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "") }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    /// Runs a script as root, once someone has typed an administrator's password into the dialog
    /// macOS shows here. The script goes in a file only this user can read, as it holds the
    /// account's password, rather than in the command line, which anyone on this Mac can see.
    private static func runAsAdministrator(_ script: String, prompt: String) -> Bool {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-backups-\(UUID().uuidString).sh")
        guard FileManager.default.createFile(atPath: file.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o600])
        else {
            log("backups: couldn't write the script")
            return false
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let source = "do shell script \"/bin/sh \" & quoted form of \"\(file.path)\" with prompt \"\(prompt)\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        guard (try? process.run()) != nil else { return false }
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let complained = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let ok = process.terminationStatus == 0
        log("backups: \(ok ? said : complained)".trimmingCharacters(in: .whitespacesAndNewlines))
        return ok
    }

    /// The backup account's password, kept in this user's keychain: made the first time, then the
    /// same one every time the folder is shared again, so a Mac already backing up carries on.
    private static func password() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Tandem Backups",
            kSecAttrAccount as String: BackupScripts.account,
        ]
        var found: AnyObject?
        var lookup = query
        lookup[kSecReturnData as String] = true
        if SecItemCopyMatching(lookup as CFDictionary, &found) == errSecSuccess,
           let data = found as? Data, let password = String(data: data, encoding: .utf8), BackupScripts.isSafe(password) {
            return password
        }
        let password = BackupScripts.newPassword()
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrLabel as String] = "Tandem Backups (\(BackupScripts.account))"
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            log("backups: couldn't keep the password in the keychain (\(status))")
            return nil
        }
        return password
    }

    /// The size of the disk the folder is on, and how much of it is free.
    private static func disk() -> (size: Int64, free: Int64) {
        let values = try? URL(fileURLWithPath: "/Users/Shared")
            .resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return (Int64(values?.volumeTotalCapacity ?? 0), values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

/// Answers to "<this Mac>-Tandem.local" over the Thunderbolt Bridge only, with this Mac's IPv6
/// link-local address there. Neither of the obvious names would keep backups on the cable: the
/// Mac's own .local name answers on every network, Wi-Fi too, and its IPv4 address on the cable
/// (169.254.x.x) is no use from the other Mac, which routes 169.254/16 to its Wi-Fi first.
///
/// Registered with mDNSResponder while backups are shared, and again whenever the addresses
/// change. Main thread.
final class BridgeHostName {
    let name: String
    var isOn = false {
        didSet { if isOn != oldValue { update() } }
    }

    private struct Address: Equatable {
        var interface: UInt32
        var bytes: [UInt8]
    }

    private var connection: DNSServiceRef?
    private var registered: [Address] = []
    private var timer: Timer?

    init() {
        let local = SCDynamicStoreCopyLocalHostName(nil) as String? ?? "Mac"
        name = "\(local)-Tandem.local"
    }

    /// Checks the addresses, and registers the name again if they've changed. Cheap, so called
    /// whenever a Mac connects, and every half a minute in case the cable moved.
    func update() {
        let wanted = isOn ? Self.bridgeAddresses() : []
        if isOn, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.update() }
        } else if !isOn {
            timer?.invalidate()
            timer = nil
        }
        guard wanted != registered || (connection == nil && !wanted.isEmpty) else { return }
        if let connection { DNSServiceRefDeallocate(connection) }
        connection = nil
        registered = []
        guard !wanted.isEmpty else { return }

        var ref: DNSServiceRef?
        guard DNSServiceCreateConnection(&ref) == kDNSServiceErr_NoError, let ref else {
            return log("backups: couldn't reach mDNSResponder")
        }
        DNSServiceSetDispatchQueue(ref, .main)
        for address in wanted {
            var record: DNSRecordRef?
            let error = address.bytes.withUnsafeBytes { raw in
                DNSServiceRegisterRecord(ref, &record, DNSServiceFlags(kDNSServiceFlagsUnique), address.interface, name + ".",
                                         UInt16(kDNSServiceType_AAAA), UInt16(kDNSServiceClass_IN), UInt16(raw.count), raw.baseAddress,
                                         120, { _, _, _, error, _ in
                    if error != kDNSServiceErr_NoError { log("backups: the cable's host name was turned down (\(error))") }
                }, nil)
            }
            if error != kDNSServiceErr_NoError { log("backups: couldn't register the cable's host name (\(error))") }
        }
        connection = ref
        registered = wanted
        log("backups: \(name) answers on interface \(wanted.map { String($0.interface) }.joined(separator: ", "))")
    }

    /// Each Thunderbolt Bridge's IPv6 link-local address, one per interface.
    private static func bridgeAddresses() -> [Address] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var found: [Address] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = String(cString: entry.pointee.ifa_name)
            guard Wire.isThunderbolt(interfaceNamed: interface), let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET6) else { continue }
            var bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                withUnsafeBytes(of: sin6.pointee.sin6_addr) { Array($0) }
            }
            guard bytes.count == 16, bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 else { continue }
            // The kernel keeps the interface's index in the second group of a link-local address.
            bytes[2] = 0
            bytes[3] = 0
            let index = if_nametoindex(interface)
            guard index != 0, !found.contains(where: { $0.interface == index }) else { continue }
            found.append(Address(interface: index, bytes: bytes))
        }
        return found
    }
}
