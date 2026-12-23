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
        let header = try input.read(upToCount: 64) ?? Data()
        if !header.starts(with: Data("CTENFDAM".utf8)) {
            guard let format = try sniffFileAudioFormat(input: input, initialHeader: header) else {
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

    private static func id3v2TotalLength(_ bytes: Data) -> Int? {
        guard bytes.starts(with: Data("ID3".utf8)) else { return nil }
        guard bytes.count >= 10 else { return 0 }
        let base = bytes.startIndex
        guard bytes[base + 3] < 0xFF, bytes[base + 4] < 0xFF,
              (bytes[base + 6] & 0x80) == 0, (bytes[base + 7] & 0x80) == 0,
              (bytes[base + 8] & 0x80) == 0, (bytes[base + 9] & 0x80) == 0 else {
            return 0
        }
        let payload = (Int(bytes[base + 6]) << 21)
            | (Int(bytes[base + 7]) << 14)
            | (Int(bytes[base + 8]) << 7)
            | Int(bytes[base + 9])
        let footer = (bytes[base + 5] & 0x10) != 0 ? 10 : 0
        return 10 + payload + footer
    }

    private static func rawMagicFormat(_ bytes: Data) -> String? {
        guard !bytes.isEmpty else { return nil }
        var slice = bytes
        var skippedPadding = 0
        while slice.first == 0x00, skippedPadding < 64, slice.count > 4 {
            slice = slice.dropFirst()
            skippedPadding += 1
        }
        let s = slice.startIndex
        if slice.starts(with: Data("fLaC".utf8)) { return "flac" }
        if slice.count >= 8, slice[s + 4 ..< s + 8] == Data("ftyp".utf8) { return "m4a" }
        if slice.count >= 12, slice.starts(with: Data("RIFF".utf8)),
           slice[s + 8 ..< s + 12] == Data("WAVE".utf8) { return "wav" }
        if slice.starts(with: Data("OggS".utf8)) { return "ogg" }
        if slice.count >= 2, slice[s] == 0xFF, (slice[s + 1] & 0xE0) == 0xE0 {
            let b1 = slice[s + 1]
            let versionBits = (b1 >> 3) & 0x03
            let layerBits = (b1 >> 1) & 0x03
            if layerBits == 0 {
                if (b1 & 0xF6) == 0xF0 { return "aac" }
                return nil
            }
            if versionBits != 0x01 {
                return "mp3"
            }
        }
        return nil
    }

    private static func sniffFileAudioFormat(input: FileHandle, initialHeader: Data) throws -> String? {
        if let tagLength = id3v2TotalLength(initialHeader) {
            guard tagLength > 0 else { return "mp3" }
            let fileSize = try input.seekToEnd()
            if UInt64(tagLength) < fileSize {
                try input.seek(toOffset: UInt64(tagLength))
                let afterTag = try input.read(upToCount: 64) ?? Data()
                if let inner = rawMagicFormat(afterTag) {
                    return inner
                }
            }
            return "mp3"
        }
        return rawMagicFormat(initialHeader)
    }

    private static func audioFormat(_ bytes: Data) -> String? {
        if let tagLength = id3v2TotalLength(bytes) {
            guard tagLength > 0 else { return "mp3" }
            if bytes.count > tagLength {
                let tail = bytes.dropFirst(tagLength)
                if let inner = rawMagicFormat(Data(tail)) {
                    return inner
                }
            }
            return "mp3"
        }
        return rawMagicFormat(bytes)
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
        let coreKey = Data("hzHRAmso5kInbaxW".utf8)
        guard let plain = NeteaseAES.crypt(Data(encrypted), key: coreKey, operation: CCOperation(kCCDecrypt)) else {
            throw Failure.damagedContainer
        }
        let prefix = Data("neteasecloudmusic".utf8)
        guard plain.count > prefix.count, plain.starts(with: prefix) else { throw Failure.damagedContainer }
        let key = Array(plain.dropFirst(prefix.count))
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
        if coverCapacity > 0 {
            guard coverLength >= 0, coverLength <= coverCapacity else { throw Failure.damagedContainer }
            try skip(coverCapacity)
        } else if coverLength > 0 {
            try skip(coverLength)
        }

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
        var totalDecrypted = 0
        var pendingID3EndOffset: Int?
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
                        if let id3End = pendingID3EndOffset {
                            if totalDecrypted + bytesRead > id3End {
                                let localStart = max(0, id3End - totalDecrypted)
                                let tailCount = min(64, bytesRead - localStart)
                                let tailData = Data(bytesNoCopy: base + localStart, count: tailCount, deallocator: .none)
                                format = rawMagicFormat(tailData) ?? "mp3"
                                pendingID3EndOffset = nil
                            }
                        } else {
                            let headerData = Data(bytesNoCopy: base, count: bytesRead, deallocator: .none)
                            if let tagLen = id3v2TotalLength(headerData), tagLen >= bytesRead {
                                pendingID3EndOffset = tagLen
                            } else {
                                format = audioFormat(headerData)
                                guard format != nil else { throw Failure.unsupportedAudio }
                            }
                        }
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
                    totalDecrypted += bytesRead
                    offset = (offset + bytesRead) & 255
                }
            }
        }
        if format == nil, pendingID3EndOffset != nil, totalDecrypted > 0 {
            format = "mp3"
        }
        guard let format else { throw Failure.damagedContainer }
        try Task.checkCancellation()
        try output.close()
        let result = temporary.deletingPathExtension().appendingPathExtension(format)
        try FileManager.default.moveItem(at: temporary, to: result)
        return result
    }
}
