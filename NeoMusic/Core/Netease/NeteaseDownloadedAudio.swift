// Adapted from NeoDizzy (GPL-3.0); see Resources/DownloadSourceNotices.txt.
import CommonCrypto
import Foundation

nonisolated enum NeteaseDownloadedAudio {
    enum Failure: LocalizedError {
        case damagedContainer, unsupportedAudio
        var errorDescription: String? {
            switch self {
            case .damagedContainer: "NCM 文件损坏或加密格式不受支持，请重新下载"
            case .unsupportedAudio: "音频文件损坏或格式不受支持"
            }
        }
    }

    @concurrent static func prepare(_ source: URL, declaredType: String, staging: URL) async throws -> URL {
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let header = try input.read(upToCount: 8) ?? Data()
        if header != Data("CTENFDAM".utf8) {
            guard let format = audioFormat(header) else {
                let declaredContainer = declaredType.lowercased() == "ncm"
                AppLogger.download.error("download.audio.header_rejected declared_ncm=\(declaredContainer)")
                throw declaredContainer ? Failure.damagedContainer : Failure.unsupportedAudio
            }
            let result = staging.appendingPathComponent(UUID().uuidString).appendingPathExtension(format)
            do {
                try FileManager.default.copyItem(at: source, to: result)
                try Task.checkCancellation()
                return result
            } catch {
                try? FileManager.default.removeItem(at: result)
                AppLogger.failure(AppLogger.download, "download.audio.stage", error: error)
                throw error
            }
        }
        do { return try decrypt(input, staging: staging) }
        catch {
            AppLogger.failure(AppLogger.download, "download.audio.decrypt", error: error)
            throw error
        }
    }

    private static func audioFormat(_ bytes: Data) -> String? {
        if bytes.starts(with: Data("fLaC".utf8)) { return "flac" }
        if bytes.starts(with: Data("ID3".utf8)) ||
            (bytes.count >= 2 && bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0) { return "mp3" }
        return nil
    }

    private static func decrypt(_ input: FileHandle, staging: URL) throws -> URL {
        let size = try input.seekToEnd()
        try input.seek(toOffset: 10)
        func read(_ count: Int) throws -> Data {
            let data = try input.read(upToCount: count) ?? Data()
            guard data.count == count else { throw Failure.damagedContainer }
            return data
        }
        func uint32() throws -> Int {
            let bytes = try read(4)
            return bytes.enumerated().reduce(0) { $0 | Int($1.element) << ($1.offset * 8) }
        }
        func skip(_ count: Int) throws {
            let offset = try input.offset()
            guard offset <= size, UInt64(count) <= size - offset else { throw Failure.damagedContainer }
            try input.seek(toOffset: offset + UInt64(count))
        }
        let keyLength = try uint32()
        guard keyLength > 0, keyLength <= 4096, keyLength % 16 == 0 else { throw Failure.damagedContainer }
        let encrypted = try read(keyLength).map { $0 ^ 0x64 }
        let coreKey = Array("hzHRAmso5kInbaxW".utf8)
        var plain = [UInt8](repeating: 0, count: keyLength + kCCBlockSizeAES128)
        var written = 0
        let capacity = plain.count
        let status = coreKey.withUnsafeBytes { key in
            encrypted.withUnsafeBytes { bytes in
                plain.withUnsafeMutableBytes { output in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            key.baseAddress, key.count, nil, bytes.baseAddress, bytes.count,
                            output.baseAddress, capacity, &written)
                }
            }
        }
        let prefix = Array("neteasecloudmusic".utf8)
        guard status == kCCSuccess, written > prefix.count,
              Array(plain.prefix(prefix.count)) == prefix else { throw Failure.damagedContainer }
        let key = Array(plain[prefix.count..<written])
        var box = Array(UInt8.min...UInt8.max)
        var previous = 0
        for index in 0..<256 {
            let next = (Int(box[index]) + previous + Int(key[index % key.count])) & 255
            box.swapAt(index, next)
            previous = next
        }
        let mask: [UInt8] = (0..<256).map { offset in
            let j = (offset + 1) & 255
            return box[(Int(box[j]) + Int(box[(Int(box[j]) + j) & 255])) & 255]
        }
        try skip(uint32())
        try skip(5)
        let coverCapacity = try uint32()
        let coverLength = try uint32()
        guard coverLength <= coverCapacity else { throw Failure.damagedContainer }
        try skip(coverCapacity)

        let temporary = staging.appendingPathComponent(UUID().uuidString + ".partial")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else { throw Failure.damagedContainer }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let output = try FileHandle(forWritingTo: temporary)
        defer { try? output.close() }

        let doubleMask = mask + mask
        let chunkSize = 256 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        let inFD = input.fileDescriptor
        let outFD = output.fileDescriptor
        var offset = 0
        var format: String?

        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw Failure.damagedContainer
            }
            try doubleMask.withUnsafeBufferPointer { maskBuf in
                guard let maskBase = maskBuf.baseAddress else { throw Failure.damagedContainer }
                while true {
                    try Task.checkCancellation()
                    var bytesRead = 0
                    while true {
                        let n = Darwin.read(inFD, base, chunkSize)
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        bytesRead = n
                        break
                    }
                    if bytesRead == 0 { break }

                    var i = 0
                    let alignedEnd = bytesRead & ~63
                    while i < alignedEnd {
                        let m = (offset + i) & 255
                        let dst = base + i
                        let mPtr = maskBase + m
                        var vec = SIMD64<UInt8>()
                        var mVec = SIMD64<UInt8>()
                        withUnsafeMutableBytes(of: &vec) { _ = memcpy($0.baseAddress!, dst, 64) }
                        withUnsafeMutableBytes(of: &mVec) { _ = memcpy($0.baseAddress!, mPtr, 64) }
                        vec ^= mVec
                        withUnsafeBytes(of: &vec) { _ = memcpy(dst, $0.baseAddress!, 64) }
                        i += 64
                    }
                    while i < bytesRead {
                        base[i] ^= maskBase[(offset + i) & 255]
                        i += 1
                    }

                    if format == nil {
                        let headerData = Data(bytesNoCopy: base, count: min(bytesRead, 8), deallocator: .none)
                        format = audioFormat(headerData)
                        guard format != nil else { throw Failure.unsupportedAudio }
                    }

                    var writtenTotal = 0
                    while writtenTotal < bytesRead {
                        let w = Darwin.write(outFD, base + writtenTotal, bytesRead - writtenTotal)
                        if w < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        writtenTotal += w
                    }
                    offset = (offset + bytesRead) & 255
                }
            }
        }
        guard let format else { throw Failure.damagedContainer }
        try Task.checkCancellation()
        try output.close()
        let result = temporary.deletingPathExtension().appendingPathExtension(format)
        try FileManager.default.moveItem(at: temporary, to: result)
        return result
    }
}
