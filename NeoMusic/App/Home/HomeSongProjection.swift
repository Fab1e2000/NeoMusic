import FrontAMCore
import FrontAMPages
import Observation
import SwiftUI

extension HomeMusicIntegration {
    static func updateRetainedArtwork(in library: PlaylistLibrary, home: NeteaseHomeStore, owner: String,
                                      urls: Set<URL>? = nil, songs: [String: LibrarySongItem] = [:]) {
        guard home.userID.map(String.init) == owner else { return }
        let prefix = "netease-playlist:\(owner):"
        var covers: [String: Artwork] = [:]
        var songImages = songs
        for item in library.playlists where item.sourceOwnerID == owner && item.id.hasPrefix(prefix) {
            guard let number = Int64(item.id.dropFirst(prefix.count)), let detail = home.cachedDetail(id: number) else { continue }
            let isChart = home.isChartPlaylist(id: number, playlist: detail.playlist)
            let playlistMatches = detail.displayArtworkURL(ownerID: home.userID, isChart: isChart).map { urls?.contains($0) != false } == true
            let songMatches = detail.songs.contains { $0.artworkURL.map { urls?.contains($0) != false } == true }
            guard playlistMatches || songMatches else { continue }
            if let radar = RadarPlaylistTheme.match(title: detail.playlist.title, creator: detail.playlist.creator, category: home.officialPlaylistCategory(id: number)) {
                covers[item.id] = RadarPlaylistArtworkStore.cardArtwork(for: radar)
            } else if let remote = detail.displayArtworkURL(ownerID: home.userID, isChart: isChart), urls?.contains(remote) != false {
                if let file = home.cachedArtworkURL(remote: remote) { covers[item.id] = .file(file) }
                else if urls?.contains(remote) == true {
                    covers[item.id] = .deferred(id: "home:\(home.sessionRevision.uuidString):\(remote.absoluteString)", placeholder: .playlist)
                }
            }
            let current = Dictionary(library.songs(in: item.id).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for value in detail.songs {
                guard let remote = value.artworkURL, urls?.contains(remote) != false,
                      var song = current["netease:\(owner):\(value.id)"] else { continue }
                let file = home.cachedArtworkURL(remote: remote)
                guard file != nil || urls?.contains(remote) == true else { continue }
                song.artwork = file.map(Artwork.file) ?? .deferred(id: "home:\(home.sessionRevision.uuidString):\(remote.absoluteString)", placeholder: .missing)
                song.artworkURL = file
                song.artworkData = nil; song.artworkBackdrop = nil
                songImages[song.id] = song
            }
        }
        if !songImages.isEmpty || !covers.isEmpty {
            library.updateArtwork(songs: songImages, playlists: covers)
        }
    }

    func updateLikedSongs() {
        guard let userID = effectiveOwnerID, let home = account.home, let music = account.music,
              home.userID == userID, music.userID == userID else { return }
        let playlist = music.playlists.first { $0.isFavorites && $0.creatorID == userID }
        home.updateLikedSongs(playlistID: playlist?.id, songs: music.likedIDs.compactMap { music.songs[$0] },
                              likedAt: music.likedAt, likedIDs: music.likedIDs,
                              orderedLikedIDs: playlist.flatMap { music.playlistTracks[$0.id] } ?? [])
    }

    static func currentOnlineSongID(
        _ song: LibrarySongItem,
        owner: String?,
        downloadedOnlineSongID: ((String) -> Int64?)? = nil
    ) -> Int64? {
        guard let owner, song.unavailabilityReason == nil else { return nil }
        if song.onlineOwnerID == owner, let id = song.onlineSongID, id > 0 {
            return id
        }
        if song.onlineOwnerID == nil,
           let downloadedID = downloadedOnlineSongID?(song.id),
           downloadedID > 0 {
            return downloadedID
        }
        return nil
    }

    func resolvedOnlineSongID(_ song: LibrarySongItem, owner: String?) -> Int64? {
        Self.currentOnlineSongID(song, owner: owner) { [weak self] id in
            self?.container.catalog.downloadedOnlineSongID?(id)
                ?? self?.account.downloads?.recordedSongID(at: id)
                ?? DownloadMusicIntegration.guestDownloadSongID(id)
        }
    }

    func onlineSongIDForSimilar(_ song: LibrarySongItem) -> Int64? {
        guard song.unavailabilityReason == nil else { return nil }
        if let id = song.onlineSongID, id > 0 {
            if let currentOwner = owner, let songOwner = song.onlineOwnerID, songOwner != currentOwner {
                return nil
            }
            return id
        }
        if let downloadedID = container.catalog.downloadedOnlineSongID?(song.id)
            ?? account.downloads?.recordedSongID(at: song.id)
            ?? DownloadMusicIntegration.guestDownloadSongID(song.id),
           downloadedID > 0 {
            return downloadedID
        }
        for prefix in ["home-guest:", "catalog-guest:", "search-guest:"] where song.id.hasPrefix(prefix) {
            if let guestID = Int64(song.id.dropFirst(prefix.count)), guestID > 0 {
                return guestID
            }
        }
        return nil
    }

    func mapSong(_ song: NeteaseMusicSong) -> LibrarySongItem {
        mapSong(song, cachedCovers: nil)
    }

    func mapSong(_ song: NeteaseMusicSong, cachedCovers: [URL: URL]?) -> LibrarySongItem {
        let item = makeSong(song, cachedCovers: cachedCovers)
        return item.retainingArtwork(from: container.songLibrary.song(id: item.id))
    }

    func makeSong(_ song: NeteaseMusicSong, cachedCovers: [URL: URL]? = nil) -> LibrarySongItem {
        let id = Self.playbackSongID(song.id, ownerID: owner)
        let url = song.artworkURL.flatMap { cachedCovers?[$0] ?? account.home?.cachedArtworkURL(remote: $0) }
        return OnlineSongProjector.makeSong(
            song,
            id: id,
            artwork: artwork(song.artworkURL, placeholder: .missing, cachedCovers: cachedCovers),
            artworkURL: url,
            favorite: account.songFavorite(song.id, owner: owner.flatMap(Int64.init)) ?? .unliked
        )
    }

    static func playbackSongID(_ id: Int64, ownerID: String?) -> String {
        OnlineSongIdentity.format(ownerID: ownerID, guestPrefix: "home-guest", song: id)
    }
}
