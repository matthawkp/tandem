import XCTest
import CoreGraphics

final class PointerTests: XCTestCase {
    private let point = CGPoint(x: 1806, y: 885)
    private let old = CGPoint(x: 2004, y: 907)
    private let screen = CGRect(x: 1512, y: -458, width: 2560, height: 1440)

    func testRecordedPausesKeepNewestMoveForFollowingMovementClickOrDrag() {
        // Nine readbacks while movements were still pending, December 2026 probe.
        for ms in [113, 144, 200, 176, 208, 168, 185, 168, 240] {
            let pipeline = PointerPipeline(immediate: false)
            pipeline.setMonitoring(true)
            let first = pipeline.posted(old, now: 0)
            let latest = pipeline.posted(point, now: 1)
            pipeline.observed(tag: first, now: 10)
            let now = UInt64(ms) * 1_000_000
            XCTAssertEqual(pipeline.position(now: now), point)
            pipeline.observed(tag: latest, now: now + 1)
            XCTAssertNil(pipeline.position(now: now + 2))
        }
    }

    func testRepeatedPositionDoesNotAcknowledgeLaterMove() {
        let pipeline = PointerPipeline(immediate: true)
        pipeline.setMonitoring(true)
        let first = pipeline.posted(point, now: 0)
        _ = pipeline.posted(point, now: 5)
        pipeline.observed(tag: first, now: 10)
        XCTAssertEqual(pipeline.position(now: 409_000_000), point)
        XCTAssertNil(pipeline.position(now: 1_100_000_000))
    }

    func testLocalMotionPeekReleaseAndDisplayChangeClearPrediction() {
        let pipeline = PointerPipeline(immediate: true)
        pipeline.setMonitoring(true)
        let tag = pipeline.posted(point, now: 100)
        pipeline.observed(tag: 0, now: 110)
        pipeline.observed(tag: tag, now: 120)
        XCTAssertNil(pipeline.position(now: 130))
        _ = pipeline.posted(point, now: 140)
        pipeline.reset(now: 150)
        XCTAssertNil(pipeline.position(now: 160))
        _ = pipeline.posted(point, now: 180)
        pipeline.reconfigure()
        XCTAssertNil(pipeline.position(now: 190))
    }

    func testFallbackAndNormalBurst() {
        let pipeline = PointerPipeline(immediate: true)
        _ = pipeline.posted(point, now: 1)
        XCTAssertEqual(pipeline.position(now: 90_000_000), point)
        XCTAssertNil(pipeline.position(now: 110_000_000))
        pipeline.setMonitoring(true)
        let tag = pipeline.posted(point, now: 1)
        pipeline.observed(tag: tag, now: 4)
        XCTAssertEqual(pipeline.position(now: 90_000_000), point)
        XCTAssertNil(pipeline.position(now: 110_000_000))
    }

    func testImmediateDrawingAndDelayedWindowServer() {
        for immediate in [false, true] {
            let pipeline = PointerPipeline(immediate: immediate)
            var sent = [CursorPosition]()
            pipeline.connect(CursorOutput { position, done in sent.append(position); done() })
            pipeline.setMonitoring(true)
            pipeline.reset(now: 0)
            pipeline.sample(old, at: 1, bounds: screen, scale: 2, shows: true)
            let tag = pipeline.posted(point, now: 2)
            XCTAssertEqual(sent.count, immediate ? 2 : 1)
            pipeline.sample(old, at: 240_000_000, bounds: screen, scale: 2, shows: true)
            pipeline.observed(tag: tag, now: 409_000_000)
            pipeline.sample(old, at: 408_000_000, bounds: screen, scale: 2, shows: true)
            pipeline.sample(point, at: 410_000_000, bounds: screen, scale: 2, shows: true)
            XCTAssertEqual(sent, [CursorPosition(x: 984, y: 2730, visible: true),
                                  CursorPosition(x: 588, y: 2686, visible: true)])
            _ = pipeline.posted(.zero, now: 420_000_000)
            if immediate { XCTAssertFalse(sent.last!.visible) }
        }
    }

    func testHandoffDropsUnsentRemotePosition() {
        let pipeline = PointerPipeline(immediate: true)
        var sent = [CursorPosition]()
        var finish: (() -> Void)?
        pipeline.connect(CursorOutput { position, done in sent.append(position); finish = done })
        pipeline.setMonitoring(true)
        pipeline.reset(now: 0)
        pipeline.sample(old, at: 1, bounds: screen, scale: 2, shows: true)
        _ = pipeline.posted(point, now: 10)
        pipeline.observed(tag: 0, now: 20)
        finish?()
        XCTAssertEqual(sent.count, 1)
        pipeline.sample(.zero, at: 30, bounds: screen, scale: 2, shows: true)
        XCTAssertFalse(sent.last!.visible)
    }

    func testSlowTransportKeepsOnlyLatestPosition() {
        var finish: (() -> Void)?
        var sent = [Int32]()
        let output = CursorOutput { position, done in sent.append(position.x); finish = done }
        for x in 1...185 { output.offer(CursorPosition(x: Int32(x), y: 12, visible: true)) }
        XCTAssertEqual(sent, [1])
        finish?()
        XCTAssertEqual(sent, [1, 185])
        finish?()
        output.offer(CursorPosition(x: 185, y: 12, visible: true))
        XCTAssertEqual(sent, [1, 185])
    }
}
