import FrontAMPlayer
import SwiftUI
import Observation


@MainActor @Observable final class PlayerLyricsController {
    var contentRevision = 0
    let reader: PlayerLyricsStoreAdapter
    init(reader: PlayerLyricsStoreAdapter) { self.reader = reader }
    @ObservationIgnored private var cachedSource: PlayerLyricsSource?
    var source: PlayerLyricsSource {
        if let cachedSource { return cachedSource }
        let reader = reader
        let source = PlayerLyricsSource(revision: { [weak self] in self?.contentRevision ?? 0 },
            load: { id in try await reader.loadPlayerLyrics(trackID: id) },
            importFile: { url, id in try await reader.importFile(url, trackID: id) })
        cachedSource = source
        return source
    }
}

typealias ReferenceLibrary = PlayerLyricsController

actor PlayerLyricsStoreAdapter {
    private let reader: LyricsReader
    private let root: URL
    private var remoteLyrics: (@MainActor @Sendable (String) async throws -> LyricsDocument)?
    func configureRemoteLyrics(_ load: @escaping @MainActor @Sendable (String) async throws -> LyricsDocument) { remoteLyrics = load }
    private let resolve: @MainActor @Sendable (String) -> URL?
    init(storageDirectory: URL, root: URL, resolveAudioURL: @escaping @MainActor @Sendable (String) -> URL?) {
        reader = LyricsReader(storageDirectory: storageDirectory) { $0.playerLyrics.hasDisplayableText }
        self.root = root
        resolve = resolveAudioURL
    }
    func load(trackID: String) async throws -> LyricsDocument {
        try Task.checkCancellation()
        if OnlineSongIdentity.parseOwnerAndSong(trackID) != nil {
            let imported = try await reader.loadImported(songID: trackID)
            try Task.checkCancellation()
            if let imported { return imported }
            if let remoteLyrics {
                let result = try await remoteLyrics(trackID)
                try Task.checkCancellation()
                return result
            }
        }
        guard let audioURL = await resolve(trackID) else { return LyricsDocument() }
        return try await reader.load(songID: trackID, audioURL: audioURL, root: root)
    }
    func loadPlayerLyrics(trackID: String) async throws -> PlayerLyrics {
        let document = try await load(trackID: trackID)
        try Task.checkCancellation()
        return document.playerLyrics
    }
    func importFile(_ url: URL, trackID: String) async throws {
        try await reader.importFile(url, songID: trackID)
    }
}

typealias ReferenceLyricsReader = PlayerLyricsStoreAdapter

extension LyricsDocument {
    @concurrent static func onlineLyrics(original: String, translation: String) async throws -> Self {
        try Task.checkCancellation()
        let document = merge(original: original, translation: translation, source: "网易云音乐")
        try Task.checkCancellation()
        return document
    }
}

extension LyricsDocument {
    var playerLyrics: PlayerLyrics {
        PlayerLyrics(lines: lines.map {
            PlayerLyricLine(id: $0.id, time: $0.time, text: $0.text, translation: $0.translation)
        }, plainText: plainText, source: source)
    }
}
