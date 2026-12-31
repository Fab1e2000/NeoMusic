import AVFoundation
import CommonCrypto
import Foundation
import XCTest
@testable import NeoMusic

final class NeteaseDownloadedAudioTests: XCTestCase {
    private func directory() throws -> URL {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func fixture(_ name: String, extension ext: String) throws -> Data {
        let bundle = Bundle(for: NeteaseDownloadedAudioTests.self)
        let url = bundle.url(forResource: name, withExtension: ext, subdirectory: "Downloads")
            ?? bundle.url(forResource: name, withExtension: ext)
        return try Data(contentsOf: XCTUnwrap(url, "Missing synthetic download fixture: \(name).\(ext)"))
    }

    func testDecodesBothFormatsAndAcrossChunkBoundariesWithoutChangingSource() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        for kind in ["flac", "mp3", "long"] {
            let source = root.appendingPathComponent("source-\(kind)")
            let encrypted = try Self.fixture("audio-ncm-\(kind)", extension: "ncm")
            try encrypted.write(to: source)
            let output = try await NeteaseDownloadedAudio.prepare(source, declaredType: "flac", staging: root)
            let format = kind == "mp3" ? "mp3" : "flac"
            var expected = try Self.fixture("audio-local-tags", extension: format)
            if kind == "long" { expected.append(contentsOf: (0..<150_003).map { UInt8($0 % 251) }) }
            XCTAssertEqual(output.pathExtension, format)
            XCTAssertEqual(try Data(contentsOf: output), expected)
            XCTAssertEqual(try Data(contentsOf: source), encrypted)
        }

        // Exercise true multi-chunk streaming decryption (> 256 KiB chunkSize, spanning 3 chunks + unaligned tail)
        // as well as NCM v1 cover framing (coverCapacity == 0, coverLength > 0) and ID3v2-prefixed FLAC.
        var multiChunkExpected = try Self.fixture("audio-local-tags", extension: "flac")
        multiChunkExpected.append(contentsOf: (0..<600_013).map { UInt8(($0 * 7 + 13) % 251) })
        XCTAssertGreaterThan(multiChunkExpected.count, 2 * 256 * 1024)
        let multiChunkEncrypted = try Self.makeSyntheticNCM(audio: multiChunkExpected, coverCapacity: 0, coverLength: 137)
        let multiSource = root.appendingPathComponent("source-multichunk-v1.ncm")
        try multiChunkEncrypted.write(to: multiSource)
        let multiOutput = try await NeteaseDownloadedAudio.prepare(multiSource, declaredType: "mp3", staging: root)
        XCTAssertEqual(multiOutput.pathExtension, "flac")
        XCTAssertEqual(try Data(contentsOf: multiOutput), multiChunkExpected)

        let id3PrefixedFLAC = Self.prependID3v2Padding(payloadLength: 300_000, to: try Self.fixture("audio-local-tags", extension: "flac"))
        let id3NcmSource = root.appendingPathComponent("source-id3-flac.ncm")
        try Self.makeSyntheticNCM(audio: id3PrefixedFLAC, coverCapacity: 64, coverLength: 32).write(to: id3NcmSource)
        let id3NcmOutput = try await NeteaseDownloadedAudio.prepare(id3NcmSource, declaredType: "mp3", staging: root)
        XCTAssertEqual(id3NcmOutput.pathExtension, "flac")
        XCTAssertEqual(try Data(contentsOf: id3NcmOutput), id3PrefixedFLAC)
    }

    func testID3v2EndingNear256KiBChunkBoundariesStillSniffsFLAC() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let baseFLAC = try Self.fixture("audio-local-tags", extension: "flac")
        // 10-byte ID3v2 header + 262_132 = 262_142 (2 bytes before 256 KiB chunk boundary 262_144),
        // and 10-byte ID3v2 header + 524_276 = 524_286 (2 bytes before 512 KiB second chunk boundary 524_288).
        for payloadLength in [262_132, 524_276] {
            let wrapped = Self.prependID3v2Padding(payloadLength: payloadLength, to: baseFLAC)
            let source = root.appendingPathComponent("boundary-\(payloadLength).ncm")
            try Self.makeSyntheticNCM(audio: wrapped, coverCapacity: 32, coverLength: 16).write(to: source)
            let output = try await NeteaseDownloadedAudio.prepare(source, declaredType: "mp3", staging: root)
            XCTAssertEqual(output.pathExtension, "flac", "Failed at ID3v2 payloadLength=\(payloadLength)")
            XCTAssertEqual(try Data(contentsOf: output), wrapped)
        }
    }

    private static func prependID3v2Padding(payloadLength: Int, to audio: Data) -> Data {
        let s0 = UInt8((payloadLength >> 21) & 0x7F)
        let s1 = UInt8((payloadLength >> 14) & 0x7F)
        let s2 = UInt8((payloadLength >> 7) & 0x7F)
        let s3 = UInt8(payloadLength & 0x7F)
        var header = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, s0, s1, s2, s3])
        header.append(Data(count: payloadLength))
        header.append(audio)
        return header
    }

    private static func makeSyntheticNCM(audio: Data, coverCapacity: Int, coverLength: Int) throws -> Data {
        func le32(_ value: Int) -> Data {
            var v = UInt32(value).littleEndian
            return Data(bytes: &v, count: 4)
        }
        let rc4Key = Array("NeoMusicMultiChunkKey2026".utf8)
        let keyPlain = Data("neteasecloudmusic".utf8) + Data(rc4Key)
        let coreKey = Data("hzHRAmso5kInbaxW".utf8)
        let encryptedKey = try XCTUnwrap(NeteaseAES.crypt(keyPlain, key: coreKey, operation: CCOperation(kCCEncrypt)))
        let xoredKey = Data(encryptedKey.map { $0 ^ 0x64 })

        var box = Array(UInt8.min...UInt8.max)
        var previous = 0
        for index in 0..<256 {
            let next = (Int(box[index]) + previous + Int(rc4Key[index % rc4Key.count])) & 255
            box.swapAt(index, next)
            previous = next
        }
        let mask: [UInt8] = (0..<256).map { offset in
            let j = (offset + 1) & 255
            return box[(Int(box[j]) + Int(box[(Int(box[j]) + j) & 255])) & 255]
        }

        var container = Data("CTENFDAM".utf8)
        container.append(contentsOf: [0x02, 0x00])
        container.append(le32(xoredKey.count))
        container.append(xoredKey)
        container.append(le32(0)) // meta length
        container.append(Data(count: 5)) // CRC + gap
        container.append(le32(coverCapacity))
        container.append(le32(coverLength))
        let coverSkip = coverCapacity > 0 ? coverCapacity : coverLength
        if coverSkip > 0 {
            container.append(Data(repeating: 0xAA, count: coverSkip))
        }
        var encryptedAudio = Data(count: audio.count)
        encryptedAudio.withUnsafeMutableBytes { dstRaw in
            audio.withUnsafeBytes { srcRaw in
                let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress!
                let src = srcRaw.bindMemory(to: UInt8.self).baseAddress!
                for i in 0..<audio.count {
                    dst[i] = src[i] ^ mask[i & 255]
                }
            }
        }
        container.append(encryptedAudio)
        return container
    }

    func testOrdinaryAudioUsesDetectedFormatAndPreservesBytes() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        for format in ["mp3", "flac"] {
            let source = root.appendingPathComponent("source")
            let bytes = try Self.fixture("audio-local-tags", extension: format)
            try bytes.write(to: source)
            let output = try await NeteaseDownloadedAudio.prepare(source, declaredType: "flac", staging: root)
            XCTAssertEqual(output.pathExtension, format)
            XCTAssertEqual(try Data(contentsOf: output), bytes)
            XCTAssertEqual(try Data(contentsOf: source), bytes)
        }
    }

    func testDownloadedMP3AndFLACRoundTripTagsAfterUnwrapping() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = DownloadedAudioTags.Metadata(
            title: "标题", artist: "艺人", album: "专辑", albumArtist: "专辑艺人",
            trackNumber: 7, discNumber: 2, lyrics: "[00:01] 第一行")
        for format in ["mp3", "flac"] {
            let source = root.appendingPathComponent("source-\(format).ncm")
            let encrypted = try Self.fixture("audio-ncm-\(format)", extension: "ncm")
            try encrypted.write(to: source)
            let output = try await NeteaseDownloadedAudio.prepare(source, declaredType: "ncm", staging: root)
            let original = try await DownloadedAudioTags.read(output)
            try await DownloadedAudioTags.write(metadata, to: output)
            var expected = metadata
            expected.artwork = original.artwork
            let actual = try await DownloadedAudioTags.read(output)
            XCTAssertEqual(actual, expected, format)
            XCTAssertEqual(try Data(contentsOf: source), encrypted)
        }
    }

    func testTruncatedOrCorruptContainerDoesNotLeaveOutput() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let encrypted = try Self.fixture("audio-ncm-flac", extension: "ncm")
        var cases = [0, 8, 12, 30, 64, 90, 114].map { Data(encrypted.prefix($0)) }
        for offset in [10, 14, 114] {
            var corrupt = encrypted
            corrupt[offset] ^= 0xff
            cases.append(corrupt)
        }
        for bytes in cases {
            try bytes.write(to: source)
            do {
                _ = try await NeteaseDownloadedAudio.prepare(source, declaredType: "ncm", staging: root)
                XCTFail("Corrupt container was accepted")
            } catch is NeteaseDownloadedAudio.Failure { }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source"])
            XCTAssertEqual(try Data(contentsOf: source), bytes)
        }
    }

    func testRejectsServerErrorBodyAndUsesHeaderInsteadOfDeclaration() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        for format in ["mp3", "flac", "ncm"] {
            try Data("{\"code\":403}".utf8).write(to: source)
            do {
                _ = try await NeteaseDownloadedAudio.prepare(source, declaredType: format, staging: root)
                XCTFail("Error body was accepted")
            } catch is NeteaseDownloadedAudio.Failure { }
        }
        try Self.fixture("audio-local-tags", extension: "mp3").write(to: source)
        let actual = try await NeteaseDownloadedAudio.prepare(source, declaredType: "ncm", staging: root)
        XCTAssertEqual(actual.pathExtension, "mp3")
        XCTAssertEqual(try Data(contentsOf: actual), try Data(contentsOf: source))
    }

    func testCancelledPreparationCreatesNoFile() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NeteaseDownloadedAudio.prepare(root.appendingPathComponent("missing"), declaredType: "ncm", staging: root)
        }
        do { _ = try await task.value; XCTFail("Cancelled preparation succeeded") }
        catch is CancellationError { }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testDownloadedM4APreservesBoxLength() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cloud.m4a")
        do {
            let file = try AVAudioFile(forWriting: source, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1
            ])
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44100))
            pcm.frameLength = pcm.frameCapacity
            pcm.floatChannelData![0].initialize(repeating: 0, count: Int(pcm.frameLength))
            try file.write(from: pcm)
        }
        let output = try await NeteaseDownloadedAudio.prepare(source, declaredType: "m4a", staging: root)
        XCTAssertEqual(output.pathExtension, "m4a")
        try await DownloadedAudioTags.write(.init(title: "Cloud", artist: "A", album: "EP",
            albumArtist: "A", trackNumber: 1, discNumber: 1), to: output)
    }

    func testDownloadedWAVSkipsTagWriteAndPassesValidation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("cloud-upload.wav"), seconds: 2)
        let output = try await NeteaseDownloadedAudio.prepare(source, declaredType: "wav", staging: root)
        XCTAssertEqual(output.pathExtension, "wav")
        let metadata = DownloadedAudioTags.Metadata(
            title: "云盘歌曲", artist: "艺人", album: "专辑", albumArtist: "艺人",
            trackNumber: 1, discNumber: 1
        )
        try await DownloadedAudioTags.write(metadata, to: output)
    }
}
