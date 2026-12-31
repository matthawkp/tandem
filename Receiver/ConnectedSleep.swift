import AppKit

/// Sleep While Connected: once this screen has gone off with the other Mac's, puts this whole Mac
/// to sleep. When that is, is up to the other Mac, whose own setting for turning its display off
/// decides, as for any monitor; this Mac's sleep settings have no part in it.
///
/// Not at once: asleep, this Mac drops off the cable, and only its own keyboard, mouse or power
/// button wakes it. For a little while, then, touching either Mac brings the picture straight back.
/// Main thread.
final class ConnectedSleep {
    /// How long this screen has been off, and this Mac untouched, in seconds.
    static let grace = 45.0
    private static let interval = 5.0

    /// The other Mac's screens are off, or it's asleep, and this Mac may sleep as well.
    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            timer?.invalidate()
            timer = nil
            offSince = nil
            waitingFor = nil
            guard isOn else { return }
            let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in self?.check() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
    /// Something Tandem is doing that sleep would interrupt, or nil.
    var busyWith: () -> String? = { nil }

    private var timer: Timer?
    /// In time awake, so each time this Mac wakes counts afresh.
    private var offSince: DispatchTime?
    private var waitingFor: String?

    private func check() {
        guard MonitorMode.screenIsAsleep else {
            offSince = nil
            return
        }
        let now = DispatchTime.now()
        let off = offSince.map { Double(now.uptimeNanoseconds - $0.uptimeNanoseconds) / 1e9 } ?? 0
        if offSince == nil { offSince = now }
        let untouched = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard min(off, untouched) >= Self.grace else { return }
        let app = SleepAssertions.keeping(SleepAssertions.now(), except: getpid())
        if let reason = busyWith() ?? app?.process {
            // Once for each: some apps ask again every few seconds.
            if reason != waitingFor { log("staying awake with the screen off: \(reason)\(reason == app?.process ? " asked for it, “\(app!.reason)”" : "")") }
            waitingFor = reason
            return
        }
        waitingFor = nil
        // From the start again if it doesn't sleep, and once it wakes.
        offSince = nil
        log("sleeping, as the screen has been off for \(Int(off)) s")
        MonitorMode.sleepNow()
    }
}
