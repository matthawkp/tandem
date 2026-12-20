import AVFoundation
import Foundation
import Network
import os

/// Plays the sound of the Macs this one shows: whatever they play on "Tandem Speakers" arrives
/// over its own connection on the cable (Wire.soundPort) and comes out of this Mac's speakers,
/// about 50 ms later. Each Mac connected gets its own player; their sound mixes.
final class SoundServer {
    private let queue = DispatchQueue(label: "sound", qos: .userInteractive)
    private var listener: NWListener?
    private var players: [ObjectIdentifier: (channel: MessageChannel, player: SoundPlayer)] = [:]

    func start() {
        do {
            let listener = try NWListener(using: Wire.tcpParameters(allowWiFi: false), on: NWEndpoint.Port(rawValue: Wire.soundPort)!)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state { log("sound: listener failed: \(error)") }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            log("sound: couldn't listen: \(error)")
        }
    }

    private func accept(_ connection: NWConnection) {
        guard Wire.cameOverThunderbolt(connection) else {
            log("sound: refused a connection from \(connection.endpoint): not over Thunderbolt")
            return connection.cancel()
        }
        let channel = MessageChannel(connection, queue: queue)
        let player = SoundPlayer()
        let id = ObjectIdentifier(channel)
        channel.onMessage = { kind, body in
            if kind == .sound { player.add(body) }
        }
        channel.onClose = { [weak self] _ in
            guard let self, let entry = self.players.removeValue(forKey: id) else { return }
            entry.player.stop()
            log("sound: \(connection.endpoint) stopped")
        }
        players[id] = (channel, player)
        log("sound: from \(connection.endpoint)")
        channel.start()
    }
}

/// One Mac's sound: kept in a short buffer that soaks up the gaps between pieces arriving, and
/// played from it. The two Macs' clocks drift apart by a few frames a second, so the buffer is
/// held near its target by now and then skipping or repeating a single frame, which can't be heard.
final class SoundPlayer {
    /// How much is buffered before playing starts, and kept on average after.
    static let target = 0.025
    /// How far the average may stray from the target before a frame is skipped or repeated.
    static let leeway = 0.008

    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private var lock = os_unfair_lock()

    private static let capacity = 1 << 16      // frames, over a second
    private let ring: UnsafeMutablePointer<Float>
    // Under the lock.
    private var sampleRate = 0
    private var channels = 2
    private var written = 0
    private var read = 0
    private var playing = false
    private var level: Double = 0
    private var underruns = 0
    private var adjustments = 0
    private var stopped = false
    private var lastReport = DispatchTime.now()

    init() {
        ring = .allocate(capacity: Self.capacity * 2)
        ring.initialize(repeating: 0, count: Self.capacity * 2)
    }

    deinit {
        ring.deallocate()
    }

    /// A piece from the network: u32 sample rate, u32 channels, interleaved Float32.
    func add(_ body: Data) {
        guard body.count >= 8 else { return }
        let rate = Int(body.readLE(UInt32.self, at: 0))
        let count = Int(body.readLE(UInt32.self, at: 4))
        guard (8000...192_000).contains(rate), count == 2 else { return }
        let frames = (body.count - 8) / 8
        os_unfair_lock_lock(&lock)
        if stopped { return os_unfair_lock_unlock(&lock) }
        let starting = rate != sampleRate
        if starting {
            sampleRate = rate
            written = 0
            read = 0
            playing = false
        }
        body.withUnsafeBytes { raw in
            let samples = raw.baseAddress!.advanced(by: 8).assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                let slot = (written + i) & (Self.capacity - 1)
                ring[slot * 2] = samples[i * 2]
                ring[slot * 2 + 1] = samples[i * 2 + 1]
            }
        }
        written += frames
        // Far behind (the output stalled): drop the oldest rather than play stale sound.
        if written - read > Self.capacity / 2 {
            read = written - Int(Double(rate) * Self.target)
        }
        let report = DispatchTime.now().uptimeNanoseconds - lastReport.uptimeNanoseconds > 60_000_000_000
        let stats = (underruns, adjustments, written - read)
        if report {
            lastReport = .now()
            underruns = 0
            adjustments = 0
        }
        os_unfair_lock_unlock(&lock)
        if starting { start(rate: rate) }
        if report {
            log("sound: last minute \(stats.0) gaps (pauses or underruns), \(stats.1) frames nudged, \(stats.2 * 1000 / rate) ms buffered")
        }
    }

    private func start(rate: Int) {
        DispatchQueue.main.async { [self] in
            if let source {
                engine.stop()
                engine.detach(source)
            }
            let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!
            let source = AVAudioSourceNode(format: format) { [unowned self] _, _, frames, buffers in
                render(Int(frames), UnsafeMutableAudioBufferListPointer(buffers))
                return noErr
            }
            self.source = source
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: format)
            if configObserver == nil {
                configObserver = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                    log("sound: this Mac's sound output changed")
                    self?.startEngine()
                }
            }
            startEngine()
        }
    }

    private func startEngine() {
        engine.prepare()
        do {
            try engine.start()
            log("sound: playing, output latency \(Int(engine.outputNode.presentationLatency * 1000)) ms")
        } catch {
            log("sound: couldn't start: \(error.localizedDescription)")
        }
    }

    func stop() {
        os_unfair_lock_lock(&lock)
        stopped = true
        os_unfair_lock_unlock(&lock)
        DispatchQueue.main.async { [self] in
            if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
            configObserver = nil
            engine.stop()
        }
    }

    // MARK: On the audio thread

    private func render(_ frames: Int, _ buffers: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let rate = Double(max(sampleRate, 1))
        let target = rate * Self.target
        var fill = written - read
        if !playing && Double(fill) >= target {
            // Start at the target, not with whatever piled up before the output was going.
            read = written - Int(target)
            playing = true
            level = target
            fill = written - read
        }
        let left = buffers.count > 0 ? buffers[0].mData?.assumingMemoryBound(to: Float.self) : nil
        let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : left
        guard playing, let left, let right else {
            left?.update(repeating: 0, count: frames)
            if right != left { right?.update(repeating: 0, count: frames) }
            return
        }
        // Follow the average fill, about a second's worth, and keep it near the target.
        level += (Double(fill) - level) * 0.01
        if level > target + rate * Self.leeway, fill > frames {
            read += 1
            level -= 1
            adjustments += 1
        } else if level < target - rate * Self.leeway, read > written - Self.capacity + 1, read > 0 {
            read -= 1
            level += 1
            adjustments += 1
        }
        for i in 0..<frames {
            if read < written {
                let slot = read & (Self.capacity - 1)
                left[i] = ring[slot * 2]
                right[i] = ring[slot * 2 + 1]
                read += 1
            } else {
                left[i] = 0
                right[i] = 0
                playing = false
            }
        }
        if !playing { underruns += 1 }
    }
}
