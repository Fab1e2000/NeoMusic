import AVFoundation
import Foundation
import ImageIO

struct LocalTrackProvenance: Codable, Sendable, Equatable, Hashable {
    let source: String
    let ownerID: String?
    let songID: Int64?

    var canonicalOnlineID: String? {
        guard source.lowercased() == "netease",
              let ownerID, !ownerID.isEmpty, ownerID.allSatisfy(\.isNumber),
              let songID, songID > 0 else { return nil }
        return "netease:\(ownerID):\(songID)"
    }
}

struct LocalAudioMetadata: Sendable {
    var title = ""
    var artist = ""
    var album = ""
    var albumArtist = ""
    var trackNumber = 0
    var discNumber = 0
    var year: Int?
    var duration: Double = 0
    var artworkData: Data?
    var provenance: LocalTrackProvenance? = nil
}

enum LocalAudioMetadataReader {
    private static let titleKeys: Set<String> = ["title", "tit2", "©nam"]
    private static let albumKeys: Set<String> = ["album", "talb", "©alb"]
    private static let albumArtistKeys: Set<String> = ["albumartist", "albumartists", "tpe2", "aart"]
    private static let artistKeys: Set<String> = ["artist", "artists", "tpe1", "©art", "author"]
    private static let trackKeys: Set<String> = ["tracknumber", "trck", "trkn"]
    private static let discKeys: Set<String> = ["discnumber", "disk", "tpos"]
    private static let yearKeys: Set<String> = ["date", "year", "tdrc", "tyer", "©day"]
    private static let artworkKeys: Set<String> = ["apic", "covr", "metadatablockpicture"]
    private static let coverBaseNames: Set<String> = ["cover", "folder"]
    private static let coverExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "webp"]
    private static let flacCommentKeys: Set<String> = [
        "ARTIST", "ALBUMARTIST", "ALBUM", "DATE", "YEAR",
        "NEOMUSICSOURCE", "NEOMUSICOWNERID", "NEOMUSICSONGID"
    ]

    static func read(_ url: URL) async throws -> LocalAudioMetadata {
        let asset = AVURLAsset(url: url)
        async let playableAndMeta = asset.load(.isPlayable, .duration, .commonMetadata, .availableMetadataFormats)
        async let audioTracks = asset.loadTracks(withMediaType: .audio)
        let ((isPlayable, rawDuration, commonMetadata, availableFormats), tracks) = try await (playableAndMeta, audioTracks)
        guard isPlayable, !tracks.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var output = LocalAudioMetadata()
        let seconds = rawDuration.seconds
        if seconds.isFinite, seconds > 0 { output.duration = seconds }
        else {
            let audio = try AVAudioFile(forReading: url)
            guard audio.length > 0, audio.processingFormat.sampleRate > 0 else { throw CocoaError(.fileReadCorruptFile) }
            output.duration = Double(audio.length) / audio.processingFormat.sampleRate
        }
        var entries = commonMetadata
        for format in availableFormats {
            try Task.checkCancellation()
            entries += (try? await asset.loadMetadata(for: format)) ?? []
        }
        let sawCustomTextFrame = try await applyMetadata(entries, to: &output)
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        if ext == "flac" {
            let comments = flacComments(url)
            if let values = comments["ARTIST"], !values.isEmpty {
                var credits: [String] = []
                values.forEach { appendCredits($0, to: &credits) }
                output.artist = credits.joined(separator: " / ")
            }
            if let values = comments["ALBUMARTIST"], !values.isEmpty {
                var credits: [String] = []
                values.forEach { appendCredits($0, to: &credits) }
                output.albumArtist = credits.joined(separator: " / ")
            }
            if output.album.isEmpty, let album = comments["ALBUM"]?.first, !album.isEmpty {
                output.album = album
            }
            output.year = (comments["DATE"] ?? comments["YEAR"] ?? []).compactMap(releaseYear).first ?? output.year
            if let source = comments["NEOMUSICSOURCE"]?.first, !source.isEmpty {
                let ownerRaw = comments["NEOMUSICOWNERID"]?.first?.trimmingCharacters(in: .whitespacesAndNewlines)
                let songRaw = comments["NEOMUSICSONGID"]?.first?.trimmingCharacters(in: .whitespacesAndNewlines)
                output.provenance = LocalTrackProvenance(
                    source: source,
                    ownerID: ownerRaw.flatMap { $0.isEmpty ? nil : $0 },
                    songID: songRaw.flatMap(Int64.init).flatMap { $0 > 0 ? $0 : nil }
                )
            }
        } else if ext == "mp3", output.provenance == nil, sawCustomTextFrame {
            if let tags = try? await DownloadedAudioTags.read(url) {
                output.provenance = tags.provenance
            }
        }
        return output
    }

    private static func normalizedKey(_ raw: String) -> (full: String, suffix: String) {
        let lower = raw.lowercased()
        let cleaned = (lower.contains(" ") || lower.contains("_"))
            ? lower.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "")
            : lower
        if let slash = cleaned.lastIndex(of: "/") {
            return (cleaned, String(cleaned[cleaned.index(after: slash)...]))
        }
        return (cleaned, cleaned)
    }

    @discardableResult
    static func applyMetadata(_ entries: [AVMetadataItem], to output: inout LocalAudioMetadata) async throws -> Bool {
        var artists: [String] = []
        var albumArtists: [String] = []
        var sawCustomTextFrame = false
        var provenanceSource: String?
        var provenanceOwner: String?
        var provenanceSongID: Int64?
        for entry in entries {
            try Task.checkCancellation()
            let key1 = entry.identifier.map { normalizedKey($0.rawValue) }
            let key2 = (entry.key as? String).map(normalizedKey)
            func matches(_ values: Set<String>) -> Bool {
                if let key1, values.contains(key1.full) || values.contains(key1.suffix) { return true }
                if let key2, values.contains(key2.full) || values.contains(key2.suffix) { return true }
                return false
            }
            if key1?.suffix == "txxx" || key2?.suffix == "txxx" {
                sawCustomTextFrame = true
                if let info = (entry.extraAttributes?[.info] as? String).map({ normalizedKey($0).full }) {
                    let value = ((try? await entry.load(.stringValue)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty {
                        if info == "neomusicsource" { provenanceSource = value }
                        else if info == "neomusicownerid" { provenanceOwner = value }
                        else if info == "neomusicsongid", let parsed = Int64(value), parsed > 0 { provenanceSongID = parsed }
                    }
                }
            }
            let commonKey = entry.commonKey
            let needsTitle = output.title.isEmpty && (commonKey == .commonKeyTitle || matches(titleKeys))
            let needsAlbum = output.album.isEmpty && (commonKey == .commonKeyAlbumName || matches(albumKeys))
            let isAlbumArtist = matches(albumArtistKeys)
            let isArtist = !isAlbumArtist && (commonKey == .commonKeyArtist || matches(artistKeys))
            let needsTrack = output.trackNumber == 0 && matches(trackKeys)
            let needsDisc = output.discNumber == 0 && matches(discKeys)
            let needsYear = output.year == nil && (commonKey == .commonKeyCreationDate || matches(yearKeys))
            let text = if needsTitle || needsAlbum || isAlbumArtist || isArtist || needsTrack || needsDisc || needsYear {
                ((try? await entry.load(.stringValue)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                ""
            }
            if !text.isEmpty {
                if needsTitle { output.title = text }
                if needsAlbum { output.album = text }
                if isAlbumArtist { appendCredits(text, to: &albumArtists) }
                if isArtist { appendCredits(text, to: &artists) }
            }
            if needsTrack {
                output.trackNumber = number(text)
                if output.trackNumber == 0, let bytes = try? await entry.load(.dataValue), bytes.count >= 4 {
                    output.trackNumber = Int(bytes[bytes.startIndex + 2]) * 256 + Int(bytes[bytes.startIndex + 3])
                }
            }
            if needsDisc {
                output.discNumber = number(text)
                if output.discNumber == 0, let bytes = try? await entry.load(.dataValue), bytes.count >= 4 {
                    output.discNumber = Int(bytes[bytes.startIndex + 2]) * 256 + Int(bytes[bytes.startIndex + 3])
                }
            }
            if needsYear { output.year = releaseYear(text) }
            if output.artworkData == nil && (commonKey == .commonKeyArtwork || matches(artworkKeys)) {
                if let data = try? await entry.load(.dataValue), validArtwork(data) { output.artworkData = data }
            }
        }
        output.artist = artists.joined(separator: " / ")
        output.albumArtist = albumArtists.joined(separator: " / ")
        if let provenanceSource, !provenanceSource.isEmpty {
            output.provenance = LocalTrackProvenance(
                source: provenanceSource,
                ownerID: provenanceOwner,
                songID: provenanceSongID
            )
        }
        return sawCustomTextFrame
    }

    static func number(_ value: String) -> Int {
        max(0, Int(value.split(separator: "/").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0)
    }

    static func releaseYear(_ value: String) -> Int? {
        let prefix = value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4)
        guard prefix.count == 4, let year = Int(prefix), (1000...9999).contains(year) else { return nil }
        return year
    }

    static func appendCredits(_ value: String, to credits: inout [String]) {
        for part in value.split(separator: "\0") {
            let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && !credits.contains(name) { credits.append(name) }
        }
    }

    static func isCoverCandidate(_ url: URL) -> Bool {
        coverBaseNames.contains(url.deletingPathExtension().lastPathComponent.lowercased())
            && coverExtensions.contains(url.pathExtension.lowercased())
    }

    static func coverArtwork(from candidates: [URL]) -> Data? {
        let ordered = candidates.filter(isCoverCandidate).sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        for url in ordered {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe), validArtwork(data) else { continue }
            return data
        }
        return nil
    }

    static func flacComments(_ url: URL) -> [String: [String]] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [:] }
        defer { try? handle.close() }
        do {
            guard try handle.read(upToCount: 4) == Data([102, 76, 97, 67]) else { return [:] }
            while let header = try handle.read(upToCount: 4), header.count == 4 {
                let length = Int(header[1]) * 65536 + Int(header[2]) * 256 + Int(header[3])
                if header[0] & 127 == 4 {
                    guard length <= 4_194_304, let payload = try handle.read(upToCount: length), payload.count == length else { return [:] }
                    return parseComments(payload)
                }
                if header[0] & 128 != 0 { break }
                try handle.seek(toOffset: handle.offset() + UInt64(length))
            }
        } catch { return [:] }
        return [:]
    }

    static func parseComments(_ payload: Data) -> [String: [String]] {
        payload.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return [:] }
            let total = raw.count
            var cursor = 0
            func readLength() -> Int? {
                guard total - cursor >= 4 else { return nil }
                let value = Int(bytes[cursor]) | (Int(bytes[cursor + 1]) << 8) | (Int(bytes[cursor + 2]) << 16) | (Int(bytes[cursor + 3]) << 24)
                cursor += 4
                return value
            }
            guard let vendorLength = readLength(), vendorLength <= total - cursor else { return [:] }
            cursor += vendorLength
            guard let count = readLength(), count <= (total - cursor) / 4 else { return [:] }
            var result: [String: [String]] = [:]
            for _ in 0..<count {
                guard let length = readLength(), length <= total - cursor else { return [:] }
                let slice = UnsafeBufferPointer(start: bytes + cursor, count: length)
                let entry = String(bytes: slice, encoding: .utf8)
                cursor += length
                guard let entry, let separator = entry.firstIndex(of: "=") else { continue }
                let rawName = entry[..<separator].uppercased()
                let name = (rawName.contains("_") || rawName.contains(" "))
                    ? rawName.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: " ", with: "")
                    : rawName
                if flacCommentKeys.contains(name) {
                    let value = String(entry[entry.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { result[name, default: []].append(value) }
                }
            }
            return result
        }
    }

    static func validArtwork(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }
}
