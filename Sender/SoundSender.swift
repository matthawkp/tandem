import AVFoundation
import CoreAudio
import Foundation
import Network

/// Tandem's sound driver (Audio/TandemAudio.c): "Tandem Speakers" in the Sound menu, and the hidden
/// reader it plays into. Comes inside Tandem.app and is copied to /Library/Audio/Plug-Ins/HAL,
/// with the user's password, the first time sound is turned on.
enum SoundDriver {
    static let outputUID = "com.tandem.audio.speakers"
    static let readerUID = "com.tandem.audio.reader"
    static let outputName = "Tandem Speakers"
    static let installed = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/TandemAudio.driver")
    static var bundled: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Audio/TandemAudio.driver") }

    static func version(at url: URL) -> String? {
        (NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"]) as? String
    }

    /// Installed, the same as the one inside this Tandem, and loaded by macOS.
    static var isReady: Bool {
        version(at: installed) != nil && version(at: installed) == version(at: bundled) && AudioDevices.device(uid: outputUID) != nil
    }

    /// Copies the driver in and restarts macOS's sound service so it's loaded. macOS asks for an
    /// administrator's password. `done` is called on the main queue with nil, or what went wrong.
    static func install(done: @escaping (String?) -> Void) {
        guard version(at: bundled) != nil else { return done("This Tandem has no sound driver inside it.") }
        func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = "rm -rf \(quoted(installed.path)) && /usr/bin/ditto \(quoted(bundled.path)) \(quoted(installed.path))"
            + " && /usr/sbin/chown -R root:wheel \(quoted(installed.path))"
            + " && (/usr/bin/killall coreaudiod || /usr/bin/killall -9 coreaudiod || true)"
        let script = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
            + " with prompt \"Tandem wants to add Tandem Speakers, to play this Mac's sound on the other Mac.\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let errors = Pipe()
        process.standardError = errors
        process.terminationHandler = { process in
            let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard process.terminationStatus == 0 else {
                log("sound: driver install failed: \(message)")
                return DispatchQueue.main.async { done(message.contains("-128") ? "Cancelled." : "Couldn't install the sound driver.") }
            }
            // macOS's sound service takes a moment to start again and load it.
            func wait(_ tries: Int) {
                if AudioDevices.device(uid: outputUID) != nil {
                    log("sound: driver installed, version \(version(at: installed) ?? "?")")
                    return done(nil)
                }
                guard tries > 0 else {
                    log("sound: driver installed but \(outputName) didn't appear")
                    return done("Tandem Speakers didn't appear. Restarting this Mac should bring them.")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { wait(tries - 1) }
            }
            DispatchQueue.main.async { wait(20) }
        }
        do {
            try process.run()
        } catch {
            done("Couldn't ask for the password: \(error.localizedDescription)")
        }
    }
}

/// Core Audio devices by UID, and the default output.
enum AudioDevices {
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func device(uid: String) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var cfUID = uid as CFString
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static func uid(of device: AudioObjectID) -> String? {
        var address = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    static var defaultOutput: AudioObjectID? {
        get {
            var address = address(kAudioHardwarePropertyDefaultOutputDevice)
            var id = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
            return status == noErr && id != kAudioObjectUnknown ? id : nil
        }
        set {
            guard var id = newValue else { return }
            var address = address(kAudioHardwarePropertyDefaultOutputDevice)
            let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                                    UInt32(MemoryLayout<AudioObjectID>.size), &id)
            if status != noErr { log("sound: couldn't change the sound output: \(status)") }
        }
    }

    static var defaultOutputUID: String? { defaultOutput.flatMap(uid(of:)) }

    /// This Mac's own speakers (or headphone socket): the first built-in device with an output.
    static var builtInOutput: AudioObjectID? {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { id in
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportAddress = Self.address(kAudioDevicePropertyTransportType)
            var streams = Self.address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
            var streamsSize: UInt32 = 0
            return AudioObjectGetPropertyData(id, &transportAddress, 0, nil, &transportSize, &transport) == noErr
                && transport == kAudioDeviceTransportTypeBuiltIn
                && AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamsSize) == noErr && streamsSize > 0
        }
    }

    static func isRunningSomewhere(_ device: AudioObjectID) -> Bool {
        var address = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    static func setBufferSize(_ device: AudioObjectID, frames: UInt32) {
        var address = address(kAudioDevicePropertyBufferFrameSize)
        var frames = frames
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
    }

    /// Calls `changed` on `queue` when the list of devices or the default output changes, or when
    /// any device starts or stops playing. Returns something to pass to `stopWatching`.
    static func watch(queue: DispatchQueue, _ changed: @escaping () -> Void) -> [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] {
        var watched: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = address(selector)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
                watched.append((AudioObjectID(kAudioObjectSystemObject), address, block))
            }
        }
        if let output = device(uid: SoundDriver.outputUID) {
            var address = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            if AudioObjectAddPropertyListenerBlock(output, &address, queue, block) == noErr {
                watched.append((output, address, block))
            }
        }
        return watched
    }

    static func stopWatching(_ watched: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)], queue: DispatchQueue) {
        for (object, address, block) in watched {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
    }
}

/// Sends this Mac's sound to the display Mac, while "Play Sound on the iMac" is on and the iMac
/// can play it.
///
/// While connected, the Mac's sound output is switched to Tandem Speakers (and back to what it
/// was on disconnecting). Whatever plays there is read back from the driver's hidden reader and
/// sent, a few milliseconds at a time, over a connection of its own on the cable. The reader only
/// runs while something plays on Tandem Speakers, so macOS's orange microphone dot only shows
/// then. Picking AirPods or this Mac's speakers in the Sound menu just moves the sound there;
/// picking Tandem Speakers again brings it back to the iMac.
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

    private let queue = DispatchQueue(label: "sound", qos: .userInteractive)
    /// Where the display Mac is on the cable. Set while connected to one that plays sound; main queue.
    private var target: (host: NWEndpoint.Host, interface: NWInterface?)?
    private var channel: MessageChannel?
    private var channelReady = false
    private var watched: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var reader: (device: AudioObjectID, proc: AudioDeviceIOProcID)?
    private var idleStop: DispatchWorkItem?
    private var sentFrames = 0
    private var lastReport = Date()

    init() {
        // Tandem Speakers left chosen by a Tandem that quit while connected would be silent.
        if AudioDevices.defaultOutputUID == SoundDriver.outputUID { restoreOutput() }
    }

    /// Connected to a display Mac that plays sound, at this address. Main queue.
    func connected(to host: NWEndpoint.Host, interface: NWInterface?) {
        target = (host, interface)
        update()
    }

    /// The display Mac went away. Main queue.
    func disconnected() {
        target = nil
        update()
    }

    /// Turned on or off in the menu, or the driver was just installed. Main queue.
    func update() {
        let active = target != nil && Self.isWanted && SoundDriver.isReady
        if active {
            if channel == nil { openChannel() }
            if watched.isEmpty {
                watched = AudioDevices.watch(queue: .main) { [weak self] in self?.devicesChanged() }
            }
        } else {
            AudioDevices.stopWatching(watched, queue: .main)
            watched = []
            stopReader()
            channel?.cancel()
            channel = nil
            channelReady = false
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
        channel.onClose = { [weak self, weak channel] error in
            DispatchQueue.main.async {
                guard let self, let channel, self.channel === channel else { return }
                log("sound: connection closed\(error.map { ": \($0)" } ?? "")")
                self.stopReader()
                self.channel = nil
                self.channelReady = false
                // Still connected for the picture: try again shortly.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.update() }
            }
        }
        self.channel = channel
        channelReady = false
        channel.start()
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

    /// Something started or stopped playing, or the devices changed: run the reader while
    /// Tandem Speakers are playing, and a little after.
    private func devicesChanged() {
        guard channelReady, let output = AudioDevices.device(uid: SoundDriver.outputUID) else { return stopReader() }
        // The driver came back (macOS's sound service restarted): watch the new device.
        if !watched.contains(where: { $0.0 == output }) {
            AudioDevices.stopWatching(watched, queue: .main)
            watched = AudioDevices.watch(queue: .main) { [weak self] in self?.devicesChanged() }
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
