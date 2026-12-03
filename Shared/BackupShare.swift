import Foundation

/// A folder the display Mac shares for Time Machine, sent to the extending Mac so it can back up
/// there. The host is a name only the Thunderbolt link answers to (see `BridgeHostName`), so the
/// backups go over the cable and never over Wi-Fi.
struct BackupShare: Codable, Equatable {
    /// "Matthews-iMac-Tandem.local", say.
    var host: String
    /// The SMB share's name, "Tandem Backups".
    var share: String
    /// A sharing-only account on the display Mac, used for nothing else.
    var user: String
    var password: String
    /// Time Machine keeps its backups under this many bytes.
    var limit: Int64

    /// smb://tandembackup@Matthews-iMac-Tandem.local/Tandem%20Backups, without the password.
    var url: URL? {
        var parts = URLComponents()
        parts.scheme = "smb"
        parts.host = host
        parts.user = user
        parts.path = "/" + share
        return parts.url
    }

    /// "850 GB", as the Finder counts.
    static func describe(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
