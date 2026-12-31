import Foundation
import IOKit.pwr_mgt

/// What the apps on this Mac have asked macOS to keep it awake for (as `pmset -g assertions`
/// lists). macOS's own sleep timer waits for these, but being told to sleep doesn't, so
/// `ConnectedSleep` looks first.
enum SleepAssertions {
    private static let types: Set<String> = [
        kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionTypeNoIdleSleep,
        kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep,
        kIOPMAssertionTypePreventSystemSleep, kIOPMAssertNetworkClientActive,
    ]

    /// Those held now, by process.
    static func now() -> [Int: [[String: Any]]] {
        var copied: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&copied) == kIOReturnSuccess,
              let all = copied?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [:] }
        return Dictionary(uniqueKeysWithValues: all.map { ($0.key.intValue, $0.value) })
    }

    /// Which process but `pid` keeps this Mac awake, and what it says that's for; nil if none does.
    static func keeping(_ held: [Int: [[String: Any]]], except pid: pid_t) -> (process: String, reason: String)? {
        for (owner, assertions) in held.sorted(by: { $0.key < $1.key }) where owner != Int(pid) {
            for assertion in assertions {
                guard let type = assertion[kIOPMAssertionTypeKey] as? String, types.contains(type),
                      assertion[kIOPMAssertionLevelKey] as? Int ?? kIOPMAssertionLevelOff != kIOPMAssertionLevelOff,
                      // macOS's sound service asks on behalf of whichever app has sound going,
                      // which this one always has while it plays another Mac's.
                      assertion["AssertionOnBehalfOfPID"] as? Int != Int(pid) else { continue }
                let process = assertion["Process Name"] as? String ?? "process \(owner)"
                let name = assertion[kIOPMAssertionNameKey] as? String ?? type
                // macOS's own, for a Bluetooth keyboard or mouse, and for a screen that has only
                // just gone off: not reasons for this Mac to stay on.
                if process == "bluetoothd" || (process == "powerd" && name.contains("display is on")) { continue }
                return (process, name)
            }
        }
        return nil
    }
}
