import AudioToolbox
import AVFoundation
import Foundation

// Turning AirPlay packets into sound: decoding each packet, keeping it until its time comes, and
// playing it then, in step with the sender's clock.

/// Seconds on this Mac's host clock, the one audio timestamps use.
enum HostClock {
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()

    static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * secondsPerTick }
    static var now: Double { seconds(mach_absolute_time()) }
}

/// NTP's 64-bit time: whole seconds, then a 32-bit fraction.
enum NTPTime {
    static func seconds(_ value: UInt64) -> Double { Double(value >> 32) + Double(value & 0xFFFF_FFFF) / 4_294_967_296 }
    static func value(_ seconds: Double) -> UInt64 {
        let whole = floor(seconds)
        return UInt64(whole) << 32 | UInt64((seconds - whole) * 4_294_967_296)
    }
}

/// One packet's audio, decoded to interleaved 32-bit float.
final class PacketDecoder {
    private let stream: AirPlayStream
    private var converter: AudioConverterRef?
    private let packetDescription = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

    init?(_ stream: AirPlayStream) {
        self.stream = stream
        guard case .alac(let config) = stream.codec else { return }
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(stream.sampleRate), mFormatID: kAudioFormatAppleLossless,
            mFormatFlags: kAppleLosslessFormatFlag_16BitSourceData, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(stream.framesPerPacket), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(stream.channels), mBitsPerChannel: 0, mReserved: 0)
        var output = Self.floatFormat(stream)
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        var cookie = Self.alacCookie(config)
        let status = cookie.withUnsafeMutableBytes {
            AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32($0.count), $0.baseAddress!)
        }
        guard status == noErr else { return nil }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        packetDescription.deallocate()
    }

    static func floatFormat(_ stream: AirPlayStream) -> AudioStreamBasicDescription {
        let bytes = UInt32(4 * stream.channels)
        return AudioStreamBasicDescription(
            mSampleRate: Double(stream.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: bytes,
            mFramesPerPacket: 1, mBytesPerFrame: bytes, mChannelsPerFrame: UInt32(stream.channels),
            mBitsPerChannel: 32, mReserved: 0)
    }

    /// ALACSpecificConfig, big-endian: frameLength u32, compatibleVersion, bitDepth, pb, mb, kb,
    /// numChannels u8 each, maxRun u16, maxFrameBytes, avgBitRate, sampleRate u32.
    static func alacCookie(_ c: [Int]) -> Data {
        var d = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).bigEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(truncatingIfNeeded: v).bigEndian) { d.append(contentsOf: $0) } }
        u32(c[0])
        for v in c[1...6] { d.append(UInt8(truncatingIfNeeded: v)) }
        u16(c[7])
        u32(c[8]); u32(c[9]); u32(c[10])
        return d
    }

    /// Interleaved samples, `stream.channels` to a frame; nil if it isn't audio.
    func decode(_ payload: Data) -> [Float]? {
        switch stream.codec {
        case .pcm:
            let bytes = [UInt8](payload)
            return stride(from: 0, to: bytes.count - 1, by: 2).map {
                Float(Int16(bitPattern: UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]))) / 32768
            }
        case .alac:
            return decodeALAC(payload)
        }
    }

    private final class Feed {
        var data: UnsafeRawBufferPointer
        var description: UnsafeMutablePointer<AudioStreamPacketDescription>
        var given = false
        init(_ data: UnsafeRawBufferPointer, _ description: UnsafeMutablePointer<AudioStreamPacketDescription>) {
            self.data = data
            self.description = description
        }
    }

    /// Returned by the input callback once its one packet has gone: no more for now.
    private static let drained: OSStatus = 0x64726E64  // 'drnd'

    private func decodeALAC(_ payload: Data) -> [Float]? {
        guard let converter, !payload.isEmpty else { return nil }
        let channels = stream.channels
        var samples = [Float](repeating: 0, count: stream.framesPerPacket * channels)
        var frames = UInt32(stream.framesPerPacket)
        let status: OSStatus = payload.withUnsafeBytes { raw in
            let feed = Feed(raw, packetDescription)
            return samples.withUnsafeMutableBytes { out in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(out.count), mData: out.baseAddress))
                return withExtendedLifetime(feed) {
                    AudioConverterFillComplexBuffer(converter, { _, packets, data, descriptions, context in
                        let feed = Unmanaged<Feed>.fromOpaque(context!).takeUnretainedValue()
                        guard !feed.given else {
                            packets.pointee = 0
                            return PacketDecoder.drained
                        }
                        feed.given = true
                        data.pointee.mNumberBuffers = 1
                        data.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: feed.data.baseAddress)
                        data.pointee.mBuffers.mDataByteSize = UInt32(feed.data.count)
                        data.pointee.mBuffers.mNumberChannels = 0
                        feed.description.pointee = AudioStreamPacketDescription(
                            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(feed.data.count))
                        descriptions?.pointee = feed.description
                        packets.pointee = 1
                        return noErr
                    }, Unmanaged.passUnretained(feed).toOpaque(), &frames, &list, nil)
                }
            }
        }
        guard status == noErr || status == Self.drained, frames > 0 else {
            AudioConverterReset(converter)
            return nil
        }
        if Int(frames) < stream.framesPerPacket { samples.removeLast((stream.framesPerPacket - Int(frames)) * channels) }
        return samples
    }
}

/// Where the sender's clock is against this Mac's: sender seconds = host seconds + offset.
/// From timing replies when the sender answers them, else from when its sync packets arrive.
struct ClockOffset {
    private var exchanges: [(offset: Double, roundTrip: Double)] = []
    private var arrivals: [Double] = []

    var fromTiming: Bool { !exchanges.isEmpty }

    var value: Double? {
        if let best = exchanges.min(by: { $0.roundTrip < $1.roundTrip }) { return best.offset }
        // A sync packet's time is when it was sent, so the least delayed gives the largest offset.
        return arrivals.max()
    }

    /// A timing reply: our send time, theirs on receiving and replying, and ours on its arrival.
    mutating func exchange(sent: Double, received: Double, replied: Double, arrived: Double) {
        let roundTrip = (arrived - sent) - (replied - received)
        guard roundTrip >= 0, roundTrip < 1 else { return }
        exchanges.append((((received - sent) + (replied - arrived)) / 2, roundTrip))
        if exchanges.count > 8 { exchanges.removeFirst() }
    }

    mutating func sync(senderTime: Double, arrived: Double) {
        arrivals.append(senderTime - arrived)
        if arrivals.count > 8 { arrivals.removeFirst() }
    }
}

/// Plays a stream's packets, each when the sender's clock says, on this Mac's default output.
/// Packets arrive on the network queue; the audio thread takes them from a ring, by RTP timestamp.
final class AirPlayPlayer {
    let stream: AirPlayStream
    /// What the speaker tells the sender its own output adds (RECORD's Audio-Latency), in frames:
    /// the sender takes it off the time it gives in sync packets, so it's added back here. Without
    /// it, sound runs a quarter of a second ahead of video.
    static let addedLatency = 11025
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode!
    private var lock = os_unfair_lock()

    /// 2^18 frames, about 6 s at 44.1 kHz: more than any sender's latency.
    private static let ringFrames = 1 << 18
    private let samples: UnsafeMutablePointer<Float>
    /// The RTP timestamp of the frame held in each slot, and whether it's still to be played.
    private let stamps: UnsafeMutablePointer<UInt32>
    private let waiting: UnsafeMutablePointer<Bool>

    // Shared with the audio thread, under the lock.
    /// The frame the sender says is playing at `anchorTime`, on its clock.
    private var anchor: (rtp: UInt32, time: Double)?
    private var offset = ClockOffset()
    private var offsetValue: Double?
    /// The next frame to play, once started.
    private var next: UInt32?
    private var outputLatency: Double = 0
    private var peak: Float = 0
    private var played = 0
    private var adjustments = 0

    private var configObserver: NSObjectProtocol?

    init(_ stream: AirPlayStream) {
        self.stream = stream
        let count = Self.ringFrames
        samples = .allocate(capacity: count * stream.channels)
        samples.initialize(repeating: 0, count: count * stream.channels)
        stamps = .allocate(capacity: count)
        stamps.initialize(repeating: 0, count: count)
        waiting = .allocate(capacity: count)
        waiting.initialize(repeating: false, count: count)
    }

    deinit {
        stop()
        samples.deallocate()
        stamps.deallocate()
        waiting.deallocate()
    }

    /// The sender's volume, -30 to 0 dB, or -144 for silent. Spread over 48 dB, as -30 dB is
    /// already quiet on a sender's slider but loud from speakers.
    var volume: Double = 0 {
        didSet {
            let gain: Float = volume <= -100 ? 0 : Float(pow(10, max(-30, min(0, volume)) * 1.6 / 20))
            DispatchQueue.main.async { self.source?.volume = gain }
        }
    }

    func start() {
        DispatchQueue.main.async { [self] in
            guard source == nil else { return }
            let format = AVAudioFormat(standardFormatWithSampleRate: Double(stream.sampleRate),
                                       channels: AVAudioChannelCount(stream.channels))!
            source = AVAudioSourceNode(format: format) { [unowned self] _, time, frames, buffers in
                render(time.pointee, Int(frames), UnsafeMutableAudioBufferListPointer(buffers))
                return noErr
            }
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: format)
            let gain = volume
            volume = gain
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                log("airplay: audio output changed")
                self?.startEngine()
            }
            startEngine()
        }
    }

    private func startEngine() {
        engine.prepare()
        do {
            try engine.start()
        } catch {
            return log("airplay: couldn't start audio: \(error.localizedDescription)")
        }
        let latency = engine.outputNode.presentationLatency
        os_unfair_lock_lock(&lock)
        outputLatency = latency
        next = nil
        os_unfair_lock_unlock(&lock)
        log("airplay: playing, output latency \(Int(latency * 1000)) ms")
    }

    func stop() {
        let stopIt = { [self] in
            if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
            configObserver = nil
            engine.stop()
        }
        if Thread.isMainThread { stopIt() } else { DispatchQueue.main.sync(execute: stopIt) }
    }

    // MARK: From the network

    func add(rtp: UInt32, _ interleaved: [Float]) {
        let channels = stream.channels
        let mask = Self.ringFrames - 1
        os_unfair_lock_lock(&lock)
        for frame in 0..<(interleaved.count / channels) {
            let stamp = rtp &+ UInt32(frame)
            let slot = Int(stamp) & mask
            for c in 0..<channels { samples[slot * channels + c] = interleaved[frame * channels + c] }
            stamps[slot] = stamp
            waiting[slot] = true
        }
        os_unfair_lock_unlock(&lock)
    }

    /// The sender's word on timing: `rtp` is the frame it means to be heard at `time`, its clock.
    func sync(rtp: UInt32, time: Double, arrived: Double) {
        os_unfair_lock_lock(&lock)
        anchor = (rtp, time)
        offset.sync(senderTime: time, arrived: arrived)
        offsetValue = offset.value
        os_unfair_lock_unlock(&lock)
    }

    func timing(sent: Double, received: Double, replied: Double, arrived: Double) {
        os_unfair_lock_lock(&lock)
        offset.exchange(sent: sent, received: received, replied: replied, arrived: arrived)
        offsetValue = offset.value
        os_unfair_lock_unlock(&lock)
    }

    /// Paused or skipped: what's buffered is dropped, and playing waits for the next sync.
    func flush() {
        os_unfair_lock_lock(&lock)
        waiting.update(repeating: false, count: Self.ringFrames)
        anchor = nil
        next = nil
        os_unfair_lock_unlock(&lock)
    }

    /// Loudest sample played, and frames played, since the last call; for the log.
    func takeLevels() -> (peak: Float, frames: Int, adjustments: Int, timed: Bool) {
        os_unfair_lock_lock(&lock)
        defer {
            peak = 0
            played = 0
            adjustments = 0
            os_unfair_lock_unlock(&lock)
        }
        return (peak, played, adjustments, offset.fromTiming)
    }

    // MARK: On the audio thread

    private func render(_ time: AudioTimeStamp, _ frames: Int, _ buffers: UnsafeMutableAudioBufferListPointer) {
        let channels = stream.channels
        let mask = Self.ringFrames - 1
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        // The frame that should be heard as this buffer is, on the sender's timeline.
        var start = next
        if let anchor, let offsetValue, time.mFlags.contains(.hostTimeValid) {
            let heard = HostClock.seconds(time.mHostTime) + outputLatency + offsetValue
            let ideal = UInt32(truncatingIfNeeded: Int64(anchor.rtp) - Int64(Self.addedLatency)
                + Int64(((heard - anchor.time) * Double(stream.sampleRate)).rounded()))
            if let current = start {
                let ahead = Int32(bitPattern: current &- ideal)
                // Far out (a skip, or the first sync): jump. Slightly out (clocks drifting): a frame at a time.
                if abs(ahead) > Int32(stream.sampleRate / 20) {
                    start = ideal
                } else if ahead > Int32(stream.sampleRate / 2000) {
                    start = current &- 1
                    adjustments += 1
                } else if ahead < -Int32(stream.sampleRate / 2000) {
                    start = current &+ 1
                    adjustments += 1
                }
            } else {
                start = ideal
            }
        }
        for c in 0..<buffers.count {
            guard let out = buffers[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            out.update(repeating: 0, count: frames)
        }
        guard let first = start else { return }
        var loudest = peak
        for frame in 0..<frames {
            let stamp = first &+ UInt32(frame)
            let slot = Int(stamp) & mask
            // Left in place once played, so stepping back a frame to keep in time repeats it.
            guard waiting[slot], stamps[slot] == stamp else { continue }
            for c in 0..<min(channels, buffers.count) {
                let value = samples[slot * channels + c]
                buffers[c].mData!.assumingMemoryBound(to: Float.self)[frame] = value
                loudest = max(loudest, abs(value))
            }
        }
        peak = loudest
        played += frames
        next = first &+ UInt32(frames)
    }
}
