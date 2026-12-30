import XCTest

final class UpdaterTests: XCTestCase {
    func testVersionsInOrder() throws {
        let order = ["1.7", "1.7.2", "1.8b1", "1.8b2", "1.8b10", "1.8", "1.8.1", "1.10", "2.0"].map { AppVersion($0)! }
        XCTAssertEqual(order, order.shuffled().sorted())
        XCTAssertEqual(AppVersion("v1.8"), AppVersion("1.8.0"))
        XCTAssertFalse(AppVersion("1.8")! < AppVersion("1.8.0")!)
        for bad in ["", "1", "v", "stick-1.0", "1.8-beta", "1.8b", "1..8", "1.8\n", "1.2.3.4.5", "99999.1", "1.8/../x"] {
            XCTAssertNil(AppVersion(bad), bad)
        }
    }

    private func feed(_ entries: [(tag: String, draft: Bool, pre: Bool, name: String, url: String?)]) throws -> Data {
        try JSONSerialization.data(withJSONObject: entries.map { e -> [String: Any] in
            ["tag_name": e.tag, "draft": e.draft, "prerelease": e.pre, "assets": [[
                "name": e.name, "size": 1000, "digest": "sha256:ABC",
                "browser_download_url": e.url ?? "https://github.com/matthawkp/tandem/releases/download/\(e.tag)/\(e.name)"] as [String: Any]]]
        })
    }

    func testPicksTheNewestTandem() throws {
        let list = try feed([
            ("stick-9.0", false, false, "Tandem.dmg", nil), ("v1.8", false, false, "Tandem.dmg", nil), ("v1.9.1", false, false, "Tandem.dmg", nil),
            ("v1.9", false, false, "Tandem.dmg", nil), ("v3.0", true, false, "Tandem.dmg", nil), ("v2.0b1", false, true, "Tandem.dmg", nil),
            ("v4.0", false, false, "Other.dmg", nil), ("v5.0", false, false, "Tandem.dmg", "https://example.com/Tandem.dmg"),
            ("v6.0", false, false, "Tandem.dmg", "http://github.com/matthawkp/tandem/releases/download/v6.0/Tandem.dmg"),
        ])
        let found = try XCTUnwrap(Release.newest(in: list, after: AppVersion("1.8")!))
        XCTAssertEqual(found.version, AppVersion("1.9.1"))
        XCTAssertEqual(found.sha256, "abc")
        XCTAssertEqual(found.page.absoluteString, "https://github.com/matthawkp/tandem/releases/tag/v1.9.1")
        XCTAssertNil(try Release.newest(in: list, after: AppVersion("1.9.1")!))
        // Test builds only for those running one, who are also offered the finished version.
        XCTAssertEqual(try Release.newest(in: list, after: AppVersion("1.9b1")!)?.version, AppVersion("2.0b1"))
        XCTAssertEqual(try Release.newest(in: feed([("v1.8", false, false, "Tandem.dmg", nil)]), after: AppVersion("1.8b1")!)?.version, AppVersion("1.8"))
        XCTAssertThrowsError(try Release.newest(in: Data("{\"message\":\"rate limit\"}".utf8), after: AppVersion("1.8")!))
    }

    func testSwapsTwoFolders() throws {
        let files = FileManager.default, folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        let a = folder.appendingPathComponent("a"), b = folder.appendingPathComponent("b")
        for (url, text) in [(a, "new"), (b, "old")] {
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url.appendingPathComponent("is"))
        }
        try Updater.exchange(a, b)
        XCTAssertEqual(try String(contentsOf: b.appendingPathComponent("is"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: a.appendingPathComponent("is"), encoding: .utf8), "old")
        XCTAssertThrowsError(try Updater.exchange(a, folder.appendingPathComponent("gone")))
        XCTAssertEqual(try String(contentsOf: a.appendingPathComponent("is"), encoding: .utf8), "old")
    }

    func testUnsignedCopyIsLeftAlone() {
        XCTAssertFalse(Updater.isSupported)
        XCTAssertNotNil(Updater.cannotReplace(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/1/d/Tandem.app")))
        XCTAssertNotNil(Updater.cannotReplace(URL(fileURLWithPath: "/System/Applications/Calculator.app")))
    }
}

final class RestTests: XCTestCase {
    func testWhenTheDisplayMayRest() {
        XCTAssertEqual(RestMonitor.state(heldAgo: nil, touchedAgo: 5), .inUse)
        XCTAssertEqual(RestMonitor.state(heldAgo: 0, touchedAgo: 5), .inUse)
        XCTAssertEqual(RestMonitor.state(heldAgo: 0, touchedAgo: 600), .showing)
        XCTAssertEqual(RestMonitor.state(heldAgo: 10, touchedAgo: 600), .showing)
        XCTAssertEqual(RestMonitor.state(heldAgo: 20, touchedAgo: 600), .idle)
        XCTAssertEqual(RestMonitor.state(heldAgo: nil, touchedAgo: 600), .idle)
    }

    func testOnlyAnotherAppsDisplayAssertionCounts() {
        func held(_ type: String, _ level: Int = 255) -> [[String: Any]] { [["AssertType": type, "AssertLevel": level]] }
        XCTAssertTrue(RestMonitor.isDisplayHeld([7: held("PreventUserIdleDisplaySleep")], except: 1))
        XCTAssertTrue(RestMonitor.isDisplayHeld([7: held("NoDisplaySleepAssertion")], except: 1))
        XCTAssertFalse(RestMonitor.isDisplayHeld([1: held("PreventUserIdleDisplaySleep")], except: 1))
        XCTAssertFalse(RestMonitor.isDisplayHeld([7: held("PreventUserIdleDisplaySleep", 0)], except: 1))
        XCTAssertFalse(RestMonitor.isDisplayHeld([7: held("PreventUserIdleSystemSleep"), 8: held("UserIsActive")], except: 1))
        XCTAssertFalse(RestMonitor.isDisplayHeld([:], except: 1))
    }
}
