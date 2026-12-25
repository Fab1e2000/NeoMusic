import SwiftUI

extension PlaylistLibrary {
    func configureOfflineSongs(_ resolver: @escaping @MainActor (String) -> LibrarySongItem?) {
        offlineSong = resolver
        reconcileOfflineAvailability()
    }

    func reconcileOfflineAvailability() {
        _ = transformContents { song in
            if let offline = offlineSong?(song.id) { return offline }
            if song.isOnline, song.onlineOwnerID != restoredOnlineOwnerID { return LibrarySongItem.unavailable(song.id) }
            return song
        }
    }

    @discardableResult
    private func transformContents(includingReadOnly: Bool = true,
                                   matching predicate: (String) -> Bool = { _ in true },
                                   map: (LibrarySongItem) -> LibrarySongItem) -> (changedAny: Bool, changedLocal: Bool) {
        let readOnlyByID = Dictionary(playlists.map { ($0.id, $0.isReadOnly) }, uniquingKeysWith: { first, _ in first })
        var changedAny = false
        var changedLocal = false
        let keys = Array(contents.keys)
        for id in keys {
            guard predicate(id) else { continue }
            let isReadOnly = readOnlyByID[id] ?? true
            if !includingReadOnly && isReadOnly { continue }
            guard let existing = contents[id] else { continue }
            var updated: [LibrarySongItem]?
            for index in existing.indices {
                let current = existing[index]
                let candidate = map(current)
                if candidate != current {
                    if updated == nil { updated = existing }
                    updated?[index] = candidate
                }
            }
            if let updated {
                contents[id] = updated
                changedAny = true
                if readOnlyByID[id] == false { changedLocal = true }
            }
        }
        return (changedAny, changedLocal)
    }

    func replaceDownloadedPlaylists(items: [LibraryPlaylistItem], songs: [String: [LibrarySongItem]],
                                    onlineAliases: [String: String] = [:]) {
        let oldIDs = Set(downloadedSnapshotItems.map(\.id))
        var seen = Set<String>()
        downloadedSnapshotItems = items.filter { seen.insert($0.id).inserted }.map { item in
            var item = item
            item.isDownloadedSnapshot = true
            item.isAccountEditable = false
            item.sourceOwnerID = nil
            return item
        }
        downloadedContents = songs
        downloadedOnlineAliases = onlineAliases
        for id in oldIDs where !seen.contains(id) {
            contents[id] = nil
            placement[id] = nil
        }
        let base = playlists.filter { !oldIDs.contains($0.id) && !$0.isDownloadedSnapshot }
        publishDownloadedPlaylists(onto: base)
    }

    func publishDownloadedPlaylists(onto base: [LibraryPlaylistItem]) {
        let onlineIDs = Set(base.filter { $0.sourceOwnerID != nil || ($0.id == "favorites" && onlineOwnerID != nil) }.map(\.id))
        let visible = downloadedSnapshotItems.filter { item in
            guard let alias = downloadedOnlineAliases[item.id] else { return true }
            return !onlineIDs.contains(alias)
        }
        let updated = base + visible
        if playlists != updated { playlists = updated }
        let validFolderIDs = Set(folders.map(\.id))
        let visibleIDs = Set(visible.map(\.id))
        var nextPlacement = placement
        for id in downloadedSnapshotItems.map(\.id) where !visibleIDs.contains(id) {
            nextPlacement[id] = nil
        }
        for item in visible {
            if let folder = downloadedPreferences[item.id]?.folder, validFolderIDs.contains(folder) {
                nextPlacement[item.id] = folder
            } else {
                nextPlacement[item.id] = nil
            }
        }
        if placement != nextPlacement { placement = nextPlacement }
        for item in downloadedSnapshotItems {
            let values = downloadedContents[item.id, default: []]
            if contents[item.id] != values { contents[item.id] = values }
        }
    }

    func setOnlineHasMore(_ id: String, _ hasMore: Bool, totalCount: Int? = nil) {
        if hasMore { if !onlineHasMore.contains(id) { onlineHasMore.insert(id) } }
        else if onlineHasMore.contains(id) { onlineHasMore.remove(id) }
        if let totalCount, onlineTrackCounts[id] != totalCount { onlineTrackCounts[id] = totalCount }
    }

    func prepareCompleteCollection(_ id: String) async -> Bool {
        guard onlineHasMore.contains(id) else { return true }
        guard let completeOnlinePlaylist else { return false }
        let owner = onlineOwnerID
        let sourceOwner = playlist(id)?.sourceOwnerID
        let completed = await completeOnlinePlaylist(id)
        return completed && !Task.isCancelled && onlineOwnerID == owner
            && playlist(id)?.sourceOwnerID == sourceOwner && !onlineHasMore.contains(id)
    }

    func hasReceivedPlaylistDetail(for id: String) -> Bool {
        receivedPlaylistDetails.contains(id)
    }

    func isAwaitingInitialOnlineDetail(for item: LibraryPlaylistItem) -> Bool {
        item.isReadOnly && !item.isDownloadedSnapshot
            && onlineErrors[item.id] == nil && !hasReceivedPlaylistDetail(for: item.id)
    }

    func setPlaylistDetailReceived(_ received: Bool, for id: String) {
        guard receivedPlaylistDetails.contains(id) != received else { return }
        if received { receivedPlaylistDetails.insert(id) }
        else { receivedPlaylistDetails.remove(id) }
    }

    func setExternalCollection(item: LibraryPlaylistItem, songs: [LibrarySongItem], error: String? = nil) {
        guard persistenceURL == nil else { return }
        if let index = playlists.firstIndex(where: { $0.id == item.id }) {
            if playlists[index] != item { playlists[index] = item }
        } else { playlists.append(item) }
        if contents[item.id] != songs { contents[item.id] = songs }
        if onlineErrors[item.id] != error { onlineErrors[item.id] = error }
        if error == nil, !loadedOnlinePlaylistIDs.contains(item.id) { loadedOnlinePlaylistIDs.insert(item.id) }
        else if error != nil, loadedOnlinePlaylistIDs.contains(item.id) { loadedOnlinePlaylistIDs.remove(item.id) }
    }

    func retainOnlinePlaylist(_ item: LibraryPlaylistItem, songs: [LibrarySongItem]) {
        guard let owner = onlineOwnerID, item.sourceOwnerID == owner, canEditOnlinePreferences else { return }
        var artworkFile: URL?
        if case .file(let url) = item.artwork { artworkFile = url }
        let retained = RetainedOnlinePlaylist(title: item.title, subtitle: item.subtitle,
                                             artworkFile: artworkFile, songIDs: songs.map(\.id))
        var preference = onlinePreferences[item.id] ?? OnlinePreference(favorite: item.isFavorite,
            pinned: item.isPinned, folder: nil, firstSeen: item.addedAt ?? Date(), lastPlayed: item.lastPlayedAt)
        preference.retained = retained
        onlinePreferences[item.id] = preference
        if !playlists.contains(where: { $0.id == item.id }) { playlists.append(item) }
        contents[item.id] = songs
        saveOnlinePreferences(force: true)
    }

    func replaceOnlinePlaylists(items: [LibraryPlaylistItem], songs: [String: [LibrarySongItem]], ownerID: String?) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            restoreOnlineIdentity(ownerID: ownerID)
            let sameOwner = onlineOwnerID == ownerID
            let previousItems = sameOwner ? Dictionary(uniqueKeysWithValues: playlists.filter { $0.sourceOwnerID == ownerID && $0.isReadOnly }.map { ($0.id, $0) }) : [:]
            if onlineOwnerID != ownerID {
                saveOnlinePreferences()
                onlinePreferences = [:]
                onlineOwnerID = ownerID
                loadedOnlinePlaylistIDs = []
                receivedPlaylistDetails = []
                loadingPlaylistIDs = []
                onlineErrors = [:]
                onlineHasMore = []
                onlineTrackCounts = [:]
            }
            restoreOnlinePreferencesIfNeeded()
            let removedLocalTracks = pruneRemovedOnlineLocalTracks()
            let oldOnline = Set(playlists.filter { $0.isReadOnly && !$0.isDownloadedSnapshot }.map(\.id))
            var updatedPlacement = placement
            for id in oldOnline { updatedPlacement[id] = nil }
            var updatedPlaylists = playlists.filter { !$0.isReadOnly }
            let discoveredAt = Date()
            var visible = items
            let supplied = Set(items.map(\.id))
            if let ownerID {
                for (id, preference) in onlinePreferences.sorted(by: { $0.key < $1.key }) where !supplied.contains(id) {
                    guard let retained = preference.retained else { continue }
                    let cover: Artwork
                    if let previous = previousItems[id], case .file = previous.artwork { cover = previous.artwork }
                    else { cover = retained.artworkFile.map(Artwork.file) ?? .playlist }
                    visible.append(LibraryPlaylistItem(id: id, title: retained.title, artwork: cover,
                        sourceOwnerID: ownerID, subtitle: retained.subtitle))
                }
            }
            var newOnlineContents: [String: [LibrarySongItem]] = [:]
            var inserted = Set<String>()
            for var item in visible where item.sourceOwnerID == ownerID && ownerID != nil && inserted.insert(item.id).inserted {
                if let preference = onlinePreferences[item.id] {
                    item.addedAt = preference.firstSeen
                    item.lastPlayedAt = preference.lastPlayed
                    item.isFavorite = preference.favorite
                    item.isPinned = preference.pinned
                    if let folder = preference.folder, folders.contains(where: { $0.id == folder }) { updatedPlacement[item.id] = folder }
                }
                if item.addedAt == nil { item.addedAt = discoveredAt }
                updatedPlaylists.append(item)
                let retainedSongs = onlinePreferences[item.id]?.retained.map { retained in
                    (sameOwner ? contents[item.id] : nil) ?? retained.songIDs.map(LibrarySongItem.unavailable)
                }
                newOnlineContents[item.id] = songs[item.id] ?? retainedSongs ?? []
            }
            for id in oldOnline where newOnlineContents[id] == nil {
                contents[id] = nil
            }
            for (id, nextSongs) in newOnlineContents where contents[id] != nextSongs {
                contents[id] = nextSongs
            }
            _ = transformContents(matching: { !oldOnline.contains($0) && newOnlineContents[$0] == nil }) { song in
                if let offline = offlineSong?(song.id) { return offline }
                guard song.isOnline else { return song }
                return song.onlineOwnerID == ownerID ? song : LibrarySongItem.unavailable(song.id)
            }
            if placement != updatedPlacement { placement = updatedPlacement }
            publishDownloadedPlaylists(onto: updatedPlaylists)
            saveOnlinePreferences(force: removedLocalTracks)
            updatePersistenceError()
        }
    }

    func updateSongFavorites(_ replacements: [String: LibrarySongItem]) {
        guard !replacements.isEmpty else { return }
        let result = transformContents { song in
            guard let replacement = replacements[song.id],
                  song.isFavorite != replacement.isFavorite || song.favoriteAddedAt != replacement.favoriteAddedAt else {
                return song
            }
            var updated = song
            updated.isFavorite = replacement.isFavorite
            updated.favoriteAddedAt = replacement.favoriteAddedAt
            return updated
        }
        if result.changedLocal { markRestoredMetadataChanged() }
    }

    func reconcileOnlineSongs(_ songs: [LibrarySongItem], excludingReadOnly: Bool = false) {
        guard !contents.isEmpty else { return }
        var lookup: [String: LibrarySongItem] = [:]
        for song in songs where song.isOnline && song.onlineOwnerID == restoredOnlineOwnerID {
            if lookup[song.id] == nil { lookup[song.id] = song }
        }
        let result = transformContents(includingReadOnly: !excludingReadOnly) { song in
            if let offline = offlineSong?(song.id) { return offline }
            guard song.isOnline else { return song }
            guard song.onlineOwnerID == restoredOnlineOwnerID else { return LibrarySongItem.unavailable(song.id) }
            return lookup[song.id] ?? song
        }
        if result.changedLocal { markRestoredMetadataChanged() }
    }

    func remapSongReferences(_ replacements: [String: LibrarySongItem]) {
        guard !replacements.isEmpty else { return }
        var changedLocalContent = false
        for (id, existing) in contents {
            let updated = existing.map { replacements[$0.id] ?? $0 }
            guard existing != updated else { continue }
            contents[id] = updated
            if playlist(id)?.isReadOnly == false { changedLocalContent = true }
        }
        for (id, existing) in downloadedContents {
            let updated = existing.map { replacements[$0.id] ?? $0 }
            if existing != updated { downloadedContents[id] = updated }
        }
        for (id, replacement) in replacements {
            transferSongAddedDate(from: id, to: replacement.id)
            if savedOnlineSongs[id] != nil {
                savedOnlineSongs.removeValue(forKey: id)
                if replacement.isOnline, replacement != .unavailable(replacement.id) {
                    savedOnlineSongs[replacement.id] = PlaybackSongSnapshot(replacement)
                }
            } else if replacement.isOnline, replacement != .unavailable(replacement.id), changedLocalContent {
                savedOnlineSongs[replacement.id] = PlaybackSongSnapshot(replacement)
            }
        }
        if changedLocalContent { persist() }
    }

    func persistRestoredMetadata() {
        guard restoredMetadataNeedsSave else {
            saveOnlinePreferences()
            return
        }
        persist()
    }

    func markRestoredMetadataChanged() {
        restoredMetadataRevision += 1
        restoredMetadataNeedsSave = true
    }

    func restoreOnlineIdentity(ownerID: String?) {
        guard restoredOnlineOwnerID != ownerID else { return }
        captureReferencedOnlineSongs()
        restoredOnlineOwnerID = ownerID
        for playlist in playlists where !playlist.isReadOnly {
            let current = contents[playlist.id, default: []]
            let updated = current.map { song in
                if let offline = offlineSong?(song.id) { return offline }
                guard song.isOnline else { return song }
                guard let ownerID, song.onlineOwnerID == ownerID else { return LibrarySongItem.unavailable(song.id) }
                return song == LibrarySongItem.unavailable(song.id) ? savedOnlineSongs[song.id]?.song ?? song : song
            }
            if current != updated { contents[playlist.id] = updated }
        }
    }

    func captureReferencedOnlineSongs() {
        let referenced = playlists.filter { !$0.isReadOnly }.flatMap { contents[$0.id, default: []] }.filter(\.isOnline)
        let ids = Set(referenced.map(\.id))
        savedOnlineSongs = savedOnlineSongs.filter { ids.contains($0.key) }
        for song in referenced where song != LibrarySongItem.unavailable(song.id) {
            savedOnlineSongs[song.id] = PlaybackSongSnapshot(song)
        }
    }

    func updateOnlineSongs(playlistID: String, songs: [LibrarySongItem], error: String?, loading: Bool) {
        if playlistID == "favorites" {
            guard onlineOwnerID != nil else { return }
        } else {
            guard playlist(playlistID)?.sourceOwnerID == onlineOwnerID, playlist(playlistID)?.isReadOnly == true else { return }
            if contents[playlistID] != songs { contents[playlistID] = songs }
        }
        if onlineErrors[playlistID] != error { onlineErrors[playlistID] = error }
        if loading && !loadingPlaylistIDs.contains(playlistID) { loadingPlaylistIDs.insert(playlistID) }
        else if !loading && loadingPlaylistIDs.contains(playlistID) { loadingPlaylistIDs.remove(playlistID) }
        let loaded = !loading && error == nil
        if loaded && !loadedOnlinePlaylistIDs.contains(playlistID) { loadedOnlinePlaylistIDs.insert(playlistID) }
        else if !loaded && loadedOnlinePlaylistIDs.contains(playlistID) { loadedOnlinePlaylistIDs.remove(playlistID) }
    }

    var onlinePreferencesURL: URL? {
        guard let owner = onlineOwnerID, !owner.isEmpty, owner.allSatisfy(\.isNumber),
              let persistenceURL = persistenceLocation else { return nil }
        return persistenceURL.deletingLastPathComponent().appendingPathComponent("online-playlist-preferences-\(owner).json", isDirectory: false)
    }

    var canChangeOnlinePreferences: Bool {
        guard let owner = onlineOwnerID, onlinePreferencesURL != nil else { return false }
        return preferencesByOwner[owner] != nil
    }

    var canEditOnlinePreferences: Bool {
        persistenceLocation == nil || canChangeOnlinePreferences
    }

    private enum OnlinePreferenceRead {
        case loaded([String: OnlinePreference])
        case missing
        case failed(Error)

        init(from url: URL) {
            do {
                if let saved = try AtomicJSONStore.read([String: OnlinePreference].self, from: url) { self = .loaded(saved) }
                else { self = .missing }
            } catch {
                self = .failed(error)
            }
        }
    }

    private func restoreOnlinePreferencesIfNeeded() {
        guard let owner = onlineOwnerID else { return }
        if let saved = preferencesByOwner[owner] {
            if onlinePreferences != saved { onlinePreferences = saved }
            return
        }
        guard let url = onlinePreferencesURL else { return }
        switch OnlinePreferenceRead(from: url) {
        case .loaded(let saved): onlinePreferences = saved
        case .missing: onlinePreferences = [:]
        case .failed(let error):
            if !(error is CancellationError) {
                onlinePreferenceReadFailures[owner] = "无法读取播放列表整理：\(error.localizedDescription)"
            }
            return
        }
        onlinePreferenceReadFailures[owner] = nil
        preferencesByOwner[owner] = onlinePreferences
    }

    func retryOnlinePreferences() {
        guard let owner = onlineOwnerID, onlinePreferencesURL != nil, !canChangeOnlinePreferences else { return }
        let items = playlists.filter { $0.sourceOwnerID == owner }
        let songs = Dictionary(uniqueKeysWithValues: items.map { ($0.id, contents[$0.id, default: []]) })
        replaceOnlinePlaylists(items: items, songs: songs, ownerID: owner)
    }

    func saveOnlinePreferences(force: Bool = false) {
        guard let owner = onlineOwnerID, canEditOnlinePreferences else { return }
        let previous = onlinePreferences
        var updated = previous
        for item in playlists where item.sourceOwnerID == owner {
            let saved = previous[item.id]
            let folder = persistenceLocation != nil && persistenceURL == nil ? saved?.folder : placement[item.id]
            updated[item.id] = OnlinePreference(favorite: item.isFavorite, pinned: item.isPinned,
                folder: folder, firstSeen: item.addedAt, lastPlayed: item.lastPlayedAt,
                retained: saved?.retained, localTracks: saved?.localTracks)
        }
        if previous != updated { onlinePreferences = updated }
        preferencesByOwner[owner] = updated
        guard let url = onlinePreferencesURL,
              force || previous != updated || persistenceFailures[url] != nil else { return }
        enqueuePersistence(updated, to: url, failureMessage: "无法保存播放列表整理")
    }

    func removeOnlineLocalTracks(_ songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        if let owner = onlineOwnerID {
            removedOnlineLocalSongIDs[owner, default: []].formUnion(songIDs)
            if pruneRemovedOnlineLocalTracks() { saveOnlinePreferences(force: true) }
        }
        for (otherOwner, var savedPrefs) in preferencesByOwner where otherOwner != onlineOwnerID {
            var changedOther = false
            for (playlistID, pref) in savedPrefs {
                guard let local = pref.localTracks, local.contains(where: { songIDs.contains($0.id) }) else { continue }
                savedPrefs[playlistID]?.localTracks = local.filter { !songIDs.contains($0.id) }
                changedOther = true
            }
            if changedOther {
                preferencesByOwner[otherOwner] = savedPrefs
                if let baseDir = persistenceLocation?.deletingLastPathComponent() {
                    let fileURL = baseDir.appendingPathComponent("online-playlist-preferences-\(otherOwner).json", isDirectory: false)
                    enqueuePersistence(savedPrefs, to: fileURL, failureMessage: "无法保存播放列表整理")
                }
            }
        }
        if let baseDir = persistenceLocation?.deletingLastPathComponent(),
           let files = try? FileManager.default.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil) {
            let prefix = "online-playlist-preferences-"
            for file in files where file.lastPathComponent.hasPrefix(prefix) && file.pathExtension == "json" {
                let stem = file.deletingPathExtension().lastPathComponent
                let fileOwner = String(stem.dropFirst(prefix.count))
                guard !fileOwner.isEmpty, fileOwner.allSatisfy(\.isNumber),
                      fileOwner != onlineOwnerID, preferencesByOwner[fileOwner] == nil else { continue }
                guard var diskPrefs = try? AtomicJSONStore.read([String: OnlinePreference].self, from: file) else {
                    removedOnlineLocalSongIDs[fileOwner, default: []].formUnion(songIDs)
                    continue
                }
                var changedDisk = false
                for (playlistID, pref) in diskPrefs {
                    guard let local = pref.localTracks, local.contains(where: { songIDs.contains($0.id) }) else { continue }
                    diskPrefs[playlistID]?.localTracks = local.filter { !songIDs.contains($0.id) }
                    changedDisk = true
                }
                if changedDisk {
                    preferencesByOwner[fileOwner] = diskPrefs
                    enqueuePersistence(diskPrefs, to: file, failureMessage: "无法保存播放列表整理")
                }
            }
        }
    }

    private func pruneRemovedOnlineLocalTracks() -> Bool {
        guard let owner = onlineOwnerID, canChangeOnlinePreferences,
              let removed = removedOnlineLocalSongIDs[owner], !removed.isEmpty else { return false }
        var changed = false
        for (id, preference) in onlinePreferences {
            guard let local = preference.localTracks, local.contains(where: { removed.contains($0.id) }) else { continue }
            onlinePreferences[id]?.localTracks = local.filter { !removed.contains($0.id) }
            changed = true
        }
        removedOnlineLocalSongIDs.removeValue(forKey: owner)
        return changed
    }

    func releaseRetainedOnlinePlaylist(_ id: String) {
        if playlist(id)?.isReadOnly == true {
            playlists.removeAll { $0.id == id }
            placement[id] = nil
            contents[id] = nil
        }
        if canEditOnlinePreferences, onlinePreferences.removeValue(forKey: id) != nil { saveOnlinePreferences(force: true) }
    }
}
