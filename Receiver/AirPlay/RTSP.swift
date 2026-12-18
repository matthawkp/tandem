import Foundation

// The RTSP side of AirPlay audio (AirPlay 1, also called RAOP): the requests a sender makes to set up
// and control a stream, and the description of the stream it announces.

enum RTSPError: Error {
    case malformed
}

/// One request from an AirPlay sender: a request line, headers, then Content-Length bytes of body.
struct RTSPRequest {
    var method: String
    var uri: String
    /// Names lowercased.
    var headers: [String: String]
    var body: Data

    subscript(_ name: String) -> String? { headers[name.lowercased()] }

    var bodyText: String { String(decoding: body, as: UTF8.self) }

    /// Takes one whole request off the front of `buffer`, or nil until it's all arrived.
    static func take(from buffer: inout Data) throws -> RTSPRequest? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 64 * 1024 { throw RTSPError.malformed }
            return nil
        }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 3 else { throw RTSPError.malformed }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard (0...(4 << 20)).contains(length) else { throw RTSPError.malformed }
        let bodyStart = end.upperBound
        guard buffer.endIndex - bodyStart >= length else { return nil }
        let body = Data(buffer[bodyStart..<(bodyStart + length)])
        buffer = Data(buffer[(bodyStart + length)...])
        return RTSPRequest(method: String(requestLine[0]), uri: String(requestLine[1]), headers: headers, body: body)
    }

    /// "seq=…;rtptime=…" from RTP-Info, or the like from Transport.
    func parameter(_ name: String, in header: String) -> String? {
        guard let value = self[header] else { return nil }
        for part in value.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == name {
                return pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}

struct RTSPResponse {
    var status = 200
    var headers: [(String, String)] = []
    var body = Data()

    init(_ status: Int = 200, _ headers: [(String, String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    private static let reasons = [200: "OK", 400: "Bad Request", 451: "Unavailable", 453: "Not Enough Bandwidth",
                                  454: "Session Not Found", 456: "Header Field Not Valid for Resource",
                                  500: "Internal Server Error", 501: "Not Implemented"]

    func encoded(cseq: String?) -> Data {
        var text = "RTSP/1.0 \(status) \(Self.reasons[status] ?? "Error")\r\n"
        if let cseq { text += "CSeq: \(cseq)\r\n" }
        text += "Server: AirTunes/105.1\r\n"
        text += "Audio-Jack-Status: connected; type=analog\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "Content-Length: \(body.count)\r\n\r\n"
        return Data(text.utf8) + body
    }
}

/// What a sender announces it will send, from the SDP in its ANNOUNCE.
struct AirPlayStream: Equatable {
    enum Codec: Equatable {
        /// Apple Lossless, with the 11 numbers after the payload type in a=fmtp.
        case alac([Int])
        /// 16-bit big-endian PCM.
        case pcm
    }

    var codec: Codec
    var sampleRate = 44100
    var channels = 2
    var framesPerPacket = 352
    /// AES-128 key for each packet's payload, still wrapped in RSA as it came.
    var wrappedKey: Data?
    var iv: Data?

    var encrypted: Bool { wrappedKey != nil }

    /// Nil for codecs Tandem doesn't take (AAC), which it doesn't offer in the first place.
    init?(sdp: String) {
        var rtpmap: String?
        var fmtp: [Int] = []
        for raw in sdp.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("a=rtpmap:") {
                rtpmap = line.dropFirst("a=rtpmap:".count).split(separator: " ", maxSplits: 1).last.map(String.init)
            } else if line.hasPrefix("a=fmtp:") {
                fmtp = line.dropFirst("a=fmtp:".count).split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Int($0) }
            } else if line.hasPrefix("a=rsaaeskey:") {
                wrappedKey = Self.base64(String(line.dropFirst("a=rsaaeskey:".count)))
            } else if line.hasPrefix("a=aesiv:") {
                iv = Self.base64(String(line.dropFirst("a=aesiv:".count)))
            }
        }
        guard let rtpmap else { return nil }
        if rtpmap.hasPrefix("AppleLossless") {
            // 96 352 0 16 40 10 14 2 255 0 0 44100: payload type, then the ALAC configuration.
            guard fmtp.count >= 12 else { return nil }
            codec = .alac(Array(fmtp[1...11]))
            framesPerPacket = fmtp[1]
            channels = fmtp[7]
            sampleRate = fmtp[11]
            guard fmtp[3] == 16 else { return nil }
        } else if rtpmap.hasPrefix("L16") {
            // L16/44100/2
            let parts = rtpmap.split(separator: "/")
            codec = .pcm
            if parts.count >= 2, let rate = Int(parts[1]) { sampleRate = rate }
            if parts.count >= 3, let count = Int(parts[2]) { channels = count }
        } else {
            return nil
        }
        guard (8000...96000).contains(sampleRate), (1...2).contains(channels), (1...8192).contains(framesPerPacket) else { return nil }
    }

    /// Senders leave off the padding.
    static func base64(_ text: String) -> Data? {
        var text = text.trimmingCharacters(in: .whitespaces)
        while text.count % 4 != 0 { text += "=" }
        return Data(base64Encoded: text)
    }
}
