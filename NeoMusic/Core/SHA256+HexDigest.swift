import CryptoKit
import Foundation

extension SHA256 {
    private static let hexDigits = Array("0123456789abcdef".utf8)

    static func hexDigest(of data: some DataProtocol) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Digest.byteCount * 2)
        for byte in hash(data: data) {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
