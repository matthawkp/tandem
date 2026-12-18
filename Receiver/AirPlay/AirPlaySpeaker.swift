import CryptoKit
import Foundation
import IOKit
import Network

/// This Mac as an AirPlay speaker: iPhones, iPads and Macs on the network can play audio through it.
/// macOS 12 does this itself on Macs from 2018–2020 on; older Macs only get it from Tandem.
///
/// Speaks AirPlay 1 (RAOP): a sender connects over TCP and sets the stream up with RTSP, then sends
/// audio packets over UDP, a sync packet a second saying which frame should be heard when, and
/// answers timing requests so its clock can be compared with this one.
final class AirPlaySpeaker {
    let name: String
    private let queue = DispatchQueue(label: "airplay", qos: .userInteractive)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: AirPlayConnection] = [:]
    /// The connection playing. A new sender takes over from it, as with Apple's speakers.
    private weak var playing: AirPlayConnection?

    init(name: String) {
        self.name = name
    }

    var isRunning: Bool { listener != nil }

    /// Offered where macOS has no AirPlay Receiver of its own, or on any Mac after
    /// `defaults write <Tandem's bundle ID> AirPlaySpeakerOnAnyMac -bool true`, for trying it.
    static var isOffered: Bool { !macHasAirPlayReceiver || UserDefaults.standard.bool(forKey: "AirPlaySpeakerOnAnyMac") }

    /// On unless turned off in Tandem's settings.
    static var isWanted: Bool {
        get { UserDefaults.standard.object(forKey: "AirPlaySpeaker") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "AirPlaySpeaker") }
    }

    /// The Mac's own name, as Apple's speakers use, unless macOS's receiver already has it.
    static var defaultName: String { macHasAirPlayReceiver ? "\(Machine.name) (Tandem)" : Machine.name }

    func start() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = false
            let listener = try NWListener(using: parameters)
            listener.service = NWListener.Service(name: "\(Self.deviceID.map { String(format: "%02X", $0) }.joined())@\(name)",
                                                  type: "_raop._tcp", domain: nil, txtRecord: Self.txtRecord)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: log("airplay: speaker “\(self?.name ?? "")” on port \(listener.port?.rawValue ?? 0)")
                case .failed(let error): log("airplay: listener failed: \(error)")
                default: break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            log("airplay: couldn't listen: \(error)")
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.close() }
            connections = [:]
        }
    }

    private func accept(_ connection: NWConnection) {
        let handler = AirPlayConnection(connection, queue: queue, speaker: self)
        connections[ObjectIdentifier(handler)] = handler
        handler.start()
    }

    fileprivate func closed(_ connection: AirPlayConnection) {
        connections[ObjectIdentifier(connection)] = nil
    }

    /// A sender has started playing here: any other stops.
    fileprivate func takeOver(by connection: AirPlayConnection) {
        if let playing, playing !== connection {
            log("airplay: \(connection.peer) takes over from \(playing.peer)")
            playing.close()
        }
        playing = connection
    }

    // MARK: Advertising

    /// Six bytes that name this speaker, before the @ in its service name. Apple's are its MAC
    /// address; this is derived from the Mac's hardware UUID, so it stays the same.
    static let deviceID: [UInt8] = {
        let platform = IOServiceGetMatchingService(mach_port_t(MACH_PORT_NULL), IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(platform) }
        let uuid = IORegistryEntryCreateCFProperty(platform, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String ?? Host.current().localizedName ?? "Tandem"
        var bytes = Array(SHA256.hash(data: Data("Tandem AirPlay \(uuid)".utf8)).prefix(6))
        bytes[0] = bytes[0] & 0xFC | 0x02  // a locally administered unicast address, like Apple's own randomised ones
        return bytes
    }()

    /// ALAC or PCM, 44.1 kHz 16-bit stereo, over UDP, no password, no metadata. macOS 26 lists no
    /// AirPlay 1 speaker without ek=1 (tried one key at a time), and its Sound output (unlike Music)
    /// won't connect without et=1, RSA: "No supported authentication types".
    static var txtRecord: Data {
        let entries = ["txtvers=1", "ch=2", "cn=0,1", "et=0,1", "ek=1", "sv=false", "da=true", "sr=44100", "ss=16",
                       "pw=false", "vn=65537", "tp=UDP", "vs=105.1", "am=Tandem", "sf=0x4"]
        var record = Data()
        for entry in entries {
            record.append(UInt8(entry.utf8.count))
            record.append(Data(entry.utf8))
        }
        return record
    }

    // MARK: Whether macOS has its own

    /// AirPlay Receiver comes with macOS 12 on MacBook Pro and MacBook Air (2018 on), iMac (2019 on),
    /// iMac Pro, Mac mini (2020 on), Mac Pro (2019) and every Mac with Apple silicon.
    static var macHasAirPlayReceiver: Bool {
        guard #available(macOS 12, *) else { return false }
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return hasAirPlayReceiver(model: String(cString: model))
    }

    static func hasAirPlayReceiver(model: String) -> Bool {
        let family = model.prefix { $0.isLetter }
        let major = Int(model.dropFirst(family.count).prefix { $0.isNumber }) ?? 0
        switch family {
        case "MacBookPro": return major >= 15
        case "MacBookAir": return major >= 8
        case "iMac": return major >= 19
        case "iMacPro": return true
        case "Macmini": return major >= 9
        case "MacPro": return major >= 7
        case "MacBook": return false
        case "Mac": return true  // Apple silicon models are named "Mac14,2" and so on
        default: return false
        }
    }
}

/// One sender's RTSP connection, and the stream it sets up.
private final class AirPlayConnection {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var speaker: AirPlaySpeaker?
    private var buffer = Data()
    let peer: String
    private var stream: AirPlayStream?
    private var session: AirPlaySession?
    private var closed = false
    /// The sender's volume, kept for when the session starts.
    private var volume: Double = -15
    /// The stream's AES key, unwrapped, if it's encrypted.
    private var aesKey: Data?

    /// The address the sender reached this Mac on, for the Apple-Response: 4 bytes, or 16 for IPv6.
    private var localAddress: [UInt8] {
        guard case .hostPort(let host, _)? = connection.currentPath?.localEndpoint else { return [] }
        switch host {
        case .ipv4(let v4): return Array(v4.rawValue)
        case .ipv6(let v6):
            let bytes = Array(v6.rawValue)
            // An IPv4 address seen through IPv6 is still answered as IPv4, as Apple's speakers do.
            return bytes.prefix(12) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF] ? Array(bytes.suffix(4)) : bytes
        default: return []
        }
    }

    init(_ connection: NWConnection, queue: DispatchQueue, speaker: AirPlaySpeaker) {
        self.connection = connection
        self.queue = queue
        self.speaker = speaker
        peer = "\(connection.endpoint)"
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        if session != nil { log("airplay: \(peer) stopped") }
        session?.stop()
        session = nil
        connection.cancel()
        speaker?.closed(self)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            if let data { buffer.append(data) }
            do {
                while let request = try RTSPRequest.take(from: &buffer) { handle(request) }
            } catch {
                log("airplay: \(peer) sent something that isn't RTSP")
                return close()
            }
            if complete || error != nil { return close() }
            receive()
        }
    }

    private func reply(_ request: RTSPRequest, _ response: RTSPResponse) {
        connection.send(content: response.encoded(cseq: request["CSeq"]), completion: .contentProcessed { _ in })
    }

    private func handle(_ request: RTSPRequest) {
        if request.method != "SET_PARAMETER" && request.method != "GET_PARAMETER" {
            log("airplay: \(peer) \(request.method) \(request.uri)")
        }
        switch request.method {
        case "OPTIONS":
            var headers = [("Public", "ANNOUNCE, SETUP, RECORD, PAUSE, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER")]
            if let challenge = request["Apple-Challenge"] {
                if let response = AirPlayKey.response(to: challenge, localAddress: localAddress, deviceID: AirPlaySpeaker.deviceID) {
                    headers.append(("Apple-Response", response))
                } else {
                    log("airplay: couldn't answer \(peer)'s Apple-Challenge")
                }
            }
            reply(request, RTSPResponse(200, headers))

        case "ANNOUNCE":
            guard let stream = AirPlayStream(sdp: request.bodyText) else {
                log("airplay: \(peer) announced a stream Tandem can't play:\n\(request.bodyText)")
                return reply(request, RTSPResponse(456))
            }
            if let wrapped = stream.wrappedKey {
                guard let key = AirPlayKey.unwrap(wrapped), stream.iv?.count == 16 else {
                    log("airplay: \(peer) announced an encrypted stream with a key Tandem can't unwrap")
                    return reply(request, RTSPResponse(456))
                }
                aesKey = key
            } else {
                aesKey = nil
            }
            self.stream = stream
            log("airplay: \(peer) announced \(stream.codec == .pcm ? "PCM" : "ALAC") \(stream.sampleRate) Hz, \(stream.channels) channels, "
                + "\(stream.framesPerPacket) frames a packet\(stream.encrypted ? ", encrypted" : "")")
            reply(request, RTSPResponse())

        case "SETUP":
            guard let stream else { return reply(request, RTSPResponse(400)) }
            guard let control = request.parameter("control_port", in: "Transport").flatMap(UInt16.init),
                  let timing = request.parameter("timing_port", in: "Transport").flatMap(UInt16.init),
                  let address = Self.address(of: connection.endpoint) else {
                log("airplay: \(peer) SETUP without ports: \(request["Transport"] ?? "")")
                return reply(request, RTSPResponse(400))
            }
            session?.stop()
            do {
                let session = try AirPlaySession(stream: stream, key: aesKey, sender: address, controlPort: control, timingPort: timing, queue: queue)
                session.player.volume = volume
                self.session = session
                speaker?.takeOver(by: self)
                reply(request, RTSPResponse(200, [
                    ("Transport", "RTP/AVP/UDP;unicast;interleaved=0-1;mode=record;control_port=\(session.control.port);timing_port=\(session.timing.port);server_port=\(session.audio.port)"),
                    ("Session", "1"),
                ]))
            } catch {
                log("airplay: couldn't set up a stream for \(peer): \(error)")
                reply(request, RTSPResponse(500))
            }

        case "RECORD":
            guard let session else { return reply(request, RTSPResponse(454)) }
            session.record()
            reply(request, RTSPResponse(200, [("Audio-Latency", "\(AirPlayPlayer.addedLatency)")]))

        case "FLUSH":
            session?.flush()
            reply(request, RTSPResponse())

        case "SET_PARAMETER":
            if request["Content-Type"]?.hasPrefix("text/parameters") == true {
                for line in request.bodyText.components(separatedBy: .newlines) where line.hasPrefix("volume:") {
                    if let value = Double(line.dropFirst("volume:".count).trimmingCharacters(in: .whitespaces)) {
                        volume = value
                        session?.player.volume = value
                        log("airplay: \(peer) volume \(value)")
                    }
                }
            }
            reply(request, RTSPResponse())

        case "GET_PARAMETER":
            if request.bodyText.hasPrefix("volume") {
                reply(request, RTSPResponse(200, [("Content-Type", "text/parameters")], body: Data("volume: \(String(format: "%.6f", volume))\r\n".utf8)))
            } else {
                reply(request, RTSPResponse())
            }

        case "TEARDOWN":
            reply(request, RTSPResponse(200, [("Connection", "close")]))
            close()

        default:
            reply(request, RTSPResponse(501))
        }
    }

    /// The sender's address, as a socket address the UDP sockets can send to.
    static func address(of endpoint: NWEndpoint) -> sockaddr_in6? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        let bytes: [UInt8]
        switch host {
        case .ipv4(let v4):
            // IPv4-mapped, for the dual-stack sockets.
            bytes = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF] + Array(v4.rawValue)
        case .ipv6(let v6):
            bytes = Array(v6.rawValue)
            address.sin6_scope_id = UInt32(v6.interface?.index ?? 0)
        default:
            return nil
        }
        withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: bytes) }
        return address
    }
}

/// A stream being played: its three UDP ports, its decoder and its player.
private final class AirPlaySession {
    let stream: AirPlayStream
    let player: AirPlayPlayer
    private let decoder: PacketDecoder
    private let key: Data?
    let audio: UDPPort
    let control: UDPPort
    let timing: UDPPort
    private var sender: sockaddr_in6
    private let senderControlPort: UInt16
    private let senderTimingPort: UInt16
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    /// The next audio packet expected, to ask again for any that go missing.
    private var expected: UInt16?
    private var requestNumber: UInt16 = 0
    private var packets = 0, resent = 0, requested = 0, undecodable = 0
    /// Frames between the one to be heard now and the next sent, from sync packets; for the log.
    private var senderLatency: UInt32 = 0
    private var ticks = 0

    enum Failure: Error { case decoder }

    init(stream: AirPlayStream, key: Data?, sender: sockaddr_in6, controlPort: UInt16, timingPort: UInt16, queue: DispatchQueue) throws {
        self.stream = stream
        self.key = key
        self.sender = sender
        senderControlPort = controlPort
        senderTimingPort = timingPort
        self.queue = queue
        guard let decoder = PacketDecoder(stream) else { throw Failure.decoder }
        self.decoder = decoder
        player = AirPlayPlayer(stream)
        audio = try UDPPort(queue: queue)
        control = try UDPPort(queue: queue)
        timing = try UDPPort(queue: queue)
        audio.received = { [unowned self] data, _ in audioPacket(data, resent: false) }
        control.received = { [unowned self] data, _ in controlPacket(data) }
        timing.received = { [unowned self] data, from in timingPacket(data, from: from) }
    }

    func record() {
        player.start()
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // A few timing requests quickly, then one every 3 s, as Apple's speakers do.
        timer.schedule(deadline: .now(), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func flush() {
        expected = nil
        player.flush()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        audio.close()
        control.close()
        timing.close()
        player.stop()
    }

    private func tick() {
        ticks += 1
        if ticks <= 6 || ticks % 6 == 0 { requestTiming() }
        if ticks % 20 == 0 {
            let levels = player.takeLevels()
            log("airplay: \(packets) packets, \(resent) resent of \(requested) asked for, \(undecodable) undecodable; "
                + "peak \(String(format: "%.3f", levels.peak)), \(levels.adjustments) frames nudged, "
                + "clock from \(levels.timed ? "timing replies" : "sync packets")")
            packets = 0; resent = 0; requested = 0; undecodable = 0
        }
    }

    // MARK: Packets

    private static func u16(_ d: Data, _ at: Int) -> UInt16 { UInt16(d[d.startIndex + at]) << 8 | UInt16(d[d.startIndex + at + 1]) }
    private static func u32(_ d: Data, _ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(d[d.startIndex + at + $1]) } }
    private static func u64(_ d: Data, _ at: Int) -> UInt64 { UInt64(u32(d, at)) << 32 | UInt64(u32(d, at + 4)) }

    /// An RTP audio packet: 12-byte header (sequence number at 2, timestamp at 4), then one packet
    /// of the stream's codec.
    private func audioPacket(_ data: Data, resent: Bool) {
        guard data.count > 12, data[data.startIndex + 1] & 0x7F == 0x60 else { return }
        let sequence = Self.u16(data, 2)
        let rtp = Self.u32(data, 4)
        if resent {
            self.resent += 1
        } else {
            packets += 1
            noteSequence(sequence)
        }
        var payload = Data(data.dropFirst(12))
        if let key, let iv = stream.iv { payload = AirPlayKey.decrypt(payload, key: key, iv: iv) }
        guard let samples = decoder.decode(payload) else {
            undecodable += 1
            return
        }
        player.add(rtp: rtp, samples)
    }

    /// Asks again for packets skipped over, unless so many are gone that it's a new start.
    private func noteSequence(_ sequence: UInt16) {
        guard let expected else {
            self.expected = sequence &+ 1
            return
        }
        let missing = Int(Int16(bitPattern: sequence &- expected))
        // A packet late or repeated; but far behind is the sender starting again.
        if missing < 0 && missing > -200 { return }
        self.expected = sequence &+ 1
        guard missing > 0, missing < 200 else { return }
        requestNumber &+= 1
        var request = Data([0x80, 0xD5, UInt8(requestNumber >> 8), UInt8(requestNumber & 0xFF)])
        request += [UInt8(expected >> 8), UInt8(expected & 0xFF), UInt8(missing >> 8), UInt8(missing & 0xFF)]
        requested += missing
        control.send(request, to: sender, port: senderControlPort)
    }

    private func controlPacket(_ data: Data) {
        guard data.count >= 2 else { return }
        switch data[data.startIndex + 1] & 0x7F {
        case 0x54 where data.count >= 20:
            // Sync: the frame to be heard now (4), the sender's time now (8), the next frame it sends (16).
            let now = Self.u32(data, 4), next = Self.u32(data, 16)
            if next &- now != senderLatency {
                senderLatency = next &- now
                log("airplay: sender's latency \(senderLatency) frames, plus \(AirPlayPlayer.addedLatency) here")
            }
            player.sync(rtp: now, time: NTPTime.seconds(Self.u64(data, 8)), arrived: HostClock.now)
        case 0x56 where data.count > 16:
            // A packet asked for again, after a 4-byte header.
            audioPacket(Data(data.dropFirst(4)), resent: true)
        default:
            break
        }
    }

    private func requestTiming() {
        var request = Data([0x80, 0xD2, 0x00, 0x07, 0, 0, 0, 0])
        request += Data(count: 16)
        withUnsafeBytes(of: NTPTime.value(HostClock.now).bigEndian) { request.append(contentsOf: $0) }
        timing.send(request, to: sender, port: senderTimingPort)
    }

    private func timingPacket(_ data: Data, from: sockaddr_in6) {
        guard data.count >= 32 else { return }
        let now = HostClock.now
        switch data[data.startIndex + 1] & 0x7F {
        case 0x53:
            // Reply: our time when we asked (8), theirs on receiving (16) and replying (24).
            player.timing(sent: NTPTime.seconds(Self.u64(data, 8)), received: NTPTime.seconds(Self.u64(data, 16)),
                          replied: NTPTime.seconds(Self.u64(data, 24)), arrived: now)
        case 0x52:
            // The sender asking ours: its time back, then ours.
            var reply = Data([0x80, 0xD3]) + data[(data.startIndex + 2)..<(data.startIndex + 8)]
            reply += data[(data.startIndex + 24)..<(data.startIndex + 32)]
            for _ in 0..<2 { withUnsafeBytes(of: NTPTime.value(now).bigEndian) { reply.append(contentsOf: $0) } }
            timing.send(reply, to: from, port: nil)
        default:
            break
        }
    }
}

/// A UDP socket on a port of its own, for IPv4 and IPv6.
final class UDPPort {
    let port: UInt16
    private let fd: Int32
    private let source: DispatchSourceRead
    var received: ((Data, sockaddr_in6) -> Void)?

    enum Failure: Error { case socket(Int32) }

    init(queue: DispatchQueue) throws {
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw Failure.socket(errno) }
        var no: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &no, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_any
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard bound == 0, named == 0 else {
            let error = errno
            Darwin.close(fd)
            throw Failure.socket(error)
        }
        port = UInt16(bigEndian: address.sin6_port)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                var from = sockaddr_in6()
                var fromLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let count = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength) }
                }
                guard count > 0 else { break }
                self?.received?(Data(buffer[0..<count]), from)
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    /// To `address`, on `port` if given, else the address's own.
    func send(_ data: Data, to address: sockaddr_in6, port: UInt16?) {
        var address = address
        if let port { address.sin6_port = port.bigEndian }
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
    }

    func close() {
        received = nil
        source.cancel()
    }
}
