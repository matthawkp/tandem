import Foundation

// Runs Tandem's AirPlay speaker on its own, to try it without Tandem: Tools/airplaycheck.sh [name]

func log(_ s: String) {
    let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
    FileHandle.standardError.write(Data("\(time) \(s)\n".utf8))
}

/// Tandem's own needs the rest of Tandem.
enum Machine {
    static var name: String { Host.current().localizedName ?? "Mac" }
}

let name = CommandLine.arguments.dropFirst().first ?? "\(Host.current().localizedName ?? "Mac") (Tandem test)"
log("built-in AirPlay Receiver on this Mac: \(AirPlaySpeaker.macHasAirPlayReceiver)")
let speaker = AirPlaySpeaker(name: name)
speaker.start()
signal(SIGINT) { _ in exit(0) }
RunLoop.main.run()
