import CommonCrypto
import Foundation
import Security

/// The RSA key every AirPlay 1 speaker answers with. macOS checks the answer to the challenge in
/// a sender's OPTIONS, and drops a speaker that gives none or a wrong one, so there's no AirPlay 1
/// without it. It's the AirPort Express's own, published in 2011 and used since by shairport,
/// shairport-sync (MIT licence, common.c) and the other open AirPlay speakers.
enum AirPlayKey {
    private static let der = "MIIEpQIBAAKCAQEA59dE8qLieItsH1WgjrcFRKj6eUWqi+bGLOX1HL3U3GhC/j0Qg90u3sG/1CUtwC5vOYvfDmFI6oSFXi5ELabWJmT2dKHzBJKa3k9ok+8t9ucRqMd6DZHJ2YCCLlDRKSKv6kDqnw4UwPdpOMXziC/AMj3Z/lUVX1G7WSHCAWKf1zNS1eLvqr+boEjXuBOitnZ/bDzPHrTOZz0Dew0uowxf/+sG+NCK3eQJVxqcaJ/vEHKIVd2M+5qL71yJQ+87X6oV3eaYvt3zWZYD6z5vYTcrtij2VZ9Zmni/UAaHqn9JdsBWLUEpVviYnhimNVvYFZeCXg/IdTQ+x4IRdiXNv5hEewIDAQABAoIBAQDl8Axy9XfWBLmkzkEiqoSwF0PsmVrPzH9KsnwLGH+QZlvjWd8SWYGN7u1507HvhF5N3drJoVU3O14nDY4TFQAaLlJ9VM35AApXaLyY1ERrN7u9ALKd2LUwYhM7Km539O4yUFYikE2nIPscEsA5ltpxOgUGCY7b7ez5NtD6nL1ZKauw7aNXmVAvmJTcuPxWmoktF3gDJKK2wxZuNGcJE0uFQEG4Z3BrWP7yoNuSK3dii2jmlpPHr0O/KnPQtzI3eguhe0TwUem/eYSdyzMyVx/YpwkzwtYL3sR5k0o9rKQLtvLzfAqdBxBurcizaaA/L0HIgAmOit1GJA2saMxTVPNhAoGBAPfgv1oeZxgxmotiCcMXFEQEWflzhWYTsXrhUIuz5jFua39GLS99ZEErhLdrwj8rDDViRVJ5skOp9zFvlYAHs0xh92ji1E7V/ysnKBfsMrPkk5KSKPrnjndMoPdevWnVkgJ5jxFuNgxkOLMuG9i53B4yMvDTCRiIPMQ++N2iLDaRAoGBAO9v//mU8eVkQaoANf0ZoMjW8CN4xwWA2cSEIHkd9AfFkftuv8oyLDCG3ZAf0vrhrrtkrfa7ef+AUb69DNggq4mHQAYBp7L+k5DKzJrKuO0r+R0YbY9pZD1+/g9dVt91d6LQNepUE/yY2PP5CNoFmjedpLHMOPFdVgqDzDFxU8hLAoGBANDrr7xAJbqBjHVwIzQ4To9pb4BNeqDndk5Qe7fT3+/H1njGaC0/rXE0Qb7q5ySgnsCb3DvAcJyRM9SJ7OKlGt0FMSdJD5KG0XPIpAVNwgpXXH5MDJg09KHeh0kXo+QA6viFBi21y340NonnEfdf54PX4ZGS/Xac1UK+pLkBB+zRAoGAf0AY3H3qKS2lMEI4bzEFoHeK3G895pDaK3TFBVmD7fV0Zhov17fegFPMwOII8MisYm9ZfT2Z0s5Ro3s5rkt+nvLAdfC/PYPKzTLalpGSwomSNYJcB9HNMlmhkGzc1JnLYT4iyUyx6pcZBmCd8bD0iwY/FzcgNDaUmbX9+XDvRA0CgYEAkE7pIPlE71qvfJQgoA9em0gILAuE4Pu13aKiJnfft7hIjbK+5kyb3TysZvoyDnb3HOKvInK7vXbKuU4ISgxB2bB3HcYzQMGsz1qJ2gG0N5hvJpzwwhbhXqFKA4zaaSrw622wDniAK5MlIE0tIAKKP4yxNGjoD2QYjhBGuhvkWKY="

    private static let key: SecKey? = {
        guard let data = Data(base64Encoded: der) else { return nil }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
                                           kSecAttrKeySizeInBits: 2048]
        return SecKeyCreateWithData(data as CFData, attributes as CFDictionary, nil)
    }()

    /// The half a sender has, for tests.
    static var publicKey: SecKey? { key.flatMap(SecKeyCopyPublicKey) }

    /// The Apple-Response header: the challenge, the address the sender reached us on and the
    /// speaker's six-byte ID, zero-padded to 32 bytes, signed with PKCS#1 v1.5 padding and no digest.
    static func response(to challenge: String, localAddress: [UInt8], deviceID: [UInt8]) -> String? {
        guard let key, let challenge = AirPlayStream.base64(challenge), challenge.count <= 16 else { return nil }
        var message = challenge + localAddress + deviceID
        if message.count < 32 { message += Data(count: 32 - message.count) }
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureDigestPKCS1v15Raw, message as CFData, nil) as Data? else { return nil }
        return signature.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// The AES key from an ANNOUNCE's a=rsaaeskey, wrapped with RSA-OAEP (SHA-1).
    static func unwrap(_ wrapped: Data) -> Data? {
        guard let key, let aes = SecKeyCreateDecryptedData(key, .rsaEncryptionOAEPSHA1, wrapped as CFData, nil) as Data?,
              aes.count == 16 else { return nil }
        return aes
    }

    /// A packet's payload, decrypted: AES-128-CBC from the stream's IV every packet, whole blocks
    /// only; any last bytes short of a block are sent in the clear.
    static func decrypt(_ payload: Data, key: Data, iv: Data) -> Data {
        let whole = payload.count / 16 * 16
        guard whole > 0 else { return payload }
        var out = Data(count: whole)
        var moved = 0
        let status = out.withUnsafeMutableBytes { out in
            payload.withUnsafeBytes { input in
                key.withUnsafeBytes { key in
                    iv.withUnsafeBytes { iv in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, key.baseAddress, 16, iv.baseAddress,
                                input.baseAddress, whole, out.baseAddress, whole, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return payload }
        return out + payload.dropFirst(whole)
    }
}
