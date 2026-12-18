import AudioToolbox
import CommonCrypto
import Security
import XCTest

/// Tandem's AirPlay speaker, short of a sender on the network.
final class AirPlayTests: XCTestCase {
    func testRequestsAreTakenWholeAndOneAtATime() throws {
        let first = "ANNOUNCE rtsp://10.0.0.2/123 RTSP/1.0\r\nCSeq: 2\r\nContent-Type: application/sdp\r\nContent-Length: 5\r\n\r\nv=0\r\n"
        let second = "RECORD rtsp://10.0.0.2/123 RTSP/1.0\r\nCSeq: 3\r\nRTP-Info: seq=1;rtptime=99\r\n\r\n"
        var buffer = Data(first.prefix(40).utf8)
        XCTAssertNil(try RTSPRequest.take(from: &buffer))
        buffer = Data((first + second).utf8)
        let announce = try XCTUnwrap(try RTSPRequest.take(from: &buffer))
        XCTAssertEqual(announce.method, "ANNOUNCE")
        XCTAssertEqual(announce["cseq"], "2")
        XCTAssertEqual(announce.bodyText, "v=0\r\n")
        let record = try XCTUnwrap(try RTSPRequest.take(from: &buffer))
        XCTAssertEqual(record.method, "RECORD")
        XCTAssertEqual(record.parameter("rtptime", in: "RTP-Info"), "99")
        XCTAssertTrue(buffer.isEmpty)
    }

    func testGarbageIsRefused() {
        var buffer = Data("nonsense\r\n\r\n".utf8)
        XCTAssertThrowsError(try RTSPRequest.take(from: &buffer))
        buffer = Data("OPTIONS * RTSP/1.0\r\nContent-Length: -4\r\n\r\n".utf8)
        XCTAssertThrowsError(try RTSPRequest.take(from: &buffer))
    }

    func testResponsesEchoTheSequenceNumber() {
        let text = String(decoding: RTSPResponse(200, [("Session", "1")]).encoded(cseq: "7"), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("RTSP/1.0 200 OK\r\nCSeq: 7\r\n"))
        XCTAssertTrue(text.contains("Session: 1\r\n"))
        XCTAssertTrue(text.hasSuffix("Content-Length: 0\r\n\r\n"))
    }

    /// As macOS 26's Music announces a stream.
    func testAnAppleLosslessAnnouncement() throws {
        let sdp = """
        v=0\r
        o=iTunes 3880450753 0 IN IP4 169.254.71.245\r
        s=iTunes\r
        c=IN IP4 169.254.71.245\r
        t=0 0\r
        m=audio 0 RTP/AVP 96\r
        a=rtpmap:96 AppleLossless\r
        a=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r
        a=rsaaeskey:AAEC\r
        a=aesiv:AAAAAAAAAAAAAAAAAAAAAA\r
        """
        let stream = try XCTUnwrap(AirPlayStream(sdp: sdp))
        XCTAssertEqual(stream.codec, .alac([352, 0, 16, 40, 10, 14, 2, 255, 0, 0, 44100]))
        XCTAssertEqual(stream.framesPerPacket, 352)
        XCTAssertEqual(stream.sampleRate, 44100)
        XCTAssertEqual(stream.channels, 2)
        XCTAssertEqual(stream.wrappedKey, Data([0, 1, 2]))
        XCTAssertEqual(stream.iv, Data(count: 16))
        XCTAssertNil(AirPlayStream(sdp: "a=rtpmap:96 mpeg4-generic/44100/2\r\n"))
        XCTAssertEqual(AirPlayStream(sdp: "a=rtpmap:96 L16/44100/2\r\n")?.codec, .pcm)
    }

    func testWhichMacsHaveTheirOwnReceiver() {
        for model in ["iMac19,1", "iMac20,2", "iMacPro1,1", "MacBookPro15,1", "MacBookAir8,1", "Macmini9,1", "MacPro7,1", "Mac14,2"] {
            XCTAssertTrue(AirPlaySpeaker.hasAirPlayReceiver(model: model), model)
        }
        for model in ["iMac18,3", "iMac17,1", "iMac15,1", "MacBookPro14,3", "MacBookAir7,2", "Macmini8,1", "MacPro6,1", "MacBook10,1"] {
            XCTAssertFalse(AirPlaySpeaker.hasAirPlayReceiver(model: model), model)
        }
    }

    func testTheServiceRecordHasWhatMacOSLooksFor() {
        let record = AirPlaySpeaker.txtRecord
        var entries: [String] = []
        var at = 0
        while at < record.count {
            let length = Int(record[at])
            entries.append(String(decoding: record[(at + 1)...(at + length)], as: UTF8.self))
            at += 1 + length
        }
        // Without ek=1 macOS 26 doesn't list the speaker at all; without et=0,1 its Sound output won't connect.
        for entry in ["ek=1", "et=0,1", "cn=0,1", "ch=2", "sr=44100", "ss=16", "tp=UDP"] { XCTAssertTrue(entries.contains(entry), entry) }
        XCTAssertEqual(AirPlaySpeaker.deviceID.count, 6)
    }

    func testTheChallengeIsAnsweredWithAValidSignature() throws {
        let challenge = Data((0..<16).map { UInt8($0 * 7) })
        let address: [UInt8] = [169, 254, 10, 20]
        let id: [UInt8] = [2, 0x11, 0x22, 0x33, 0x44, 0x55]
        let response = try XCTUnwrap(AirPlayKey.response(to: challenge.base64EncodedString(), localAddress: address, deviceID: id))
        XCTAssertFalse(response.contains("="))
        let signature = try XCTUnwrap(AirPlayStream.base64(response))
        XCTAssertEqual(signature.count, 256)
        let message = challenge + address + id + Data(count: 6)
        XCTAssertEqual(message.count, 32)
        let key = try XCTUnwrap(AirPlayKey.publicKey)
        XCTAssertTrue(SecKeyVerifySignature(key, .rsaSignatureDigestPKCS1v15Raw, message as CFData, signature as CFData, nil))
    }

    /// As a sender wraps a stream's AES key.
    func testAWrappedKeyIsUnwrapped() throws {
        let aes = Data((0..<16).map { UInt8($0 + 100) })
        let key = try XCTUnwrap(AirPlayKey.publicKey)
        let wrapped = try XCTUnwrap(SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, aes as CFData, nil) as Data?)
        XCTAssertEqual(AirPlayKey.unwrap(wrapped), aes)
        XCTAssertNil(AirPlayKey.unwrap(Data(count: 256)))
    }

    func testPacketsAreDecryptedInWholeBlocks() throws {
        let key = Data((0..<16).map { UInt8($0) }), iv = Data((0..<16).map { UInt8(255 - $0) })
        let plain = Data((0..<45).map { UInt8($0 &* 3) })
        var encrypted = Data(count: 32)
        var moved = 0
        _ = encrypted.withUnsafeMutableBytes { out in
            plain.withUnsafeBytes { input in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, k.baseAddress, 16, v.baseAddress,
                        input.baseAddress, 32, out.baseAddress, 32, &moved)
            } } }
        }
        encrypted += plain.suffix(13)
        XCTAssertEqual(AirPlayKey.decrypt(encrypted, key: key, iv: iv), plain)
    }

    /// Encoded by macOS's own ALAC encoder, decoded by the speaker's decoder.
    func testAppleLosslessComesBackTheSame() throws {
        let frames = 352
        let tone = (0..<(frames * 2)).map { Int16(sin(Double($0 / 2) * 0.05 + Double($0 % 2)) * 12000) }
        var pcm = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
            mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var alac = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatAppleLossless,
            mFormatFlags: kAppleLosslessFormatFlag_16BitSourceData, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames),
            mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var encoder: AudioConverterRef?
        XCTAssertEqual(AudioConverterNew(&pcm, &alac, &encoder), noErr)
        let converter = try XCTUnwrap(encoder)
        defer { AudioConverterDispose(converter) }

        final class Feed {
            let bytes: UnsafeMutableRawBufferPointer
            var given = false
            init(_ samples: [Int16]) {
                bytes = .allocate(byteCount: samples.count * 2, alignment: 2)
                samples.withUnsafeBytes { bytes.copyMemory(from: $0) }
            }
            deinit { bytes.deallocate() }
        }
        let feed = Feed(tone)
        var packet = [UInt8](repeating: 0, count: 8192)
        var count: UInt32 = 1
        var description = AudioStreamPacketDescription()
        let status = packet.withUnsafeMutableBytes { out -> OSStatus in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(out.count), mData: out.baseAddress))
            return AudioConverterFillComplexBuffer(converter, { _, packets, data, _, context in
                let feed = Unmanaged<Feed>.fromOpaque(context!).takeUnretainedValue()
                guard !feed.given else { packets.pointee = 0; return 1 }
                feed.given = true
                data.pointee.mNumberBuffers = 1
                data.pointee.mBuffers = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(feed.bytes.count), mData: feed.bytes.baseAddress)
                packets.pointee = UInt32(feed.bytes.count / 4)
                return noErr
            }, Unmanaged.passUnretained(feed).toOpaque(), &count, &list, &description)
        }
        withExtendedLifetime(feed) {}
        XCTAssertTrue(status == noErr || status == 1, "\(status)")
        XCTAssertEqual(count, 1)
        let encoded = Data(packet.prefix(Int(description.mDataByteSize)))

        let stream = try XCTUnwrap(AirPlayStream(sdp: "a=rtpmap:96 AppleLossless\r\na=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\n"))
        let decoder = try XCTUnwrap(PacketDecoder(stream))
        let decoded = try XCTUnwrap(decoder.decode(encoded))
        XCTAssertEqual(decoded.count, tone.count)
        for (a, b) in zip(decoded, tone) { XCTAssertEqual(a, Float(b) / 32768, accuracy: 1e-6) }
    }
}
