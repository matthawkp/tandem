import XCTest

/// Sleep While Connected: what keeps the display Mac awake.
final class SleepTests: XCTestCase {
    private func held(_ type: String, by process: String = "Music", level: Int = 255, for name: String = "a reason",
                      onBehalfOf pid: Int? = nil) -> [String: Any] {
        var assertion: [String: Any] = ["AssertType": type, "AssertLevel": level, "AssertName": name, "Process Name": process]
        assertion["AssertionOnBehalfOfPID"] = pid
        return assertion
    }

    func testAnotherAppKeepsThisMacAwake() {
        for type in ["PreventUserIdleSystemSleep", "NoIdleSleepAssertion", "PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion",
                     "PreventSystemSleep", "NetworkClientActive"] {
            let keeping = SleepAssertions.keeping([7: [held(type)]], except: 1)
            XCTAssertEqual(keeping?.process, "Music", type)
            XCTAssertEqual(keeping?.reason, "a reason")
        }
        // Not what macOS's own timer wouldn't wait for either.
        for type in ["UserIsActive", "BackgroundTask", "InternalPreventDisplaySleep", "ExternalMedia"] {
            XCTAssertNil(SleepAssertions.keeping([7: [held(type)]], except: 1), type)
        }
        XCTAssertNil(SleepAssertions.keeping([7: [held("PreventUserIdleSystemSleep", level: 0)]], except: 1), "let go of")
        XCTAssertNil(SleepAssertions.keeping([:], except: 1))
        XCTAssertNil(SleepAssertions.keeping([7: [["AssertType": "PreventUserIdleSystemSleep"]]], except: 1), "no level")
    }

    func testTandemItselfDoesNot() {
        let awake = "PreventUserIdleSystemSleep"
        XCTAssertNil(SleepAssertions.keeping([42: [held(awake, by: "Tandem")]], except: 42))
        // Its sound, which macOS's sound service asks for; but not another app's.
        XCTAssertNil(SleepAssertions.keeping([7: [held(awake, by: "coreaudiod", onBehalfOf: 42)]], except: 42))
        XCTAssertEqual(SleepAssertions.keeping([7: [held(awake, by: "coreaudiod", onBehalfOf: 42), held(awake, by: "coreaudiod", onBehalfOf: 43)]],
                                               except: 42)?.process, "coreaudiod")
    }

    func testMacOSsOwnReasonsThatDoNotCount() {
        let awake = "PreventUserIdleSystemSleep"
        XCTAssertNil(SleepAssertions.keeping([7: [held(awake, by: "bluetoothd", for: "com.apple.BTStack")]], except: 1))
        XCTAssertNil(SleepAssertions.keeping([7: [held(awake, by: "powerd", for: "Powerd - Prevent sleep while display is on")]], except: 1))
        // Somebody logged in over SSH, say.
        XCTAssertEqual(SleepAssertions.keeping([7: [held(awake, by: "powerd", for: "com.apple.powermanagement.ttyassertion")]], except: 1)?.process, "powerd")
        XCTAssertEqual(SleepAssertions.keeping([7: [held(awake, by: "bluetoothd")], 9: [held(awake, by: "backupd")]], except: 1)?.process, "backupd")
    }

    func testThisMacsOwnAssertionsCanBeRead() {
        // Whatever is held on the Mac running the tests: only that macOS's list still reads as expected.
        for assertions in SleepAssertions.now().values {
            for assertion in assertions { XCTAssertNotNil(assertion["AssertType"] as? String) }
        }
        var id: IOPMAssertionID = 0
        XCTAssertEqual(IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                   "Tandem's tests" as CFString, &id), kIOReturnSuccess)
        defer { IOPMAssertionRelease(id) }
        let own = SleepAssertions.now()[Int(getpid())]
        XCTAssertEqual(SleepAssertions.keeping([1: own ?? []], except: getpid())?.reason, "Tandem's tests")
    }
}

/// A volume or mute sent from the other Mac, and the output it was meant for.
final class SoundOutputTests: XCTestCase {
    func testVolumeMeantForAnotherOutputIsLeftAlone() {
        let speakers = SoundState(output: "Internal Speakers", volume: 0.5)
        XCTAssertTrue(speakers.isMeant(for: "Internal Speakers", switchedAgo: nil))
        XCTAssertTrue(speakers.isMeant(for: "Internal Speakers", switchedAgo: 60))
        XCTAssertFalse(speakers.isMeant(for: "Headphones", switchedAgo: 60))
        XCTAssertFalse(speakers.isMeant(for: "Headphones", switchedAgo: 0.1))
        XCTAssertFalse(speakers.isMeant(for: nil, switchedAgo: nil))
    }

    func testNorJustAfterTheOutputChanged() {
        let headphones = SoundState(output: "Headphones", muted: true)
        XCTAssertFalse(headphones.isMeant(for: "Headphones", switchedAgo: 0.2))
        XCTAssertTrue(headphones.isMeant(for: "Headphones", switchedAgo: 1.5))
    }

    func testOlderVersionsDoNotSay() {
        XCTAssertTrue(SoundState(volume: 0.5).isMeant(for: "Headphones", switchedAgo: 0.1))
        XCTAssertTrue(SoundState(volume: 0.5).isMeant(for: nil, switchedAgo: nil))
    }
}
