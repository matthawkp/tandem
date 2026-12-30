import AppKit
import IOKit.pwr_mgt

/// Tells a display Mac that may sleep while this one stays on (`Wire.Kind.rest`) whether there's
/// a reason not to: someone using this Mac, or an app here keeping the screen on, as for a video
/// or a call. A real monitor can't know; the display Mac's own sleep timer only sees its own
/// keyboard and mouse. Runs only while the display Mac asks. Main thread.
final class RestMonitor {
    var onChange: ((Wire.Rest) -> Void)?

    /// Someone who touched this Mac this recently is still using it. After that the display Mac's
    /// own countdown starts, so its screen stays on for this long and that together.
    static let useLasts = 60.0
    /// Some apps let go and take hold again every few seconds.
    static let holdLasts = 15.0
    /// Often enough that the display Mac's screen comes on soon after this Mac is touched.
    private static let interval = 2.0

    private var timer: Timer?
    private var state: Wire.Rest?
    private var lastHeld: DispatchTime?

    /// Asked again while on, it says where things stand again.
    func setEnabled(_ on: Bool) {
        timer?.invalidate()
        timer = nil
        state = nil
        lastHeld = nil
        guard on else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in self?.check() }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        check()
    }

    private func check() {
        let now = DispatchTime.now()
        if Self.isDisplayHeld(Self.assertions(), except: getpid()) { lastHeld = now }
        let held = lastHeld.map { Double(now.uptimeNanoseconds - $0.uptimeNanoseconds) / 1e9 }
        let untouched = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let new = Self.state(heldAgo: held, touchedAgo: untouched)
        guard new != state else { return }
        state = new
        onChange?(new)
    }

    static func state(heldAgo: Double?, touchedAgo: Double) -> Wire.Rest {
        if touchedAgo < useLasts { return .inUse }
        if let heldAgo, heldAgo < holdLasts { return .showing }
        return .idle
    }

    private static func assertions() -> [Int: [[String: Any]]] {
        var copied: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&copied) == kIOReturnSuccess,
              let all = copied?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [:] }
        return Dictionary(uniqueKeysWithValues: all.map { ($0.key.intValue, $0.value) })
    }

    /// Whether any process but `pid` keeps the display from sleeping.
    static func isDisplayHeld(_ assertions: [Int: [[String: Any]]], except pid: pid_t) -> Bool {
        let types = [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep]
        return assertions.contains { owner, held in
            owner != Int(pid) && held.contains { assertion in
                (assertion[kIOPMAssertionTypeKey] as? String).map(types.contains) == true
                    && (assertion[kIOPMAssertionLevelKey] as? Int ?? 0) != kIOPMAssertionLevelOff
            }
        }
    }
}
