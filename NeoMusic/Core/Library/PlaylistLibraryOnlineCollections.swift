import SwiftUI

extension PlaylistLibrary {
    func reconcileOfflineAvailability() {
        _ = transformContents { song in
            if song.isOnline {
                guard song.onlineOwnerID == restoredOnlineOwnerID else { return LibrarySongItem.unavailable(song.id) }
                if let offline = offlineSong(for: song.id) { return offline }
                return song
            }
            return offlineSong(for: song.id) ?? song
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
        guard let onlineService else { return false }
        let owner = onlineOwnerID
        let sourceOwner = playlist(id)?.sourceOwnerID
        let completed = await onlineService.completeOnlinePlaylist(id: id)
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

    func replaceOnlinePlaylists(items: [LibraryPlaylistItem], songs: [String: [LibrarySongItem]], ownerID: String?) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            restoreOnlineIdentity(ownerID: ownerID)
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
            var newOnlineContents: [String: [LibrarySongItem]] = [:]
            var inserted = Set<String>()
            for var item in items where item.sourceOwnerID == ownerID && ownerID != nil && inserted.insert(item.id).inserted {
                if let preference = onlinePreferences[item.id] {
                    item.addedAt = preference.firstSeen
                    item.lastPlayedAt = preference.lastPlayed
                    item.isPinned = preference.pinned
                    if let folder = preference.folder, folders.contains(where: { $0.id == folder }) { updatedPlacement[item.id] = folder }
                }
                if item.addedAt == nil { item.addedAt = discoveredAt }
                updatedPlaylists.append(item)
                newOnlineContents[item.id] = songs[item.id] ?? []
            }
            for id in oldOnline where newOnlineContents[id] == nil {
                contents[id] = nil
            }
            for (id, nextSongs) in newOnlineContents where contents[id] != nextSongs {
                contents[id] = nextSongs
            }
            _ = transformContents(matching: { !oldOnline.contains($0) && newOnlineContents[$0] == nil }) { song in
                guard song.isOnline else { return offlineSong(for: song.id) ?? song }
                guard song.onlineOwnerID == ownerID else { return LibrarySongItem.unavailable(song.id) }
                return offlineSong(for: song.id) ?? song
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
            guard song.isOnline else { return offlineSong(for: song.id) ?? song }
            guard song.onlineOwnerID == restoredOnlineOwnerID else { return LibrarySongItem.unavailable(song.id) }
            return offlineSong(for: song.id) ?? lookup[song.id] ?? song
        }
        if result.changedLocal { markRestoredMetadataChanged() }
    }

    /// One-time, idempotent migration normalizing legacy file-path song IDs in persisted local
    /// playlists and mixed online playlist local-track anchors to their canonical logical IDs.
    @discardableResult
    func normalizeLegacySongIDs(
        map: [String: String],
        resolveSong: @MainActor (String) -> LibrarySongItem?
    ) -> Bool {
        guard !map.isEmpty else { return false }
        var changedLocalContent = false
        var migratedPairs: [(oldID: String, newID: String)] = []

        for playlist in playlists where !playlist.isReadOnly && !playlist.isSystem {
            let pid = playlist.id
            guard let existing = contents[pid], !existing.isEmpty else { continue }
            let mappedTargets = Set(existing.compactMap { map[$0.id] })
            guard !mappedTargets.isEmpty else { continue }
            var seenMappedTargets = Set<String>()
            var updated: [LibrarySongItem] = []
            updated.reserveCapacity(existing.count)
            for item in existing {
                if let canonicalID = map[item.id] {
                    migratedPairs.append((item.id, canonicalID))
                    guard seenMappedTargets.insert(canonicalID).inserted else { continue }
                    let resolved: LibrarySongItem
                    if let offline = offlineSong(for: canonicalID) {
                        resolved = offline
                    } else if let known = resolveSong(canonicalID) {
                        resolved = known
                    } else {
                        let preserved = savedOnlineSongs[canonicalID]?.song
                            ?? (item != LibrarySongItem.unavailable(item.id)
                                ? Self.retaggedOnlineSong(from: item, canonicalID: canonicalID)
                                : nil)
                        if let preserved, preserved.isOnline {
                            savedOnlineSongs[canonicalID] = PlaybackSongSnapshot(preserved)
                        }
                        if OnlineSongIdentity.parseOwnerAndSong(canonicalID)?.ownerID == restoredOnlineOwnerID,
                           let preserved {
                            resolved = preserved
                        } else {
                            resolved = LibrarySongItem.unavailable(canonicalID)
                        }
                    }
                    updated.append(resolved)
                } else if mappedTargets.contains(item.id) {
                    guard seenMappedTargets.insert(item.id).inserted else { continue }
                    updated.append(item)
                } else {
                    updated.append(item)
                }
            }
            if updated != existing {
                contents[pid] = updated
                changedLocalContent = true
            }
        }

        for pair in migratedPairs {
            mergeSongAddedDate(from: pair.oldID, to: pair.newID)
            savedOnlineSongs.removeValue(forKey: pair.oldID)
            if let resolved = offlineSong(for: pair.newID) ?? resolveSong(pair.newID),
               resolved.isOnline, resolved != .unavailable(resolved.id) {
                savedOnlineSongs[resolved.id] = PlaybackSongSnapshot(resolved)
            }
        }

        var changedOnlinePreferences = false
        if let owner = onlineOwnerID, canChangeOnlinePreferences {
            let result = normalizeOnlinePreferenceMap(
                onlinePreferences,
                owner: owner,
                map: map,
                remoteOrderForPlaylist: { Set(onlineService?.completeAccountOrder(for: $0) ?? []) }
            )
            if result.changed {
                onlinePreferences = result.updated
                saveOnlinePreferences(force: true)
                changedOnlinePreferences = true
            }
        }

        for (otherOwner, savedPrefs) in preferencesByOwner where otherOwner != onlineOwnerID {
            let result = normalizeOnlinePreferenceMap(
                savedPrefs,
                owner: otherOwner,
                map: map,
                remoteOrderForPlaylist: { _ in [] }
            )
            if result.changed {
                preferencesByOwner[otherOwner] = result.updated
                if let baseDir = persistenceLocation?.deletingLastPathComponent() {
                    let fileURL = baseDir.appendingPathComponent("online-playlist-preferences-\(otherOwner).json", isDirectory: false)
                    enqueuePersistence(result.updated, to: fileURL, failureMessage: "无法保存播放列表整理")
                }
                changedOnlinePreferences = true
            }
        }

        if let baseDir = persistenceLocation?.deletingLastPathComponent(),
           let files = try? FileManager.default.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil) {
            let prefix = "online-playlist-preferences-"
            for file in files where file.lastPathComponent.hasPrefix(prefix) && file.pathExtension == "json" {
                let stem = file.deletingPathExtension().lastPathComponent
                let fileOwner = String(stem.dropFirst(prefix.count))
                guard !fileOwner.isEmpty, fileOwner.allSatisfy(\.isNumber),
                      preferencesByOwner[fileOwner] == nil else { continue }
                if fileOwner == onlineOwnerID && onlinePreferenceReadFailures[fileOwner] != nil {
                    continue
                }
                guard let diskPrefs = try? AtomicJSONStore.read([String: OnlinePreference].self, from: file) else {
                    continue
                }
                let result = normalizeOnlinePreferenceMap(
                    diskPrefs,
                    owner: fileOwner,
                    map: map,
                    remoteOrderForPlaylist: { playlistID in
                        guard fileOwner == onlineOwnerID else { return [] }
                        return Set(onlineService?.completeAccountOrder(for: playlistID) ?? [])
                    }
                )
                if result.changed {
                    preferencesByOwner[fileOwner] = result.updated
                    if fileOwner == onlineOwnerID {
                        onlinePreferences = result.updated
                    }
                    enqueuePersistence(result.updated, to: file, failureMessage: "无法保存播放列表整理")
                    changedOnlinePreferences = true
                }
            }
        }

        if changedLocalContent { persist() }
        return changedLocalContent || changedOnlinePreferences
    }

    private static func retaggedOnlineSong(from item: LibrarySongItem, canonicalID: String) -> LibrarySongItem {
        LibrarySongItem(
            id: canonicalID,
            title: item.title,
            artist: item.artist,
            album: item.album,
            albumArtist: item.albumArtist,
            trackNumber: item.trackNumber,
            artwork: item.artwork,
            albumDirectory: item.albumDirectory,
            discNumber: item.discNumber,
            artworkData: item.artworkData,
            artworkURL: item.artworkURL,
            artworkBackdrop: item.artworkBackdrop,
            duration: item.duration,
            isPinned: item.isPinned,
            addedOrder: item.addedOrder,
            isFavorite: item.isFavorite,
            favoriteAddedAt: item.favoriteAddedAt,
            unavailabilityReason: item.unavailabilityReason,
            onlineAlbumID: item.onlineAlbumID,
            artistReferences: item.artistReferences,
            year: item.year
        )
    }

    private func normalizeOnlinePreferenceMap(
        _ preferences: [String: OnlinePreference],
        owner: String,
        map: [String: String],
        remoteOrderForPlaylist: (String) -> Set<String>
    ) -> (updated: [String: OnlinePreference], changed: Bool) {
        var nextPrefs = preferences
        var changedAny = false
        for (playlistID, var pref) in preferences {
            guard let tracks = pref.localTracks, !tracks.isEmpty else { continue }
            let remoteOrder = remoteOrderForPlaylist(playlistID)
            var normalizedTracks: [PlaylistLocalTrack] = []
            normalizedTracks.reserveCapacity(tracks.count)
            var seenTrackIDs = Set<String>()
            var prefChanged = false
            for var track in tracks {
                if let before = track.before, let canonicalBefore = map[before], canonicalBefore != before {
                    track.before = canonicalBefore
                    prefChanged = true
                }
                if let canonicalID = map[track.id] {
                    if OnlineSongIdentity.parseOwnerAndSong(canonicalID)?.ownerID == owner,
                       remoteOrder.contains(canonicalID) {
                        prefChanged = true
                        continue
                    }
                    if track.id != canonicalID {
                        track.id = canonicalID
                        prefChanged = true
                    }
                }
                if seenTrackIDs.insert(track.id).inserted {
                    normalizedTracks.append(track)
                } else {
                    prefChanged = true
                }
            }
            if prefChanged {
                pref.localTracks = normalizedTracks
                nextPrefs[playlistID] = pref
                changedAny = true
            }
        }
        return (nextPrefs, changedAny)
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
                guard song.isOnline else { return offlineSong(for: song.id) ?? song }
                guard let ownerID, song.onlineOwnerID == ownerID else { return LibrarySongItem.unavailable(song.id) }
                if let offline = offlineSong(for: song.id) { return offline }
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
            updated[item.id] = OnlinePreference(favorite: false, pinned: item.isPinned,
                folder: folder, firstSeen: item.addedAt, lastPlayed: item.lastPlayedAt,
                retained: nil, localTracks: saved?.localTracks)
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
