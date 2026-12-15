import AppKit

/// A clear view of this Mac's desktop through the other Mac's picture.
final class Portal {
    private let window: NSWindow
    /// The picture, which the hole is cut from.
    private let picture: CALayer
    private let hole = CAShapeLayer()
    /// Everything drawn around the hole, built once at full size and then moved and scaled.
    private let bubble = CALayer()
    private var aperture: CGPath?
    private var reducedMotion = false
    private(set) var isOpen = false
    private var target = CGPoint.zero
    private var center = CGPoint.zero
    private var velocity = CGVector.zero
    private var radius: CGFloat = 0
    private var radiusVelocity: CGFloat = 0
    private var timer: Timer?
    private var lastTick: CFTimeInterval = 0
    /// Spreading to fill the screen, then calling this.
    private var spreadDone: (() -> Void)?
    /// Closing in from the whole screen, more slowly, like an iris.
    private var closingIn = false

    /// Big enough to uncover the whole picture from anywhere on it.
    private var fullRadius: CGFloat { hypot(picture.bounds.width, picture.bounds.height) * 1.05 }

    static let size: CGFloat = 220

    /// The bubble is drawn in `host`, which should sit over the picture with the same bounds.
    init(window: NSWindow, picture: CALayer, host: CALayer) {
        self.window = window
        self.picture = picture
        hole.fillRule = .evenOdd
        hole.fillColor = NSColor.black.cgColor
        let diameter = 2 * (Portal.size + PeekGlass.margin)
        bubble.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        bubble.contentsScale = 2
        bubble.contents = PeekGlass.image(radius: Portal.size)
        bubble.isHidden = true
        host.insertSublayer(bubble, at: 0)
    }

    func open(at point: CGPoint) {
        guard !isOpen else { return move(to: point) }
        target = point
        isOpen = true
        reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if closingIn {
            // A fresh hold during the return iris should open at the new pointer.
            closingIn = false
            radius = 0
        }
        if radius < 1 {
            center = point
            velocity = .zero
            radiusVelocity = 0
        }
        // The window has to let the desktop show through while the hole is there.
        window.isOpaque = false
        window.backgroundColor = .clear
        picture.mask = hole
        if reducedMotion {
            radius = Portal.size
            center = point
            velocity = .zero
            radiusVelocity = 0
            stopTimer()
            draw()
        } else {
            run()
        }
    }

    /// Whether a point is inside the bubble as it's drawn now.
    func contains(_ point: CGPoint) -> Bool {
        isOpen && aperture?.contains(point) == true
    }

    func move(to point: CGPoint) {
        guard isOpen, spreadDone == nil, point != target else { return }
        target = point
        if reducedMotion {
            center = point
            draw()
        } else {
            run()
        }
    }

    /// Spreads out to uncover the whole screen, then calls `done`.
    func spread(_ done: @escaping () -> Void) {
        guard isOpen else { return done() }
        target = center
        velocity = .zero
        if reducedMotion {
            radius = fullRadius
            draw()
            done()
            return
        }
        spreadDone = done
        run()
    }

    /// The picture closes back in over the desktop, around `point`.
    func closeIn(at point: CGPoint) {
        if reducedMotion { return reset() }
        center = point
        target = point
        velocity = .zero
        radius = fullRadius
        radiusVelocity = 0
        isOpen = false
        closingIn = true
        window.isOpaque = false
        window.backgroundColor = .clear
        picture.mask = hole
        bubble.isHidden = false
        draw()
        run()
    }

    /// Back to a plain picture straight away.
    func reset() {
        isOpen = false
        spreadDone = nil
        finishClosing()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        if reducedMotion { return finishClosing() }
        run()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func run() {
        guard timer == nil else { return }
        lastTick = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(now - lastTick, 1.0 / 30))
        lastTick = now

        // The centre trails the pointer on a slightly bouncy spring.
        let stiffness: CGFloat = 310, damping = 2 * sqrt(stiffness) * 0.78
        velocity.dx += (stiffness * (target.x - center.x) - damping * velocity.dx) * dt
        velocity.dy += (stiffness * (target.y - center.y) - damping * velocity.dy) * dt
        center.x += velocity.dx * dt
        center.y += velocity.dy * dt

        // The size opens with a little spring, and closes briskly; spreading and closing in are smooth.
        let spreading = spreadDone != nil
        let goal: CGFloat = spreading ? fullRadius : isOpen ? Portal.size : 0
        let k: CGFloat = spreading ? 90 : closingIn ? 110 : isOpen ? 360 : 420
        let ratio: CGFloat = spreading || closingIn ? 1 : isOpen ? 0.66 : 1
        radiusVelocity += (k * (goal - radius) - 2 * sqrt(k) * ratio * radiusVelocity) * dt
        radius = max(0, radius + radiusVelocity * dt)

        if !isOpen && radius < 1 {
            finishClosing()
            return
        }
        if spreading && radius >= fullRadius * 0.97, let done = spreadDone {
            spreadDone = nil
            stopTimer()
            radius = fullRadius
            draw()
            done()
            return
        }
        // Leave the mask in place without rebuilding a full-screen path at rest.
        if isOpen && !spreading && abs(radius - goal) < 0.1 && abs(radiusVelocity) < 1 &&
            hypot(center.x - target.x, center.y - target.y) < 0.1 && hypot(velocity.dx, velocity.dy) < 1 {
            center = target
            radius = goal
            velocity = .zero
            radiusVelocity = 0
            stopTimer()
        }
        draw()
    }

    private func draw() {
        let geometry = PeekGeometry(center: center, radius: radius, velocity: velocity)
        aperture = geometry.aperture
        let path = CGMutablePath()
        path.addRect(picture.bounds)
        path.addPath(geometry.aperture)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hole.frame = picture.bounds
        hole.path = path
        bubble.isHidden = radius < 1
        bubble.position = center
        let scale = radius / Portal.size
        bubble.setAffineTransform(geometry.transform.scaledBy(x: scale, y: scale))
        // Fades as it grows past its usual size, so spreading reads as the picture dissolving away.
        let beyond = max(0, radius - Portal.size) / (Portal.size * 1.5)
        bubble.opacity = Float(min(1, radius / 30) * max(0, 1 - beyond))
        CATransaction.commit()
    }

    private func finishClosing() {
        stopTimer()
        aperture = nil
        closingIn = false
        radius = 0
        radiusVelocity = 0
        picture.mask = nil
        hole.path = nil
        bubble.isHidden = true
        window.isOpaque = true
        window.backgroundColor = .black
    }
}
