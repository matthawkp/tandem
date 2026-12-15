import AppKit

/// Listen only for movement while input sharing is enabled. No keystrokes or positions
/// are recorded. With no tap, playback keeps its original 100 ms fallback.
final class PointerMonitor {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    var delivered: (Int64) -> Void = { _ in }
    var changed: (Bool) -> Void = { _ in }

    func setEnabled(_ enabled: Bool) {
        if !enabled { stop(); return }
        guard tap == nil else { return }
        let mask = ([CGEventType.mouseMoved] + EventTap.drags).reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        let callback: CGEventTapCallBack = { _, type, event, info in
            let monitor = Unmanaged<PointerMonitor>.fromOpaque(info!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = monitor.tap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                    monitor.changed(CGEvent.tapIsEnabled(tap: tap))
                }
            } else {
                monitor.delivered(event.getIntegerValueField(.eventSourceUserData))
            }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        tap = port
        let loopSource = CFMachPortCreateRunLoopSource(nil, port, 0)
        source = loopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), loopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        changed(CGEvent.tapIsEnabled(tap: port))
    }

    func stop() {
        guard let tap else { return }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        changed(false)
    }

    deinit { stop() }
}
