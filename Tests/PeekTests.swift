import AppKit
import XCTest

final class PeekTests: XCTestCase {
    func testDragBoundaryFollowsGlassInBothDirections() {
        let center = CGPoint(x: 1040, y: 640)
        for sign: CGFloat in [-1, 1] {
            let glass = PeekGeometry(center: center, radius: 220, velocity: CGVector(dx: 2000 * sign, dy: 0))
            XCTAssertTrue(glass.aperture.contains(CGPoint(x: 1274, y: 640)))
            XCTAssertFalse(glass.aperture.contains(CGPoint(x: 1040, y: 849)))
            XCTAssertFalse(glass.aperture.contains(CGPoint(x: 1300, y: 640)))
        }
        let diagonal = PeekGeometry(center: center, radius: 220, velocity: CGVector(dx: 900, dy: 900))
        XCTAssertTrue(diagonal.aperture.contains(CGPoint(x: 1204, y: 804)))
        XCTAssertFalse(diagonal.aperture.contains(CGPoint(x: 1204, y: 476)))
    }

    func testClearCentreAndVisibleRim() throws {
        let image = try XCTUnwrap(PeekGlass.image(radius: Portal.size))
        let mask = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue))
        // Composite over black. The centre must stay black, the rim should catch light.
        mask.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let row = try XCTUnwrap(mask.data).assumingMemoryBound(to: UInt8.self) + image.width * (image.height / 2)
        let mid = image.width / 2
        XCTAssertEqual(row[mid], 0)
        XCTAssertEqual(row[mid + 360], 0)
        XCTAssertGreaterThan(row[mid + 438], 70)
        XCTAssertEqual(row[0], 0)
    }

    @MainActor
    func testFloatingConfirmationDoesNotBlockOrAcceptStaleClicks() {
        _ = NSApplication.shared
        let prompt = FloatingAlert()
        let first = NSAlert()
        first.messageText = "First test prompt"
        let stale = first.addButton(withTitle: "OK")
        var results: [Int] = []
        prompt.show(first) { results.append($0) }
        let second = NSAlert()
        second.messageText = "Second test prompt"
        second.addButton(withTitle: "OK")
        let cancel = second.addButton(withTitle: "Cancel")
        prompt.show(second) { results.append($0) }
        stale.performClick(nil)
        XCTAssertTrue(prompt.isShowing)
        XCTAssertTrue(results.isEmpty)
        cancel.performClick(nil)
        XCTAssertEqual(results, [1])
        XCTAssertFalse(prompt.isShowing)
    }

    @MainActor
    func testPeekReopensDuringReturnAndRestoresThePicture() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        let picture = CALayer()
        picture.bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let portal = Portal(window: window, picture: picture, host: CALayer())
        let start = CGPoint(x: 360, y: 280)
        let end = CGPoint(x: 2150, y: 1100)
        portal.open(at: start)
        portal.spread { portal.closeIn(at: start) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        portal.open(at: end)
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        XCTAssertTrue(portal.contains(end))
        XCTAssertFalse(portal.contains(start))
        portal.move(to: start)
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        XCTAssertTrue(portal.contains(start))
        portal.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        XCTAssertNil(picture.mask)
        XCTAssertTrue(window.isOpaque)
        XCTAssertFalse(portal.isOpen)
    }
}
