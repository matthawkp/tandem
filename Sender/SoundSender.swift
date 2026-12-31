import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Network

/// Tandem's sound driver (Audio/TandemAudio.c): "Tandem Speakers" in the Sound menu, and the hidden
/// reader it plays into. Comes inside Tandem.app as a signed installer package, which Tandem opens
/// in the macOS Installer the first time sound is turned on (and when a newer driver comes with it).
enum SoundDriver {
    static let outputUID = "com.tandem.audio.speakers"
    static let readerUID = "com.tandem.audio.reader"
    static let outputName = "Tandem Speakers"
    /// Custom CoreAudio properties on the output device (Audio/TandemAudio.c).
    static let outputNameProperty: AudioObjectPropertySelector = 0x746e616d   // 'tnam'
    static let passthroughProperty: AudioObjectPropertySelector = 0x74706173  // 'tpas'
    static let installed = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/TandemAudio.driver")
    static var package: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Audio/Tandem Speakers.pkg") }
    /// The driver version the package inside this Tandem installs.
    static var bundledVersion: String? { Bundle.main.object(forInfoDictionaryKey: "TandemAudioVersion") as? String }

    static var installedVersion: String? {
        (NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"]) as? String
    }

    /// Installed and loaded by macOS. An older one still plays, with its own volume.
    static var isReady: Bool { installedVersion != nil && AudioDevices.device(uid: outputUID) != nil }

    /// The one inside this Tandem is installed, and macOS has loaded it in place of an older one.
    private static var isCurrent: Bool {
        installedVersion == bundledVersion && AudioDevices.device(uid: outputUID).map(followsDisplay) == true
    }

    /// Whether the loaded driver can take the display Mac's output name and leave the volume to it
    /// (version 3 on).
    static func followsDisplay(_ device: AudioObjectID) -> Bool {
        AudioDevices.isSettable(device, AudioDevices.address(passthroughProperty))
    }

    /// Another version is installed: the menu offers to update it.
    static var needsUpdate: Bool { installedVersion != nil && installedVersion != bundledVersion }

    static func setRemote(_ device: AudioObjectID, name: String?, passthrough: Bool) {
        guard followsDisplay(device) else { return }
        let cfName: CFString = (name ?? "") as CFString
        let cfPass: CFBoolean = passthrough ? kCFBooleanTrue! : kCFBooleanFalse!
        AudioDevices.set(device, AudioDevices.address(outputNameProperty), cfName)
        AudioDevices.set(device, AudioDevices.address(passthroughProperty), cfPass)
    }

    private static var waiting: Timer?

    /// Opens the package in the Installer, then calls `ready` (main queue) once Tandem Speakers
    /// have appeared. If the Installer is closed without installing, nothing more happens.
    static func install(ready: @escaping () -> Void) {
        guard FileManager.default.fileExists(atPath: package.path) else {
            return log("sound: no Tandem Speakers.pkg inside this Tandem")
        }
        log("sound: opening the Tandem Speakers installer")
        NSWorkspace.shared.open(package)
        waiting?.invalidate()
        let started = Date()
        waiting = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            if isCurrent {
                timer.invalidate()
                log("sound: Tandem Speakers installed, version \(installedVersion ?? "?")")
                ready()
            } else if Date().timeIntervalSince(started) > 30 * 60 {
                timer.invalidate()
                log("sound: Tandem Speakers weren't installed")
            }
        }
    }
}

/// Sends this Mac's sound to the display Mac, while "Play Sound on the iMac" is on and the iMac
/// can play it.
///
/// While connected, the Mac's sound output is switched to Tandem Speakers (renamed to match the
/// display Mac's active output, e.g. "iMac Headphones" or "iMac Internal Speakers", and restored on
/// disconnecting). When the display Mac's output has controllable volume or mute, this Mac's volume
/// keys control the display Mac's output directly while the driver passes audio at unity gain.
/// Whatever plays there is read back from the driver's hidden reader and sent, a few milliseconds
/// at a time, over a connection of its own on the cable. The reader only runs while something plays
/// on Tandem Speakers, so macOS's orange microphone dot only shows then. Picking AirPods or this
/// Mac's speakers in the Sound menu just moves the sound there; picking Tandem Speakers again
/// brings it back to the iMac.
final class SoundSender {
    /// Turned on in the menu. Off until then, since it needs the driver and a password.
    static var isWanted: Bool {
        get { UserDefaults.standard.bool(forKey: "playsSoundOnReceiver") }
        set { UserDefaults.standard.set(newValue, forKey: "playsSoundOnReceiver") }
    }

    /// The output that was chosen before Tandem Speakers, to go back to on disconnecting.
    private static var previousOutputUID: String? {
        get { UserDefaults.standard.string(forKey: "soundPreviousOutput") }
        set { UserDefaults.standard.set(newValue, forKey: "soundPreviousOutput") }
    }

    /// This Mac's volume and the display Mac's have been made into one (see applyRemoteState).
    private static var volumesMerged: Bool {
        get { UserDefaults.standard.bool(forKey: "soundVolumesMerged") }
        set { UserDefaults.standard.set(newValue, forKey: "soundVolumesMerged") }
    }

    private let queue = DispatchQueue(label: "sound", qos: .userInteractive)
    /// Where the display Mac is on the cable. Set while connected to one that plays sound; main queue.
    private var target: (host: NWEndpoint.Host, interface: NWInterface?, peerKind: String)?
    private var channel: MessageChannel?
    private var channelReady = false
    private var watched: [AudioDevices.Listener] = []
    private var controlWatched: [AudioDevices.Listener] = []
    private var reader: (device: AudioObjectID, proc: AudioDeviceIOProcID)?
    private var idleStop: DispatchWorkItem?
    private var sentFrames = 0
    private var lastReport = Date()
    private var remoteState: SoundState?
    private var syncedVolume: Float?
    private var syncedMuted: Bool?
    private var followsDisplay = false

    /// Display name of the display Mac's active output (e.g. "iMac Headphones"), when connected.
    var remoteOutputName: String? { target.flatMap { remoteState?.deviceName(peerKind: $0.peerKind) } }
    /// That name may have changed. Main queue.
    var onChange: (() -> Void)?

    init() {
        // Tandem Speakers left chosen or renamed by a Tandem that quit while connected.
        resetDriverState()
        if AudioDevices.defaultOutputUID == SoundDriver.outputUID { restoreOutput() }
    }

    /// Connected to a display Mac that plays sound, at this address. Main queue.
    func connected(to host: NWEndpoint.Host, interface: NWInterface?, peerKind: String = "iMac") {
        target = (host, interface, peerKind)
        update()
    }

    /// The display Mac went away. Main queue.
    func disconnected() {
        target = nil
        update()
    }

    /// A newer driver was just installed: start afresh with it. Main queue.
    func restart() {
        let target = self.target
        disconnected()
        self.target = target
        update()
    }

    /// Turned on or off in the menu, or the driver was just installed. Main queue.
    func update() {
        let active = target != nil && Self.isWanted && SoundDriver.isReady
        if active {
            if channel == nil { openChannel() }
            if watched.isEmpty { watchSystem() }
        } else {
            AudioDevices.stopListening(watched + controlWatched, queue: .main)
            watched = []
            controlWatched = []
            stopReader()
            channel?.cancel()
            channel = nil
            channelReady = false
            resetDriverState()
            if AudioDevices.defaultOutputUID == SoundDriver.outputUID { restoreOutput() }
        }
    }

    // MARK: The connection

    private func openChannel() {
        guard let target else { return }
        let params = Wire.tcpParameters(allowWiFi: target.interface == nil)
        if let interface = target.interface { params.requiredInterface = interface }
        params.serviceClass = .interactiveVoice
        let connection = NWConnection(host: target.host, port: NWEndpoint.Port(rawValue: Wire.soundPort)!, using: params)
        let channel = MessageChannel(connection, queue: queue)
        channel.onReady = { [weak self, weak channel] in
            DispatchQueue.main.async {
                guard let self, let channel, self.channel === channel else { return }
                log("sound: connected to \(connection.endpoint)")
                self.channelReady = true
                self.switchOutputToTandem()
                self.devicesChanged()
            }
        }
        channel.onMessage = { [weak self, weak channel] kind, body in
            guard kind == .soundState, let state = try? JSONDecoder().decode(SoundState.self, from: body) else { return }
            DispatchQueue.main.async {
                guard let self, let channel, self.channel === channel else { return }
                self.applyRemoteState(state)
            }
        }
        channel.onClose = { [weak self, weak channel] error in
            DispatchQueue.main.async {
                guard let self, let channel, self.channel === channel else { return }
                log("sound: connection closed\(error.map { ": \($0)" } ?? "")")
                self.stopReader()
                self.channel = nil
                self.channelReady = false
                self.resetDriverState()
                // Still connected for the picture: try again shortly.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.update() }
            }
        }
        self.channel = channel
        channelReady = false
        channel.start()
    }

    // MARK: Synced output name, volume and mute

    private func applyRemoteState(_ state: SoundState) {
        let previous = remoteState?.output
        remoteState = state
        if state.output != previous { onChange?() }
        guard let output = AudioDevices.device(uid: SoundDriver.outputUID) else { return }
        let name = state.deviceName(peerKind: target?.peerKind ?? "")
        if state.output != previous, let name { log("sound: display output is \(name)") }
        // An older driver turns the sound down itself: following the display Mac too would do it twice.
        followsDisplay = SoundDriver.followsDisplay(output)
        guard followsDisplay else { return }
        var state = state
        var merging = false
        if !Self.volumesMerged, let volume = state.volume, channelReady, let channel, let own = AudioDevices.volume(of: output) {
            // The first time, both Macs' volumes were in play. An iMac left at full volume, turned
            // down from here, must not suddenly play at full volume.
            Self.volumesMerged = true
            merging = true
            let merged = SoundState.merged(volume, own)
            log("sound: one volume from now on: \(own) here and \(volume) there make \(merged)")
            state.volume = merged
            if let data = try? JSONEncoder().encode(SoundState(volume: merged)) { channel.send(.soundState, data) }
        }
        // While merging, the driver keeps turning the sound down until the display Mac, having
        // changed its volume, says so.
        SoundDriver.setRemote(output, name: name, passthrough: state.volume != nil && !merging)
        syncedVolume = state.volume
        if let volume = state.volume, AudioDevices.volume(of: output).map({ abs($0 - volume) >= 0.005 }) ?? true {
            AudioDevices.setVolume(output, volume)
        }
        syncedMuted = state.muted
        if let muted = state.muted, AudioDevices.muted(of: output) != muted {
            AudioDevices.setMuted(output, muted)
        } else if state.muted == nil, state.output != previous, AudioDevices.muted(of: output) == true {
            AudioDevices.setMuted(output, false)
        }
    }

    private func localControlsChanged() {
        guard channelReady, followsDisplay, let channel, let remote = remoteState,
              let output = AudioDevices.device(uid: SoundDriver.outputUID) else { return }
        var update = SoundState()
        if remote.volume != nil, let volume = AudioDevices.volume(of: output),
           syncedVolume.map({ abs(volume - $0) >= 0.005 }) ?? true {
            syncedVolume = volume
            update.volume = volume
        }
        if remote.muted != nil, let muted = AudioDevices.muted(of: output), muted != syncedMuted {
            syncedMuted = muted
            update.muted = muted
        }
        guard update.volume != nil || update.muted != nil else { return }
        update.output = remote.output
        if let data = try? JSONEncoder().encode(update) { channel.send(.soundState, data) }
    }

    private func resetDriverState() {
        let hadName = remoteState?.output != nil
        remoteState = nil
        if hadName { onChange?() }
        syncedVolume = nil
        syncedMuted = nil
        followsDisplay = false
        if let output = AudioDevices.device(uid: SoundDriver.outputUID) {
            SoundDriver.setRemote(output, name: nil, passthrough: false)
        }
    }

    // MARK: The sound output

    private func switchOutputToTandem() {
        guard let tandem = AudioDevices.device(uid: SoundDriver.outputUID) else { return }
        let current = AudioDevices.defaultOutputUID
        guard current != SoundDriver.outputUID else { return }
        Self.previousOutputUID = current
        log("sound: output was \(current ?? "none"), now \(SoundDriver.outputName)")
        AudioDevices.defaultOutput = tandem
    }

    private func restoreOutput() {
        if let uid = Self.previousOutputUID, uid != SoundDriver.outputUID, let previous = AudioDevices.device(uid: uid) {
            log("sound: output back to \(uid)")
            AudioDevices.defaultOutput = previous
            return
        }
        // Whatever it was has gone (unplugged headphones, say): the built-in speakers.
        if let builtIn = AudioDevices.builtInOutput {
            log("sound: output back to \(AudioDevices.uid(of: builtIn) ?? "the built-in speakers")")
            AudioDevices.defaultOutput = builtIn
            return
        }
        log("sound: \(SoundDriver.outputName) stays chosen, this Mac has no other output")
    }

    // MARK: Reading and sending

    private func watchSystem() {
        AudioDevices.stopListening(watched, queue: .main)
        let sys = [AudioDevices.address(kAudioHardwarePropertyDevices), AudioDevices.address(kAudioHardwarePropertyDefaultOutputDevice)]
        watched = AudioDevices.listen(AudioObjectID(kAudioObjectSystemObject), sys, queue: .main) { [weak self] in self?.devicesChanged() }
        if let output = AudioDevices.device(uid: SoundDriver.outputUID) {
            watched += AudioDevices.listen(output, [AudioDevices.address(kAudioDevicePropertyDeviceIsRunningSomewhere)], queue: .main) { [weak self] in self?.devicesChanged() }
        }
    }

    /// Something started or stopped playing, or the devices changed: run the reader while
    /// Tandem Speakers are playing, and a little after.
    private func devicesChanged() {
        guard channelReady, let output = AudioDevices.device(uid: SoundDriver.outputUID) else { return stopReader() }
        // The driver came back (macOS's sound service restarted): watch the new device.
        if !watched.contains(where: { $0.0 == output }) { watchSystem() }
        if !controlWatched.contains(where: { $0.0 == output }) {
            AudioDevices.stopListening(controlWatched, queue: .main)
            let controls = [
                AudioDevices.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput),
                AudioDevices.address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput),
                AudioDevices.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput),
            ]
            controlWatched = AudioDevices.listen(output, controls, queue: .main) { [weak self] in self?.localControlsChanged() }
            if let remoteState { applyRemoteState(remoteState) }
        }
        if AudioDevices.isRunningSomewhere(output) {
            idleStop?.cancel()
            idleStop = nil
            startReader()
        } else if reader != nil, idleStop == nil {
            // Not straight away: sounds come in bursts, and a reader starting late misses the start.
            let work = DispatchWorkItem { [weak self] in
                self?.idleStop = nil
                self?.stopReader()
            }
            idleStop = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
        }
    }

    private func startReader() {
        guard reader == nil, let channel, let device = AudioDevices.device(uid: SoundDriver.readerUID) else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            log("sound: asking for Microphone access (the sound is recorded from Tandem Speakers, not a microphone)")
            AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { self.devicesChanged() } }
            return
        default:
            log("sound: no Microphone access, so the sound can't be sent")
            return
        }
        AudioDevices.setBufferSize(device, frames: 256)
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { [weak self] _, input, _, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let buffer = buffers.first, let data = buffer.mData, buffer.mNumberChannels == 2, buffer.mDataByteSize > 0 else { return }
            var body = Data(capacity: 8 + Int(buffer.mDataByteSize))
            body.appendLE(UInt32(48000))
            body.appendLE(UInt32(2))
            body.append(data.assumingMemoryBound(to: UInt8.self), count: Int(buffer.mDataByteSize))
            channel.send(.sound, body)
            self?.counted(Int(buffer.mDataByteSize) / 8)
        }
        guard status == noErr, let proc else { return log("sound: couldn't read Tandem Speakers: \(status)") }
        let started = AudioDeviceStart(device, proc)
        guard started == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            return log("sound: couldn't start reading Tandem Speakers: \(started)")
        }
        reader = (device, proc)
        queue.async { [self] in
            sentFrames = 0
            lastReport = Date()
        }
        log("sound: sending")
    }

    private func stopReader() {
        idleStop?.cancel()
        idleStop = nil
        guard let reader else { return }
        AudioDeviceStop(reader.device, reader.proc)
        AudioDeviceDestroyIOProcID(reader.device, reader.proc)
        self.reader = nil
        log("sound: stopped sending")
    }

    /// On the audio thread: a line in the log a minute while sending.
    private func counted(_ frames: Int) {
        queue.async { [self] in
            sentFrames += frames
            guard Date().timeIntervalSince(lastReport) > 60 else { return }
            log("sound: sent \(sentFrames / 48000) s in the last minute")
            sentFrames = 0
            lastReport = Date()
        }
    }
}
