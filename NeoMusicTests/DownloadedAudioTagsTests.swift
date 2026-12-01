import Foundation
import UIKit
import XCTest
@testable import NeoMusic

@MainActor
final class DownloadedAudioTagsTests: XCTestCase {
    private func directory() throws -> URL {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testWritesChineseMetadataCoverAndLyricsWithoutChangingAudioPayload() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cover = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }.pngData())
        let metadata = DownloadedAudioTags.Metadata(title: "下载歌曲", artist: "歌手甲 / 歌手乙", album: "测试专辑",
            albumArtist: "专辑艺人", trackNumber: 7, discNumber: 2, artwork: cover,
            lyrics: "[00:00.00]原文\n[00:00.00]译文")
        for format in ["mp3", "flac"] {
            let source = root.appendingPathComponent("download-\(format).ncm")
            try NeteaseDownloadedAudioTests.fixture("audio-ncm-\(format)", extension: "ncm").write(to: source)
            let staged = try await NeteaseDownloadedAudio.prepare(source, declaredType: "ncm", staging: root)
            let originalPayload = try audioPayload(Data(contentsOf: staged), format: format)
            try await DownloadedAudioTags.write(metadata, to: staged)
            let readback = try await DownloadedAudioTags.read(staged)
            XCTAssertEqual(readback, metadata)
            XCTAssertEqual(try audioPayload(Data(contentsOf: staged), format: format), originalPayload)
        }
    }

    func testEmbeddedPictureMIMEMatchesJPEGPNGAndWebPBytesInBothContainers() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = try image(.green)
        let jpeg = try XCTUnwrap(UIImage(data: png)?.jpegData(compressionQuality: 0.85))
        let webp = try XCTUnwrap(Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"))
        for format in ["mp3", "flac"] {
            let url = directory.appendingPathComponent("audio." + format)
            try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: format).write(to: url)
            for (bytes, mime) in [(jpeg, "image/jpeg"), (png, "image/png"), (webp, "image/webp")] {
                let metadata = DownloadedAudioTags.Metadata(title: "Song", artist: "Artist", album: "Album",
                    albumArtist: "Artist", trackNumber: 1, discNumber: 1, artwork: bytes)
                try await DownloadedAudioTags.write(metadata, to: url)
                let tagged = try Data(contentsOf: url)
                let picture = try XCTUnwrap(try pictureRanges(in: tagged, format: format).first { tagged[$0.type] == 3 })
                let mimeBytes = Data(mime.utf8)
                if format == "mp3" {
                    XCTAssertEqual(tagged[(picture.frame.lowerBound + 11)..<(picture.type - 1)], mimeBytes)
                } else {
                    let lengthBytes = tagged[(picture.type + 1)..<(picture.type + 5)]
                    let length = lengthBytes.reduce(0) { ($0 << 8) | Int($1) }
                    XCTAssertEqual(tagged[(picture.type + 5)..<(picture.type + 5 + length)], mimeBytes)
                }
                let readback = try await DownloadedAudioTags.read(url)
                XCTAssertEqual(readback.artwork, bytes)
            }
        }
    }

    func testMissingOptionalMetadataPreservesExistingCoverAndLyrics() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        for format in ["mp3", "flac"] {
            let staged = root.appendingPathComponent("audio.\(format)")
            try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: format).write(to: staged)
            let original = try await DownloadedAudioTags.read(staged)
            let metadata = DownloadedAudioTags.Metadata(title: "新标题", artist: "艺人", album: "专辑", albumArtist: "艺人", trackNumber: 1, discNumber: 1)
            try await DownloadedAudioTags.write(metadata, to: staged)
            let updated = try await DownloadedAudioTags.read(staged)
            XCTAssertEqual(updated.title, "新标题")
            XCTAssertEqual(updated.artwork, original.artwork)
            XCTAssertEqual(updated.lyrics, original.lyrics)
        }
    }

    func testWritingFrontCoverPreservesEveryNonFrontPictureInMP3AndFLAC() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let originalCover = try image(.blue)
        let newCover = try image(.green)
        for format in ["mp3", "flac"] {
            let url = root.appendingPathComponent("audio.\(format)")
            try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: format).write(to: url)
            var metadata = DownloadedAudioTags.Metadata(title: "标题", artist: "艺人", album: "专辑",
                albumArtist: "艺人", trackNumber: 1, discNumber: 1, artwork: originalCover)
            try await DownloadedAudioTags.write(metadata, to: url)
            let tagged = try Data(contentsOf: url)
            let pictures = try pictureRanges(in: tagged, format: format)
            let front = try XCTUnwrap(pictures.first(where: { tagged[$0.type] == 3 }))

            for includesOldFront in [false, true] {
                var source = tagged
                var back = tagged.subdata(in: front.frame)
                var artist = back
                let relativeType = front.type - front.frame.lowerBound
                if format == "flac" {
                    back[0] &= 0x7f // These two blocks precede an existing block.
                    artist[0] &= 0x7f
                    back[front.frame.count - 1] ^= 0x01
                    artist[front.frame.count - 1] ^= 0x02
                }
                back[relativeType] = 4
                artist[relativeType] = 8
                if !includesOldFront { source[front.type] = 6 }
                source.insert(contentsOf: back + artist, at: front.frame.lowerBound)
                if format == "mp3" {
                    let size = syncSafeSize(source[6..<10]) + back.count + artist.count
                    source.replaceSubrange(6..<10, with: [21, 14, 7, 0].map { UInt8((size >> $0) & 0x7f) })
                }
                let expectedNonFront = try nonFrontPictures(in: source, format: format)
                XCTAssertGreaterThanOrEqual(expectedNonFront.count, includesOldFront ? 2 : 3)
                try source.write(to: url)

                metadata.artwork = newCover
                try await DownloadedAudioTags.write(metadata, to: url)
                let written = try Data(contentsOf: url)
                let updated = try await DownloadedAudioTags.read(url)
                XCTAssertEqual(updated.artwork, newCover, format)
                XCTAssertEqual(try pictureRanges(in: written, format: format).filter { written[$0.type] == 3 }.count, 1)
                XCTAssertEqual(try nonFrontPictures(in: written, format: format), expectedNonFront, format)
                XCTAssertEqual(try audioPayload(written, format: format), try audioPayload(source, format: format))
            }
        }
    }

    private func image(_ color: UIColor) throws -> Data {
        try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }.pngData())
    }

    private func nonFrontPictures(in bytes: Data, format: String) throws -> [Data] {
        try pictureRanges(in: bytes, format: format).compactMap { record in
            guard bytes[record.type] != 3 else { return nil }
            // Exclude block headers whose last-block bit may change on save.
            return bytes.subdata(in: (record.frame.lowerBound + (format == "flac" ? 4 : 10))..<record.frame.upperBound)
        }
    }

    private func pictureRanges(in bytes: Data, format: String) throws -> [(frame: Range<Int>, type: Int)] {
        var pictures: [(Range<Int>, Int)] = []
        if format == "flac" {
            var offset = 4
            while offset + 4 <= bytes.count {
                let type = bytes[offset]
                let length = bytes[(offset + 1)..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
                let end = offset + 4 + length
                if type & 0x7f == 6 { pictures.append((offset..<end, offset + 7)) }
                if type & 0x80 != 0 { break }
                offset = end
            }
            return pictures
        }

        XCTAssertEqual(Data(bytes.prefix(4)), Data([0x49, 0x44, 0x33, 4]), "TagLib writes ID3v2.4")
        let tagEnd = 10 + syncSafeSize(bytes[6..<10])
        var offset = 10
        while offset + 10 <= tagEnd, bytes[offset] != 0 {
            let size = syncSafeSize(bytes[(offset + 4)..<(offset + 8)])
            let end = offset + 10 + size
            if Data(bytes[offset..<(offset + 4)]) == Data("APIC".utf8) {
                // After the encoding byte and the NUL-terminated MIME string comes the picture type.
                let mimeEnd = try XCTUnwrap(bytes[(offset + 11)..<end].firstIndex(of: 0))
                pictures.append((offset..<end, mimeEnd + 1))
            }
            offset = end
        }
        return pictures
    }

    private func syncSafeSize(_ bytes: Data) -> Int {
        bytes.reduce(0) { ($0 << 7) | Int($1 & 0x7f) }
    }

    func testInvalidOptionalImageDoesNotDiscardPlayableAudio() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let staged = root.appendingPathComponent("audio.flac")
        try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "flac").write(to: staged)
        let before = try await DownloadedAudioTags.read(staged)
        let metadata = DownloadedAudioTags.Metadata(title: "标题", artist: "艺人", album: "专辑", albumArtist: "艺人", trackNumber: 1, discNumber: 1, artwork: Data("network error".utf8))
        try await DownloadedAudioTags.write(metadata, to: staged)
        let after = try await DownloadedAudioTags.read(staged)
        XCTAssertEqual(after.artwork, before.artwork)
        XCTAssertEqual(after.title, "标题")
    }

    func testTruncatedAudioCannotBecomeSuccessfulAfterTagWriting() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = DownloadedAudioTags.Metadata(title: "标题", artist: "艺人", album: "专辑", albumArtist: "艺人", trackNumber: 1, discNumber: 1)
        for format in ["mp3", "flac"] {
            let staged = root.appendingPathComponent("truncated.\(format)")
            let bytes = try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: format).prefix(8)
            try bytes.write(to: staged)
            do { try await DownloadedAudioTags.write(metadata, to: staged); XCTFail("Truncated audio accepted") }
            catch { XCTAssertEqual(try Data(contentsOf: staged), Data(bytes)) }
        }
    }

    func testCancelledTagWriteDoesNotModifyStagedFile() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let staged = root.appendingPathComponent("audio.mp3")
        let original = try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "mp3")
        try original.write(to: staged)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await DownloadedAudioTags.write(.init(title: "new", artist: "a", album: "b", albumArtist: "a", trackNumber: 1, discNumber: 1), to: staged)
        }
        do { try await task.value; XCTFail("Cancelled tag write succeeded") }
        catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: staged), original)
    }

    private func audioPayload(_ bytes: Data, format: String) throws -> Data {
        let value = Array(bytes)
        if format == "flac" {
            var offset = 4
            while offset + 4 <= value.count {
                let last = value[offset] & 0x80 != 0
                let size = Int(value[offset + 1]) << 16 | Int(value[offset + 2]) << 8 | Int(value[offset + 3])
                offset += 4 + size
                if last { return Data(value.dropFirst(offset)) }
            }
            XCTFail("Invalid FLAC metadata blocks")
            return Data()
        }
        var start = 0, end = value.count
        if value.starts(with: Array("ID3".utf8)), value.count >= 10 {
            start = 10 + (6..<10).reduce(0) { ($0 << 7) | Int(value[$1] & 0x7f) }
            if value[5] & 0x10 != 0 { start += 10 }
        }
        if end >= 128, Array(value[(end - 128)..<(end - 125)]) == Array("TAG".utf8) { end -= 128 }
        return Data(value[start..<end])
    }
}
