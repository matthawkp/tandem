import AppKit
import CryptoKit
import Security

/// A Tandem version: "1.8", "1.7.2", or "1.8b2" for a test build, which comes before 1.8.
struct AppVersion: Comparable, CustomStringConvertible {
    let description: String
    private let parts: [Int]
    private let beta: Int?
    var isBeta: Bool { beta != nil }

    init?(_ text: String) {
        let text = text.hasPrefix("v") ? String(text.dropFirst()) : text
        guard text.range(of: #"^[0-9]{1,4}(\.[0-9]{1,4}){1,3}(b[0-9]{1,3})?$"#, options: .regularExpression) != nil else { return nil }
        let halves = text.split(separator: "b")
        parts = halves[0].split(separator: ".").compactMap { Int($0) }
        beta = halves.count > 1 ? Int(halves[1]) : nil
        description = text
    }

    private var ordered: [Int] { parts + Array(repeating: 0, count: 4 - parts.count) + [beta ?? .max] }
    static func < (a: AppVersion, b: AppVersion) -> Bool { a.ordered.lexicographicallyPrecedes(b.ordered) }
    static func == (a: AppVersion, b: AppVersion) -> Bool { a.ordered == b.ordered }
}

/// A Tandem release on GitHub.
struct Release: Equatable {
    static let repository = "https://github.com/matthawkp/tandem"
    /// A Tandem.dmg is a few MB; anything near this isn't one.
    static let maxSize = 200 << 20

    var version: AppVersion
    var download: URL
    var size: Int
    /// As GitHub worked it out when the file was uploaded, in hex.
    var sha256: String?
    var page: URL { URL(string: "\(Self.repository)/releases/tag/v\(version)")! }

    private struct Listed: Decodable {
        struct Asset: Decodable {
            var name: String
            var browser_download_url: String
            var size: Int
            var digest: String?
        }
        var tag_name: String
        var draft: Bool
        var prerelease: Bool
        var assets: [Asset]
    }

    /// The newest release in GitHub's list that's newer than `current`. Other things are released
    /// there too (Tandem Display for iMac, "stick-1.0"). Test builds are only for those already
    /// running one.
    static func newest(in list: Data, after current: AppVersion, from place: String = "\(repository)/releases/download/") throws -> Release? {
        try JSONDecoder().decode([Listed].self, from: list).compactMap { listed -> Release? in
            guard !listed.draft, listed.tag_name.hasPrefix("v"), let version = AppVersion(listed.tag_name), version > current,
                  current.isBeta || !(listed.prerelease || version.isBeta),
                  let asset = listed.assets.first(where: { $0.name == "Tandem.dmg" }), (1...maxSize).contains(asset.size),
                  asset.browser_download_url.hasPrefix(place), let url = URL(string: asset.browser_download_url) else { return nil }
            let digest = asset.digest.flatMap { $0.hasPrefix("sha256:") ? String($0.dropFirst(7)).lowercased() : nil }
            return Release(version: version, download: url, size: asset.size, sha256: digest)
        }.max { $0.version < $1.version }
    }
}

/// Finds, checks and installs newer versions of Tandem, on this Mac only, from its releases on
/// GitHub. The one part of Tandem that goes on the internet, and only when asked: by hand, or
/// once a day after "Check for Updates Automatically" is turned on. It never installs one
/// without being told to.
///
/// The new app must be signed by the same developer as this one and notarised by Apple, which is
/// checked before anything changes. The two are then swapped in one go while this one is still
/// running, so an update that fails leaves everything as it was, and macOS's permissions carry
/// over. This version, now in a temporary folder, waits for itself to quit, opens the new one,
/// and puts itself back if that doesn't start (`finishIfAsked`). Nobody has to be at the Mac: for
/// one without a screen, quitting Tandem to update it takes its only screen away.
///
/// Main thread, but for the work.
final class Updater: NSObject {
    enum State: Equatable {
        case idle, checking, upToDate
        case available(Release)
        case downloading(Release, percent: Int)
        case installing(Release)
        case failed(String)
    }

    struct Problem: Error { var text: String }

    private(set) var state = State.idle {
        didSet { if state != oldValue { onChange?(state) } }
    }
    /// For the menu, and to say how a check or an update went.
    var onChange: ((State) -> Void)?
    /// The last check was asked for in the menu, so its answer should be shown.
    private(set) var askedByHand = false

    static var isAutomatic: Bool {
        get { UserDefaults.standard.bool(forKey: "checksForUpdates") }
        set { UserDefaults.standard.set(newValue, forKey: "checksForUpdates") }
    }

    static let current = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")

    /// Only a copy signed for giving out can be checked against, and replaced by, another. One
    /// built from source is updated by building it again.
    static let isSupported = current != nil && team != nil

    private var timer: Timer?
    private var download: URLSessionDownloadTask?
    private lazy var session = URLSession(configuration: {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 15 * 60
        configuration.httpAdditionalHeaders = ["User-Agent": "Tandem"]
        return configuration
    }(), delegate: self, delegateQueue: .main)

    // Built with UPDATE_TEST, and only then: another list to look in, whose newest version is
    // installed straight away. It's checked just the same. Tools/update-test.sh does this.
    #if UPDATE_TEST
    private static let testFeed = ProcessInfo.processInfo.environment["TANDEM_UPDATE_FEED"].flatMap(URL.init(string:))
    private static let patience = 20.0
    #else
    private static let testFeed: URL? = nil
    /// Seconds for a new version to start. Its first time, macOS looks it over.
    private static let patience = 90.0
    #endif
    private static let feed = URL(string: "https://api.github.com/repos/matthawkp/tandem/releases?per_page=30")!

    /// This Tandem has started. Tells the last version it can go, or says that the next one failed.
    func start() {
        guard Self.isSupported else { return }
        Marker.started.write(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
        if let version = Marker.putBack.read() {
            Marker.putBack.remove()
            askedByHand = true
            state = .failed("Tandem \(version) didn't start on this \(Machine.kind), so \(Self.current!) is back.")
        }
        let timer = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] _ in self?.checkIfDue() }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.checkIfDue() }
        #if UPDATE_TEST
        guard Self.testFeed != nil else { return }
        check(byHand: false)
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            if case .available = self?.state { timer.invalidate(); self?.install() }
        }
        #endif
    }

    private func checkIfDue() {
        guard Self.isAutomatic, !isBusy else { return }
        if case .available = state { return }
        let last = UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        guard abs(Date().timeIntervalSince(last)) > 24 * 60 * 60 else { return }
        check(byHand: false)
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    /// For the item that checks, then updates, and whether it can be chosen now.
    var menuTitle: (String, Bool) {
        switch state {
        case .idle, .upToDate, .failed: return ("Check for Updates…", true)
        case .checking: return ("Checking for Updates…", false)
        case .available(let release): return ("Update to \(release.version)…", true)
        case .downloading(let release, let percent): return ("Downloading \(release.version), \(percent)%", false)
        case .installing(let release): return ("Installing \(release.version)…", false)
        }
    }

    // MARK: Checking

    func check(byHand: Bool) {
        guard Self.isSupported, !isBusy, let current = Self.current else { return }
        askedByHand = byHand
        state = .checking
        UserDefaults.standard.set(Date(), forKey: "lastUpdateCheck")
        session.dataTask(with: Self.testFeed ?? Self.feed) { [weak self] data, response, error in
            guard let self else { return }
            do {
                if let error { throw error }
                if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw Problem(text: "GitHub answered \(http.statusCode)") }
                let place = Self.testFeed.map { $0.deletingLastPathComponent().absoluteString }
                let release = try place.map { try Release.newest(in: data ?? Data(), after: current, from: $0) }
                    ?? Release.newest(in: data ?? Data(), after: current)
                log("update: \(release.map { "\($0.version) is available" } ?? "\(current) is the newest")")
                self.state = release.map { .available($0) } ?? .upToDate
            } catch {
                log("update: couldn't check: \((error as? Problem)?.text ?? error.localizedDescription)")
                self.state = byHand ? .failed("Tandem couldn't look for updates. Check this \(Machine.kind)'s internet connection.") : .idle
            }
        }.resume()
    }

    // MARK: Installing

    /// Downloads and installs the version found, then opens it in place of this one.
    func install() {
        guard case .available(let release) = state else { return }
        askedByHand = true
        // Found out now, not once Tandem has gone and there's nothing to say so on.
        if let problem = Self.cannotReplace(Bundle.main.bundleURL) { return fail(problem) }
        log("update: downloading \(release.version)")
        state = .downloading(release, percent: 0)
        let task = session.downloadTask(with: release.download)
        download = task
        task.resume()
    }

    private func fail(_ text: String) {
        log("update: \(text)")
        download = nil
        state = .failed(text)
    }

    /// Why the app here can't be swapped for another, or nil.
    static func cannotReplace(_ app: URL) -> String? {
        if app.path.contains("/AppTranslocation/") { return "Move Tandem into the Applications folder first, then open it from there." }
        let files = FileManager.default
        guard files.isWritableFile(atPath: app.deletingLastPathComponent().path), files.isWritableFile(atPath: app.path) else {
            return "Tandem can't replace itself here, as another user installed it. Download it from the website instead."
        }
        return nil
    }

    /// Off the main thread: opens the disk image, checks what's in it, and swaps it in. Returns
    /// the folder this version is in afterwards.
    private static func swapIn(_ image: URL, _ release: Release) throws -> URL {
        let files = FileManager.default
        let data = try Data(contentsOf: image, options: .mappedIfSafe)
        guard data.count == release.size else { throw Problem(text: "the download is \(data.count) bytes, not \(release.size)") }
        if let expected = release.sha256 {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == expected else { throw Problem(text: "the download isn't what GitHub has") }
        }
        let app = Bundle.main.bundleURL
        // On the same disk as the app, so it can be swapped in in one go.
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        do {
            let mount = folder.appendingPathComponent("image"), new = folder.appendingPathComponent("Tandem.app")
            try files.createDirectory(at: mount, withIntermediateDirectories: false)
            try run("/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path)
            // Without what the disk image's file system may add, which would spoil the signature.
            let copied: Result<Void, Error> = Result { try run("/usr/bin/ditto", "--norsrc", "--noextattr", "--noqtn", mount.appendingPathComponent("Tandem.app").path, new.path) }
            if (try? run("/usr/bin/hdiutil", "detach", mount.path)) == nil { try? run("/usr/bin/hdiutil", "detach", "-force", mount.path) }
            try copied.get()
            // The copy, which nothing else changes after this.
            try check(new, isVersion: release.version)
            try exchange(new, app)
            return folder
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    /// The new app is Tandem, the version promised, for this macOS, from the same developer as
    /// this one, whole, and notarised.
    static func check(_ app: URL, isVersion version: AppVersion) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let found = (info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init), found == version else {
            throw Problem(text: "it isn't Tandem \(version)")
        }
        if let current, found <= current { throw Problem(text: "\(found) isn't newer than \(current)") }
        if let needs = info["LSMinimumSystemVersion"] as? String {
            let parts = needs.split(separator: ".").map { Int($0) ?? 0 } + [0, 0]
            let minimum = OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2])
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(minimum) else {
                throw Problem(text: "Tandem \(version) needs macOS \(needs) or later")
            }
        }
        guard let team, let identifier = Bundle.main.bundleIdentifier else { throw Problem(text: "this copy isn't signed") }
        try checkSignature(of: app, identifier: identifier, team: team)
    }

    static func checkSignature(of app: URL, identifier: String, team: String) throws {
        var code: SecStaticCode?, requirement: SecRequirement?
        let text = "identifier \"\(identifier)\" and \(developerID) and certificate leaf[subject.OU] = \"\(team)\" and notarized"
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
            throw Problem(text: "its signature can't be read")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate
            | kSecCSRestrictSymlinks | kSecCSRestrictSidebandData)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else { throw Problem(text: "it isn't signed and notarised as this Tandem is (\(status))") }
    }

    private static let developerID = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    /// The developer who signed this copy with Developer ID, or nil.
    private static let team: String? = {
        var code: SecCode?, still: SecStaticCode?, requirement: SecRequirement?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &still) == errSecSuccess, let still,
              SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecCodeCopySigningInformation(still, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    /// Swaps two folders on the same disk, in one step where the disk can.
    static func exchange(_ a: URL, _ b: URL) throws {
        if renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 { return }
        guard errno == ENOTSUP || errno == EINVAL else { throw Problem(text: "the app couldn't be replaced: \(String(cString: strerror(errno)))") }
        let files = FileManager.default, aside = a.deletingLastPathComponent().appendingPathComponent("aside")
        try files.moveItem(at: b, to: aside)
        do { try files.moveItem(at: a, to: b) } catch {
            try? files.moveItem(at: aside, to: b)
            throw error
        }
        try files.moveItem(at: aside, to: a)
    }

    private static func run(_ tool: String, _ arguments: String...) throws {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = pipe
        try process.run()
        let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Problem(text: "\(URL(fileURLWithPath: tool).lastPathComponent) failed: \(said.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    // MARK: From one version to the next

    /// Left for another run of Tandem, in Application Support.
    private enum Marker: String {
        /// The build that last started.
        case started = "last-started"
        /// The version that didn't, and was taken out again.
        case putBack = "update-put-back"

        private var url: URL {
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support/\(Bundle.main.bundleIdentifier ?? "Tandem")/\(rawValue)")
        }

        func read() -> String? { try? String(contentsOf: url, encoding: .utf8) }
        func remove() { try? FileManager.default.removeItem(at: url) }
        func write(_ text: String) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
    }

    private static let finish = "--finish-update"

    /// Runs this version again from where it's been moved to, to see the new one started.
    private static func handOver(_ folder: URL) throws {
        let process = Process()
        process.executableURL = folder.appendingPathComponent("Tandem.app/Contents/MacOS/Tandem")
        process.arguments = [finish, Bundle.main.bundlePath, folder.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    /// Called before anything else starts. If this is the last version, run to finish an update,
    /// does that and never returns.
    static func finishIfAsked(_ arguments: [String]) {
        guard arguments.count == 4, arguments[1] == finish else { return }
        let app = URL(fileURLWithPath: arguments[2]), folder = URL(fileURLWithPath: arguments[3])
        let old = folder.appendingPathComponent("Tandem.app")
        // Only as part of an update: from inside that folder.
        guard Bundle.main.bundleURL.resolvingSymlinksInPath() == old.resolvingSymlinksInPath() else { exit(2) }
        let running = getppid()
        func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
            let end = DispatchTime.now() + seconds
            while !done() {
                if DispatchTime.now() > end { return false }
                usleep(100_000)
            }
            return true
        }
        // Its parent is the Tandem being replaced, until that has gone.
        if running > 1 {
            for force in [SIGTERM, SIGKILL] where !wait(15, until: { getppid() != running }) { kill(running, force) }
            _ = wait(5) { getppid() != running }
        }
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let build = info?["CFBundleVersion"] as? String ?? "", version = info?["CFBundleShortVersionString"] as? String ?? "?"
        Marker.started.remove()
        open(app)
        if wait(patience, until: { Marker.started.read() == build }) {
            try? FileManager.default.removeItem(at: folder)
            exit(0)
        }
        processes(in: app).forEach { kill($0, SIGKILL) }
        guard (try? exchange(old, app)) != nil else { exit(3) }
        Marker.putBack.write(version)
        open(app)
        try? FileManager.default.removeItem(at: folder)
        exit(1)
    }

    private static func open(_ app: URL) { _ = try? run("/usr/bin/open", app.path) }

    private static func processes(in app: URL) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        let inside = app.resolvingSymlinksInPath().path + "/Contents/MacOS/"
        return pids.prefix(max(count, 0)).filter { pid in
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            return pid > 1 && pid != getpid() && proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path).hasPrefix(inside)
        }
    }
}

extension Updater: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytes: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard downloadTask === download, case .downloading(let release, _) = state else { return }
        guard written <= Int64(release.size) else { return downloadTask.cancel() }
        state = .downloading(release, percent: Int(written * 100 / Int64(release.size)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard downloadTask === download, case .downloading(let release, _) = state else { return }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 { return fail(Self.sorry) }
        // Gone once this returns, unless moved.
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-\(UUID().uuidString).dmg")
        do { try FileManager.default.moveItem(at: location, to: image) } catch { return fail(Self.sorry) }
        download = nil
        state = .installing(release)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Self.swapIn(image, release) }
            try? FileManager.default.removeItem(at: image)
            DispatchQueue.main.async { self.swapped(result, release) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, task === download else { return }
        log("update: \(error.localizedDescription)")
        fail(Self.sorry)
    }

    private static let sorry = "The update couldn't be downloaded. Try again in a while."

    private func swapped(_ result: Result<URL, Error>, _ release: Release) {
        do {
            let folder = try result.get()
            do { try Self.handOver(folder) } catch {
                try? Self.exchange(folder.appendingPathComponent("Tandem.app"), Bundle.main.bundleURL)
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            log("update: \(release.version) is in place, opening it")
            NSApp.terminate(nil)
        } catch {
            fail("Tandem \(release.version) wasn't installed: \((error as? Problem)?.text ?? error.localizedDescription).")
        }
    }
}
