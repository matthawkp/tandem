import CoreGraphics
import Foundation

/// All state lives on the input queue. Only the extending Mac uses this path.
/// The monitor acknowledges the exact move, even if several moves used the same coordinates.
final class PointerPipeline {
    static let marker: Int64 = 0x5461_6E64
    private var serial: UInt32 = 0
    private var last: (point: CGPoint, time: UInt64)?
    private var waiting = false
    private var monitoring = false
    private var changedAt: UInt64 = 0
    var onFirstDelivery: (() -> Void)?

    /// The receiver already draws cursor messages independently of video. The fast path sends
    /// them from here without waiting for the next main-thread timer or a WindowServer read.
    private let immediate: Bool
    private var display: (bounds: CGRect, scale: CGFloat, shows: Bool)?
    private var output: CursorOutput?

    init(immediate: Bool) { self.immediate = immediate }

    func connect(_ output: CursorOutput?) {
        self.output = output
        reconfigure()
    }

    func reconfigure() {
        display = nil
        output?.resend()
        reset()
    }

    func setMonitoring(_ enabled: Bool) {
        monitoring = enabled
        reset()
    }

    func reset(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        output?.discardPending()
        last = nil
        waiting = false
        changedAt = now
    }

    /// Preserve the original short burst behaviour. Extend it only for moves still pending,
    /// with a bounded fallback if macOS loses a notification or disables the monitor.
    func position(now: UInt64) -> CGPoint? {
        guard let last, now >= last.time else { return nil }
        let limit: UInt64 = waiting ? 1_000_000_000 : 100_000_000
        return now - last.time < limit ? last.point : nil
    }

    func posted(_ point: CGPoint, now: UInt64) -> Int64 {
        serial &+= 1
        last = (point, now)
        waiting = monitoring
        changedAt = now
        if immediate, monitoring { publish(point) }
        return (Int64(serial) << 32) | Self.marker
    }

    func observed(tag: Int64, now: UInt64) {
        guard tag & 0xffff_ffff == Self.marker else {
            // A local trackpad/mouse takes precedence, including inside the old 100 ms window.
            reset(now: now)
            return
        }
        if waiting, UInt32(truncatingIfNeeded: tag >> 32) == serial {
            onFirstDelivery?()
            onFirstDelivery = nil
            waiting = false
            changedAt = now
        }
    }

    /// The main thread still owns cursor shapes, visibility and display geometry. Never let a
    /// poll started before a newer move, handoff or acknowledgement undo that change.
    func sample(_ point: CGPoint, at time: UInt64, bounds: CGRect, scale: CGFloat, shows: Bool) {
        guard time >= changedAt else { return }
        display = (bounds, scale, shows)
        if immediate, waiting, let pending = position(now: time) {
            publish(pending)
        } else {
            publish(point)
        }
    }

    private func publish(_ point: CGPoint) {
        guard let display else { return }
        let x = ((point.x - display.bounds.minX) * display.scale).rounded()
        let y = ((point.y - display.bounds.minY) * display.scale).rounded()
        guard let px = Int32(exactly: x), let py = Int32(exactly: y) else { return }
        output?.offer(CursorPosition(x: px, y: py, visible: display.shows && display.bounds.contains(point)))
    }
}

/// Only one position in transit and one waiting. A button, key or drag event never goes
/// through this mailbox. The completion comes back on the same serial queue as offer().
final class CursorOutput {
    typealias Send = (CursorPosition, @escaping () -> Void) -> Void
    private let send: Send
    private var sending = false
    private var pending: CursorPosition?
    private var last: CursorPosition?

    init(send: @escaping Send) { self.send = send }

    func offer(_ position: CursorPosition) {
        if sending { pending = position; return }
        guard position != last, position.visible || last?.visible != false else { return }
        sending = true
        last = position
        send(position) { [weak self] in
            guard let self else { return }
            self.sending = false
            if let next = self.pending {
                self.pending = nil
                self.offer(next)
            }
        }
    }

    func discardPending() { pending = nil }
    func resend() { last = nil }
}
