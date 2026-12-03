import Foundation
import Security

/// What sharing a Time Machine folder takes on the display Mac, as shell scripts run once as an
/// administrator (macOS asks for the password). Kept apart from `BackupServer` so they can be
/// tested without running them.
///
/// It's what System Settings does when a folder is shared with "Share as a Time Machine backup
/// destination" turned on: an SMB share point marked `timeMachineBackup`, a size limit in
/// `.com.apple.TimeMachine.quota.plist` at the top of the folder (read by Time Machine on the
/// other Mac), and File Sharing on.
enum BackupScripts {
    static let shareName = "Tandem Backups"
    static let folder = "/Users/Shared/Tandem Backups"
    /// A sharing-only account, as System Settings makes them: no home folder, no shell, never at
    /// the login window. Time Machine on the other Mac signs in as it, and it owns the folder, so
    /// the backups are its alone.
    static let account = "tandembackup"
    static let accountName = "Tandem Backup"

    static let gigabyte: Int64 = 1_000_000_000

    /// Size limits to offer, in GB: round steps, then as much as leaves 150 GB for this Mac's own
    /// things. None on a disk too small to share.
    static func limitChoices(diskBytes: Int64) -> [Int] {
        let most = Int((diskBytes / gigabyte - 150) / 50 * 50)
        guard most >= 100 else { return [] }
        let steps = [250, 500, 750, 1000, 1500, 2000, 3000, 4000, 6000, 8000, 12000, 16000]
        // Not a step so close to the most that the two look alike.
        return steps.filter { $0 <= most - 50 } + [most]
    }

    /// The limit to start with: the largest choice that still fits in the space free now, with
    /// 100 GB to spare.
    static func defaultLimit(diskBytes: Int64, freeBytes: Int64) -> Int? {
        let choices = limitChoices(diskBytes: diskBytes)
        let fits = Int((freeBytes / gigabyte) - 100)
        return choices.last { $0 <= fits } ?? choices.first
    }

    /// The password is only letters and digits, so it can go in single quotes as it is.
    static func newPassword() -> String {
        let letters = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "no random numbers")
        return String(bytes.map { letters[Int($0) % letters.count] })
    }

    static func isSafe(_ password: String) -> Bool {
        !password.isEmpty && password.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Makes the account (or sets its password), the folder, its limit and the share, and turns
    /// File Sharing on. Safe to run again: whatever's there already is kept.
    static func setUp(password: String, limit: Int64) -> String {
        precondition(isSafe(password))
        return """
        set -eu
        ACCOUNT=\(account)
        SHARE='\(shareName)'
        DIR='\(folder)'

        # The account, sharing-only.
        if ! dscl . -read "/Users/$ACCOUNT" UniqueID >/dev/null 2>&1; then
          uid=$(dscl . -list /Users UniqueID | awk '$2 >= 501 && $2 < 1000 && $2 > max { max = $2 } END { print (max ? max + 1 : 501) }')
          dscl . -create "/Users/$ACCOUNT"
          dscl . -create "/Users/$ACCOUNT" RealName '\(accountName)'
          dscl . -create "/Users/$ACCOUNT" UniqueID "$uid"
          dscl . -create "/Users/$ACCOUNT" PrimaryGroupID 20
          dscl . -create "/Users/$ACCOUNT" UserShell /usr/bin/false
          dscl . -create "/Users/$ACCOUNT" NFSHomeDirectory /dev/null
        fi
        # SMB can sign in with the NT hash, which macOS only keeps for accounts that ask for it.
        pwpolicy -u "$ACCOUNT" -sethashtypes SMB-NT on >/dev/null 2>&1 || true
        dscl . -passwd "/Users/$ACCOUNT" '\(password)'
        if dscl . -read /Groups/com.apple.access_smb >/dev/null 2>&1; then
          dseditgroup -o edit -a "$ACCOUNT" -t user com.apple.access_smb
        fi

        # The folder, the account's alone, with its size limit.
        mkdir -p "$DIR"
        chown "$ACCOUNT":staff "$DIR"
        chmod 700 "$DIR"
        \(writeLimit(limit))

        # The share: SMB, no guests, for Time Machine.
        if ! dscl . -read "/SharePoints/$SHARE" >/dev/null 2>&1; then
          sharing -a "$DIR" -S "$SHARE" -n "$SHARE" -g 000
        fi
        sharing -e "$SHARE" -s 001 -g 000
        dscl . -create "/SharePoints/$SHARE" timeMachineBackup 1
        if ! dscl . -read "/SharePoints/$SHARE" timeMachineBackupUUID >/dev/null 2>&1; then
          dscl . -create "/SharePoints/$SHARE" timeMachineBackupUUID "$(uuidgen)"
        fi
        # Where a share has a list of who may use it, the account is on it.
        group=$(dscl . -read "/SharePoints/$SHARE" sharepoint_group_id 2>/dev/null | awk '{ print $2 }')
        if [ -n "$group" ]; then
          name=$(dscl . -search /Groups GeneratedUID "$group" | awk 'NR == 1 { print $1 }')
          [ -z "$name" ] || dseditgroup -o edit -a "$ACCOUNT" -t user "$name"
        fi

        # File Sharing on, and the server started again to pick up the share.
        defaults write /Library/Preferences/SystemConfiguration/com.apple.smb.server EnabledServices -array disk
        launchctl enable system/com.apple.smbd
        launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.smbd.plist 2>/dev/null || true
        launchctl kickstart -k system/com.apple.smbd

        dscl . -read "/SharePoints/$SHARE" timeMachineBackup | grep -q ': 1$'
        launchctl print system/com.apple.smbd >/dev/null
        echo shared
        """
    }

    /// Stops sharing the folder. The folder, its backups and the account stay, so sharing again
    /// carries on where it left off. File Sharing goes off only if sharing backups turned it on.
    static func tearDown(fileSharingOff: Bool) -> String {
        var script = """
        set -eu
        SHARE='\(shareName)'
        if dscl . -read "/SharePoints/$SHARE" >/dev/null 2>&1; then
          sharing -r "$SHARE"
        fi

        """
        if fileSharingOff {
            script += """
            launchctl bootout system/com.apple.smbd 2>/dev/null || true
            launchctl disable system/com.apple.smbd
            defaults delete /Library/Preferences/SystemConfiguration/com.apple.smb.server EnabledServices 2>/dev/null || true

            """
        }
        return script + "echo stopped\n"
    }

    /// A new size limit. Time Machine reads it the next time it backs up.
    static func setLimit(_ limit: Int64) -> String {
        """
        set -eu
        DIR='\(folder)'
        \(writeLimit(limit))
        echo limited
        """
    }

    private static func writeLimit(_ limit: Int64) -> String {
        """
        cat > "$DIR/.com.apple.TimeMachine.quota.plist" <<'PLIST'
        \(quotaPlist(limit))
        PLIST
        chmod 644 "$DIR/.com.apple.TimeMachine.quota.plist"
        """
    }

    static func quotaPlist(_ limit: Int64) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>GlobalQuota</key>
        \t<integer>\(limit)</integer>
        </dict>
        </plist>
        """
    }
}
