import Foundation
import Security

// NCBL v3 interoperability with the desktop event format documented by NeriPlayer PR 865.
// Only single-record uploads are supported. HTTPS and the account session protect credentials.
enum NeteaseClientLog {
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.35"
    static let version = "3.1.35.205293"
    static let osVersion = "Microsoft-Windows-10-Professional-build-19045-64bit"

    static func record(_ entry: NeteasePendingPlaybackReport) throws -> Data {
        let start = entry.seconds == 0
        var fields: [String: Any] = [
            "id": String(entry.songID), "type": "song", "download": entry.downloaded ? 1 : 0,
            "source": entry.sourceType.rawValue, "app_mode": start ? 2 : 1,
            "resource_time": max(entry.totalSeconds ?? 0, entry.seconds),
            "wifi": entry.wifi ? 1 : 0
        ]
        if let source = entry.sourceID, source > 0 { fields["sourceId"] = String(source) }
        if let quality = entry.quality { fields["bitrate_level"] = quality }
        if !start {
            fields["time"] = entry.seconds
            fields["realtime"] = entry.seconds
            fields["end"] = entry.endReason == .playend ? "playend" : "interrupt"
        }
        let action = start ? "_plv" : "_pld"
        var record = Data("\(Int(entry.recordedAt.timeIntervalSince1970))\u{1}\(action)\u{1}".utf8)
        record.append(try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys))
        return record
    }

    static func validate(_ response: Data, file: String) throws {
        struct Receipt: Decodable {
            struct Files: Decodable { let successfiles: [String] }
            let code: Int
            let data: Files?
        }
        let receipt = try JSONDecoder().decode(Receipt.self, from: response)
        guard receipt.code == 200 else { throw NeteaseAccountError.server(receipt.code) }
        guard receipt.data?.successfiles.contains(file) == true else { throw NeteaseAccountError.invalidResponse }
    }

    static func encode(meta: Data, record: Data) throws -> Data {
        var random = [UInt8](repeating: 0, count: 50)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw NeteaseAccountError.requestEncoding
        }
        return try encode(meta: meta, record: record, key: Array(random.prefix(32)),
                          nonce: Array(random[32..<48]), sequence: UInt16(random[48]) | UInt16(random[49]) << 8)
    }

    static func encode(meta: Data, record: Data, key: [UInt8], nonce: [UInt8], sequence: UInt16) throws -> Data {
        guard meta.count <= 65535 - 74, record.count <= 32768 - 12, key.count == 32, nonce.count == 16 else {
            throw NeteaseAccountError.requestEncoding
        }
        var key = key
        key[0] = min(0xa2, key[0])
        let wrapped = try wrap(key)
        // One uncompressed Zstandard block in a single-segment frame.
        var frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
        frame.writeLogInteger(UInt32(record.count))
        let block = UInt32(record.count) << 3 | 1
        frame.append(contentsOf: [UInt8(truncatingIfNeeded: block), UInt8(truncatingIfNeeded: block >> 8), UInt8(block >> 16)])
        frame.append(record)

        var result = Data("NCBL".utf8)
        result.writeLogInteger(UInt32(3))
        result.writeLogInteger(UInt16(74 + meta.count))
        result.append(contentsOf: nonce)
        result.append(contentsOf: wrapped)
        result.writeLogInteger(UInt32(sequence))
        result.writeLogInteger(UInt32(sequence))
        result.writeLogInteger(UInt32(frame.count + 6))
        result.writeLogInteger(UInt16(0x4343))
        result.writeLogInteger(UInt16(meta.count))
        result.append(stream(meta, key: wrapped, nonce: nonce))
        result.writeLogInteger(UInt16(frame.count))
        result.writeLogInteger(UInt32(sequence))
        result.append(stream(frame, key: key, nonce: nonce))
        return result
    }

    private static func wrap(_ key: [UInt8]) throws -> [UInt8] {
        // Service-defined public key, used only for this wire format.
        let der = Data([0x30,0x28,0x02,0x21,0x00,
                        0xfd,0x90,0xbd,0x46,0x6f,0xf9,0xbc,0x8a,0x3f,0xec,0x2f,0xbc,0xf2,0x63,0xb9,0x0d,
                        0x5c,0x56,0x48,0x79,0xfa,0x5d,0x7a,0xab,0x89,0xb3,0x1c,0x1d,0x5c,0xb4,0x13,0x9d,
                        0x02,0x03,0x01,0x00,0x01])
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let publicKey = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
              let wrapped = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionRaw, Data(key) as CFData, nil),
              CFDataGetLength(wrapped) == 32 else { throw NeteaseAccountError.requestEncoding }
        return Array(wrapped as Data)
    }

    // RFC 8439 ChaCha20 with the counter supplied by the NCBL header.
    private static func stream(_ input: Data, key: [UInt8], nonce: [UInt8]) -> Data {
        func words(_ bytes: [UInt8]) -> [UInt32] {
            bytes.withUnsafeBytes { raw in
                stride(from: 0, to: bytes.count, by: 4).map {
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: UInt32.self))
                }
            }
        }
        func rotate(_ x: UInt32, _ n: Int) -> UInt32 { (x << n) | (x >> (32 - n)) }
        func quarter(_ x: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            x[a] &+= x[b]
            x[d] = rotate(x[d] ^ x[a], 16)
            x[c] &+= x[d]
            x[b] = rotate(x[b] ^ x[c], 12)
            x[a] &+= x[b]
            x[d] = rotate(x[d] ^ x[a], 8)
            x[c] &+= x[d]
            x[b] = rotate(x[b] ^ x[c], 7)
        }
        let iv = words(nonce)
        var state = words(Array("expand 32-byte k".utf8)) + words(key) + [iv[3] >> 2] + Array(iv.prefix(3))
        var output = Data()
        for offset in stride(from: 0, to: input.count, by: 64) {
            var x = state
            for _ in 0..<10 {
                for i in 0..<4 { quarter(&x, i, i+4, i+8, i+12) }
                for i in 0..<4 { quarter(&x, i, 4+(i+1)%4, 8+(i+2)%4, 12+(i+3)%4) }
            }
            for i in 0..<16 { x[i] &+= state[i] }
            for j in 0..<min(64, input.count - offset) {
                output.append(input[offset+j] ^ UInt8(truncatingIfNeeded: x[j/4] >> (8*(j%4))))
            }
            state[12] &+= 1
        }
        return output
    }
}

private extension Data {
    mutating func writeLogInteger<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
