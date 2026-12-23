import AVFoundation
import CryptoKit
import Foundation

actor LyricsReader {
    enum Failure: LocalizedError {
        case invalidFile, outsideLibrary

        var errorDescription: String? {
            switch self {
            case .invalidFile: "文件无法读取，或没有可显示的歌词。"
            case .outsideLibrary: "音频文件已不在资料库中。"
            }
        }
    }
    private let storageDirectory: URL
    private let acceptsImportedLyrics: @Sendable (LyricsDocument) -> Bool

    init(storageDirectory: URL, acceptsImportedLyrics: @escaping @Sendable (LyricsDocument) -> Bool = { !$0.isEmpty }) {
        self.storageDirectory = storageDirectory
        self.acceptsImportedLyrics = acceptsImportedLyrics
    }

    func load(songID: String, audioURL: URL, root: URL) async throws -> LyricsDocument {
        try Task.checkCancellation()
        var importedFailure: Error?
        do {
            if let imported = try loadImported(songID: songID) { return imported }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            importedFailure = error
        }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let canonicalAudio = audioURL.resolvingSymlinksInPath().standardizedFileURL
        guard canonicalAudio.pathComponents.starts(with: canonicalRoot), canonicalAudio.pathComponents.count > canonicalRoot.count else { throw Failure.outsideLibrary }
        let directSidecar = canonicalAudio.deletingPathExtension().appendingPathExtension("lrc")
        var sidecarFailure: Error?
        var checkedDirectPath: String?
        if let values = try? directSidecar.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           values.isRegularFile == true, values.isSymbolicLink != true {
            checkedDirectPath = directSidecar.standardizedFileURL.path
            do {
                var result = try read(directSidecar)
                result.source = "同目录 LRC"
                if !result.isEmpty { return result }
            } catch { sidecarFailure = error }
        }
        let stem = canonicalAudio.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: canonicalAudio.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ) {
            let candidates = entries
                .filter {
                    $0.pathExtension.lowercased() == "lrc"
                        && $0.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping == stem
                        && $0.standardizedFileURL.path != checkedDirectPath
                }
                .sorted { $0.path < $1.path }
            for candidate in candidates {
                try Task.checkCancellation()
                guard let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                do {
                    var result = try read(candidate)
                    result.source = "同目录 LRC"
                    if !result.isEmpty { return result }
                } catch { sidecarFailure = error }
            }
        }
        let asset = AVURLAsset(url: canonicalAudio)
        if let text = try? await asset.load(.lyrics), !text.isEmpty {
            var result = LyricsDocument.decodeStored(text)
            result.source = "内嵌歌词"
            if !result.isEmpty { return result }
        }
        for format in (try? await asset.load(.availableMetadataFormats)) ?? [] {
            for item in (try? await asset.loadMetadata(for: format)) ?? [] {
                try Task.checkCancellation()
                let key = (item.identifier?.rawValue ?? String(describing: item.key)).lowercased()
                guard ["lyrics", "uslt", "©lyr", "%a9lyr"].contains(where: key.contains) else { continue }
                if let text = try? await item.load(.stringValue), !text.isEmpty {
                    var result = LyricsDocument.decodeStored(text)
                    result.source = "内嵌歌词"
                    if !result.isEmpty { return result }
                }
            }
        }
        if ["flac", "mp3"].contains(canonicalAudio.pathExtension.lowercased()),
           let tags = try? await DownloadedAudioTags.read(canonicalAudio),
           let text = tags.lyrics, !text.isEmpty {
            var result = LyricsDocument.decodeStored(text)
            result.source = "内嵌歌词"
            if !result.isEmpty { return result }
        }
        if let failure = sidecarFailure ?? importedFailure { throw failure }
        return LyricsDocument()
    }

    func loadImported(songID: String) throws -> LyricsDocument? {
        try Task.checkCancellation()
        let saved = importedURL(songID)
        guard FileManager.default.fileExists(atPath: saved.path) else { return nil }
        var document = try Self.decode(Self.readBounded(saved))
        guard acceptsImportedLyrics(document) else { return nil }
        document.source = "已导入歌词"
        return document
    }

    func importFile(_ url: URL, songID: String) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Self.readBounded(url)
        guard try acceptsImportedLyrics(Self.decode(data)) else { throw Failure.invalidFile }
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        try data.write(to: importedURL(songID), options: .atomic)
    }

    @concurrent static func loadDownloadedFile(_ url: URL) async throws -> LyricsDocument {
        try Task.checkCancellation()
        let data = try readBounded(url)
        let document: LyricsDocument
        do {
            document = try decode(data)
        } catch {
            throw CocoaError(.fileReadInapplicableStringEncoding,
                             userInfo: [NSURLErrorKey: url, NSStringEncodingErrorKey: String.Encoding.utf8.rawValue])
        }
        try Task.checkCancellation()
        return document
    }

    private func importedURL(_ id: String) -> URL {
        let key = SHA256.hexDigest(of: Data(id.utf8))
        return storageDirectory.appendingPathComponent(key).appendingPathExtension("lrc")
    }

    private func read(_ url: URL) throws -> LyricsDocument {
        try Self.decode(Self.readBounded(url))
    }

    private static func readBounded(_ url: URL) throws -> Data {
        let limit = 1_048_576
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure.invalidFile }
        return data
    }

    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))

    private static func detectUTF16EncodingWithoutBOM(_ data: Data) -> String.Encoding {
        var evenZeros = 0
        var oddZeros = 0
        var index = 0
        for byte in data {
            if byte == 0 {
                if index & 1 == 0 { evenZeros += 1 } else { oddZeros += 1 }
            }
            index += 1
        }
        if oddZeros != evenZeros {
            return oddZeros > evenZeros ? .utf16LittleEndian : .utf16BigEndian
        }
        let s = data.startIndex
        var pos = 0
        while pos + 1 < data.count {
            let b0 = data[s + pos]
            let b1 = data[s + pos + 1]
            if (b0 == 0x5B || b0 == 0x0A || b0 == 0x0D) && b1 == 0x00 { return .utf16LittleEndian }
            if b0 == 0x00 && (b1 == 0x5B || b1 == 0x0A || b1 == 0x0D) { return .utf16BigEndian }
            pos += 2
        }
        return .utf16LittleEndian
    }

    private static func decode(_ data: Data) throws -> LyricsDocument {
        guard !data.isEmpty else { return LyricsDocument() }
        let s = data.startIndex
        if data.count >= 3, data[s] == 0xEF, data[s + 1] == 0xBB, data[s + 2] == 0xBF {
            let body = data.dropFirst(3)
            if !body.contains(0), let text = String(data: body, encoding: .utf8) {
                return LyricsDocument.decodeStored(text)
            }
        }
        if data.count >= 2, data[s] == 0xFF, data[s + 1] == 0xFE {
            let body = data.dropFirst(2)
            guard body.count % 2 == 0, let text = String(data: body, encoding: .utf16LittleEndian) else {
                throw Failure.invalidFile
            }
            return LyricsDocument.decodeStored(text)
        }
        if data.count >= 2, data[s] == 0xFE, data[s + 1] == 0xFF {
            let body = data.dropFirst(2)
            guard body.count % 2 == 0, let text = String(data: body, encoding: .utf16BigEndian) else {
                throw Failure.invalidFile
            }
            return LyricsDocument.decodeStored(text)
        }
        if !data.contains(0) {
            if let text = String(data: data, encoding: .utf8) {
                return LyricsDocument.decodeStored(text)
            }
            // UTF-16 can also decode pairs of GB18030 bytes as unrelated characters.
            if let text = String(data: data, encoding: gb18030) {
                return LyricsDocument.decodeStored(text)
            }
        }
        guard data.count >= 2, data.count % 2 == 0 else { throw Failure.invalidFile }
        let utf16Encoding = detectUTF16EncodingWithoutBOM(data)
        guard let text = String(data: data, encoding: utf16Encoding),
              !text.contains("\0") else {
            throw Failure.invalidFile
        }
        return LyricsDocument.decodeStored(text)
    }
}
