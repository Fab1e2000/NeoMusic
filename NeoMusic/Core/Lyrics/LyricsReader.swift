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
        if let values = try? directSidecar.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           values.isRegularFile == true, values.isSymbolicLink != true {
            do {
                var result = try read(directSidecar)
                result.source = "同目录 LRC"
                if !result.isEmpty { return result }
            } catch { sidecarFailure = error }
        } else {
            let stem = canonicalAudio.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
            let candidates = try FileManager.default.contentsOfDirectory(at: canonicalAudio.deletingLastPathComponent(), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                .filter { $0.pathExtension.lowercased() == "lrc" && $0.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping == stem }
                .sorted { $0.path < $1.path }
            for candidate in candidates {
                try Task.checkCancellation()
                let values = try candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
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
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding,
                             userInfo: [NSURLErrorKey: url, NSStringEncodingErrorKey: String.Encoding.utf8.rawValue])
        }
        try Task.checkCancellation()
        let document = LyricsDocument.decodeStored(text)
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

    private static func decode(_ data: Data) throws -> LyricsDocument {
        if let text = String(data: data, encoding: .utf8) {
            return LyricsDocument.decodeStored(text)
        }
        // UTF-16 can also decode pairs of GB18030 bytes as unrelated characters.
        // Keep UTF-16 timestamps (which contain NUL bytes) on the Unicode path.
        if !data.contains(0), let text = String(data: data, encoding: gb18030) {
            return LyricsDocument.decodeStored(text)
        }
        guard let text = String(data: data, encoding: .utf16) else { throw Failure.invalidFile }
        return LyricsDocument.decodeStored(text)
    }
}
