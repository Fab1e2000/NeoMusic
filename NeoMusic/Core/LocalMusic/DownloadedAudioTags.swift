import AudioTagBridge
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum DownloadedAudioTags {
    struct Metadata: Sendable, Equatable {
        let title: String
        let artist: String
        let album: String
        let albumArtist: String
        let trackNumber: Int
        let discNumber: Int
        var artwork: Data? = nil
        var lyrics: String? = nil
        var provenance: LocalTrackProvenance? = nil
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let tagWritableExtensions: Set<String> = ["flac", "mp3"]

    @concurrent static func write(_ metadata: Metadata, to url: URL) async throws {
        try Task.checkCancellation()
        if tagWritableExtensions.contains(url.pathExtension.lowercased()) {
            var values: [String: [String]] = [:]
            if !metadata.title.isEmpty { values["TITLE"] = [metadata.title] }
            if !metadata.artist.isEmpty { values["ARTIST"] = [metadata.artist] }
            if !metadata.album.isEmpty { values["ALBUM"] = [metadata.album] }
            if !metadata.albumArtist.isEmpty { values["ALBUMARTIST"] = [metadata.albumArtist] }
            if metadata.trackNumber > 0 { values["TRACKNUMBER"] = [String(metadata.trackNumber)] }
            if metadata.discNumber > 0 { values["DISCNUMBER"] = [String(metadata.discNumber)] }
            if let lyrics = metadata.lyrics, !lyrics.isEmpty { values["LYRICS"] = [lyrics] }
            if let provenance = metadata.provenance, !provenance.source.isEmpty {
                values["NEOMUSIC_SOURCE"] = [provenance.source]
                if let ownerID = provenance.ownerID, !ownerID.isEmpty {
                    values["NEOMUSIC_OWNER_ID"] = [ownerID]
                }
                if let songID = provenance.songID, songID > 0 {
                    values["NEOMUSIC_SONG_ID"] = [String(songID)]
                }
            }
            let document: [String: Any] = ["values": values]
            var coverData: Data?
            var coverMime: String?
            if let image = metadata.artwork, image.count <= 20 * 1024 * 1024,
               let source = CGImageSourceCreateWithData(image as CFData, nil),
               CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source) as String?,
               let mime = UTType(type)?.preferredMIMEType, mime.hasPrefix("image/") {
                coverData = image
                coverMime = mime
            }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
            try Task.checkCancellation()
            _ = try url.path.withCString { path in
                try json.withCString { data in
                    if let coverData, let coverMime {
                        return try coverData.withUnsafeBytes { raw in
                            try coverMime.withCString { mime in
                                let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                                return try response(NMTagWriteBinary(path, data, ptr, coverData.count, mime))
                            }
                        }
                    }
                    return try response(NMTagWriteBinary(path, data, nil, 0, nil))
                }
            }
            try Task.checkCancellation()
        }
        try await validate(url)
    }

    @concurrent static func read(_ url: URL) async throws -> Metadata {
        try Task.checkCancellation()
        var coverPtr: UnsafeMutablePointer<UInt8>?
        var coverLength: Int = 0
        defer { if let coverPtr { NMTagFreeBytes(coverPtr) } }
        let result = try url.path.withCString { try response(NMTagReadBinary($0, &coverPtr, &coverLength)) }
        guard let values = result["values"] as? [String: [String]] else {
            throw Failure(message: "音频标签数据无效。")
        }
        func value(_ key: String) -> String { values[key]?.first ?? "" }
        let cover: Data? = if let coverPtr, coverLength > 0 {
            Data(bytes: coverPtr, count: coverLength)
        } else {
            nil
        }
        let lyrics = value("LYRICS")
        let source = value("NEOMUSIC_SOURCE").trimmingCharacters(in: .whitespacesAndNewlines)
        let ownerRaw = value("NEOMUSIC_OWNER_ID").trimmingCharacters(in: .whitespacesAndNewlines)
        let songRaw = value("NEOMUSIC_SONG_ID").trimmingCharacters(in: .whitespacesAndNewlines)
        let provenance: LocalTrackProvenance? = source.isEmpty ? nil : LocalTrackProvenance(
            source: source,
            ownerID: ownerRaw.isEmpty ? nil : ownerRaw,
            songID: Int64(songRaw).flatMap { $0 > 0 ? $0 : nil }
        )
        return Metadata(title: value("TITLE"), artist: value("ARTIST"), album: value("ALBUM"),
                        albumArtist: value("ALBUMARTIST"), trackNumber: LocalAudioMetadataReader.number(value("TRACKNUMBER")),
                        discNumber: LocalAudioMetadataReader.number(value("DISCNUMBER")), artwork: cover,
                        lyrics: lyrics.isEmpty ? nil : lyrics, provenance: provenance)
    }

    private static func response(_ pointer: UnsafeMutablePointer<CChar>?) throws -> [String: Any] {
        guard let pointer else { throw Failure(message: "读取音频标签失败。") }
        defer { NMTagFree(pointer) }
        let data = Data(bytesNoCopy: pointer, count: strlen(pointer), deallocator: .none)
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(message: "音频标签数据无效。")
        }
        if let error = value["error"] as? String { throw Failure(message: error) }
        return value
    }

    private static func validate(_ url: URL) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        async let playableAndDuration = asset.load(.isPlayable, .duration)
        async let tracks = asset.loadTracks(withMediaType: .audio)
        let ((isPlayable, rawDuration), audioTracks) = try await (playableAndDuration, tracks)
        guard isPlayable, !audioTracks.isEmpty else {
            throw Failure(message: "下载的音频文件损坏或无法播放。")
        }
        let duration = rawDuration.seconds
        guard duration.isFinite, duration > 0 else {
            throw Failure(message: "下载的音频文件不完整。")
        }
        try Task.checkCancellation()
    }
}
