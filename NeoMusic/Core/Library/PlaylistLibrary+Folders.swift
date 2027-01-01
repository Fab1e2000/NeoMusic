import SwiftUI

extension PlaylistLibrary {
    func folder(_ id: String) -> PlaylistFolder? { folders.first { $0.id == id } }
    func folders(in parentID: String?) -> [PlaylistFolder] { folders.filter { $0.parentID == parentID } }
    func playlists(in folderID: String?) -> [LibraryPlaylistItem] { playlists.filter { placement[$0.id] == folderID } }
    func folderID(of playlistID: String) -> String? { placement[playlistID] }

    func playlistCount(in folderID: String) -> Int {
        var count = 0
        for item in playlists where placement[item.id] == folderID { count += 1 }
        return count
    }

    @discardableResult
    func createPlaylist(named name: String, artwork: Artwork, in folderID: String?) -> LibraryPlaylistItem? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let validFolder = folderID.flatMap { id in folders.contains(where: { $0.id == id }) ? id : nil }
        guard !title.isEmpty, localPlaylistReadError == nil, folderID == nil || validFolder != nil else { return nil }
        nextOrder += 1
        let playlist = LibraryPlaylistItem(id: UUID().uuidString, title: title, artwork: artwork,
                                           addedOrder: nextOrder, updatedOrder: nextOrder, addedAt: Date(), updatedAt: Date())
        playlists.append(playlist)
        placement[playlist.id] = validFolder
        persist()
        return playlist
    }

    @discardableResult
    func createFolder(named name: String, in parentID: String?) -> PlaylistFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let validParent = parentID.flatMap { id in folders.contains(where: { $0.id == id }) ? id : nil }
        guard localPlaylistReadError == nil, !trimmed.isEmpty, parentID == nil || validParent != nil else {
            return PlaylistFolder(id: "", name: trimmed, parentID: validParent, addedOrder: nextOrder)
        }
        nextOrder += 1
        let folder = PlaylistFolder(id: UUID().uuidString, name: trimmed, parentID: validParent, addedOrder: nextOrder)
        folders.append(folder)
        persist()
        return folder
    }

    func move(playlistID: String, to folderID: String?) {
        if let folderID, !folders.contains(where: { $0.id == folderID }) { return }
        guard localPlaylistReadError == nil, let item = playlist(playlistID), canChangePreferences(for: item),
              placement[playlistID] != folderID else { return }
        placement[playlistID] = folderID
        if case .downloaded = PlaylistRouteIdentity(playlistID) {
            var preference = downloadedPreferences[playlistID] ?? DownloadedPreference(
                isFavorite: false,
                isPinned: item.isPinned,
                folder: folderID
            )
            preference.folder = folderID
            downloadedPreferences[playlistID] = preference
        }
        recentMove = folderID.map { RecentMove(folderID: $0) }
        persist()
    }

    func consumeRecentMove(_ move: RecentMove) -> PlaylistFolder? {
        guard recentMove == move else { return nil }
        recentMove = nil
        return folder(move.folderID)
    }

    func canDelete(_ playlistID: String) -> Bool {
        guard localPlaylistReadError == nil, let index = indexOfPlaylist(playlistID) else { return false }
        let item = playlists[index]
        return !item.isSystem && !item.isReadOnly
    }

    func canChangePreferences(for item: LibraryPlaylistItem) -> Bool {
        if item.sourceOwnerID != nil { return item.sourceOwnerID == onlineOwnerID && canEditOnlinePreferences }
        return localPlaylistReadError == nil
    }

    func canUnsubscribe(_ playlistID: String) -> Bool {
        guard let index = indexOfPlaylist(playlistID) else { return false }
        return playlists[index].isSubscribed
    }

    /// 资料库里只剩下载记录的歌单（在线列表中已没有对应条目）。
    func canDeleteDownloaded(_ playlistID: String) -> Bool {
        guard downloadHandler?.canRemoveDownloadedPlaylist == true, let index = indexOfPlaylist(playlistID) else { return false }
        return playlists[index].isDownloadedSnapshot
    }

    private func deleteDownloaded(_ id: String) {
        guard canDeleteDownloaded(id), case .downloaded(let number) = PlaylistRouteIdentity(id) else { return }
        downloadedSnapshotItems.removeAll { $0.id == id }
        downloadedContents[id] = nil
        downloadedOnlineAliases[id] = nil
        downloadedPreferences[id] = nil
        playlists.removeAll { $0.id == id }
        placement[id] = nil
        contents[id] = nil
        persist()
        downloadHandler?.removeDownloadedPlaylist(id: number)
    }

    func deletePlaylist(_ id: String) {
        if canDeleteDownloaded(id) {
            deleteDownloaded(id)
            return
        }
        if playlist(id)?.isSubscribed == true {
            onlineService?.unsubscribeOnlinePlaylist(id: id)
            return
        }
        guard canDelete(id) else { return }
        playlists.removeAll { $0.id == id }
        placement[id] = nil
        contents[id] = nil
        pruneOrphanedSongAddedDates()
        persist()
    }

    func deleteFolder(_ id: String) {
        guard localPlaylistReadError == nil else { return }
        let parentByID = Dictionary(folders.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
        var removed: Set<String> = []
        for folder in folders {
            var current: String? = folder.id
            var visited: Set<String> = []
            while let value = current, visited.insert(value).inserted {
                if value == id {
                    removed.insert(folder.id)
                    break
                }
                current = parentByID[value] ?? nil
            }
        }
        let contained = Set(placement.filter { removed.contains($0.value) }.map(\.key))
        playlists.removeAll { contained.contains($0.id) && !$0.isSystem && !$0.isReadOnly }
        let remainingIDs = Set(playlists.map(\.id))
        for playlistID in contained {
            placement[playlistID] = nil
            if !remainingIDs.contains(playlistID) { contents[playlistID] = nil }
        }
        for (playlistID, pref) in downloadedPreferences where pref.folder.map(removed.contains) == true {
            downloadedPreferences[playlistID]?.folder = nil
        }
        for (playlistID, pref) in onlinePreferences where pref.folder.map(removed.contains) == true {
            onlinePreferences[playlistID]?.folder = nil
        }
        folders.removeAll { removed.contains($0.id) }
        pruneOrphanedSongAddedDates()
        persist()
    }

    func renameFolder(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard localPlaylistReadError == nil, !trimmed.isEmpty,
              let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = trimmed
        persist()
    }

    func move(folderID: String, to parentID: String?) {
        if let parentID {
            guard parentID != folderID, folders.contains(where: { $0.id == parentID }) else { return }
        }
        guard localPlaylistReadError == nil,
              let index = folders.firstIndex(where: { $0.id == folderID }),
              folders[index].parentID != parentID,
              !(parentID.map { isDescendant($0, of: folderID) } ?? false) else { return }
        folders[index].parentID = parentID
        persist()
    }

    func isDescendant(_ id: String, of ancestorID: String) -> Bool {
        var current: String? = id
        var visited: Set<String> = []
        while let value = current, visited.insert(value).inserted {
            if value == ancestorID { return true }
            current = folder(value)?.parentID
        }
        return false
    }
}

extension PlaylistLibrary: FrontAMPlaylistSource {
    func canCollectPreview(_ item: LibraryPlaylistItem) -> Bool { item.offersCollection }
}

extension LibraryPlaylistItem {
    var offersCollection: Bool { id.hasPrefix("home:playlist:") && !isInLibrary && !isSubscribed }
}
