import Foundation

extension OnlineLibraryIntegration: AccountPlaylistWriting {
    var accountDeletionMessage: String { String(localized: "删除后，这张歌单也会从网易云音乐账号中删除。") }

    var isSignedInForPlaylists: Bool {
        account.profile != nil && account.profile?.userID == account.music?.userID
    }

    func createAccountPlaylist(title: String, isPublic: Bool, folderID: String?) async throws -> String {
        guard let music = account.music, let profile = account.profile, music.userID == profile.userID else {
            throw NeteaseAccountError.authenticationRequired
        }
        let revision = music.sessionRevision
        let number: Int64
        do { number = try await music.createAccountPlaylist(name: title, isPublic: isPublic, creatorName: profile.nickname) }
        catch PlaylistWriteFailure.creationUnconfirmed { throw UnconfirmedPlaylistCreation() }
        guard revision == music.sessionRevision, account.profile?.userID == profile.userID else { throw CancellationError() }
        publish()
        let id = PlaylistRouteIdentity.accountID(owner: profile.userID, playlistID: number)
        if let folderID, container.playlistLibrary.folder(folderID) != nil {
            container.playlistLibrary.move(playlistID: id, to: folderID)
        }
        return id
    }

    private func editablePlaylist(_ route: String) throws -> (NeteaseMusicStore, Int64, Int64) {
        guard case .account(let accountID, let id) = PlaylistRouteIdentity(route),
              let owner = account.profile?.userID, String(owner) == accountID, let music = account.music,
              music.userID == owner, music.playlists.contains(where: { $0.id == id && $0.isManageable(by: owner) }) else {
            throw PlaylistWriteFailure.message("这张歌单不属于当前账号，或不支持编辑。")
        }
        return (music, id, owner)
    }

    func editingTracks(in route: String) async throws -> [LibrarySongItem] {
        try await accountTracks(in: route, loadMetadata: true)
    }

    private func accountTracks(in route: String, loadMetadata: Bool) async throws -> [LibrarySongItem] {
        let (music, id, owner) = try editablePlaylist(route)
        let revision = music.sessionRevision
        try await music.prepareEditingTracks(id)
        if loadMetadata, !music.isOffline, music.hasMorePlaylist(id: id) { _ = await music.completePlaylist(id: id) }
        guard music.sessionRevision == revision, account.profile?.userID == owner,
              let ids = music.fullTrackIDs(id) else { throw CancellationError() }
        if loadMetadata { publish() }
        let library = container.playlistLibrary
        let known = Dictionary((library.contents[route] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remote = ids.map { number in
            let key = OnlineSongIdentity.format(owner: owner, song: number)
            if let entry = known[key] { return entry }
            if let song = music.songs[number] { return makeSong(song, owner: owner, music: music) }
            return LibrarySongItem(id: key, title: "暂不可用的歌曲", artist: "", album: "", albumArtist: "",
                                   trackNumber: 0, artwork: .missing, unavailabilityReason: "歌曲资料暂不可用")
        }
        return library.mergedSongs(remote, local: library.onlinePreferences[route]?.localTracks ?? [], complete: true)
    }

    @discardableResult
    func apply(_ change: AccountPlaylistEdit, to route: String) async throws -> Int {
        try await apply(change, to: route, draft: defaultDraft)
    }

    @discardableResult
    func apply(_ change: AccountPlaylistEdit, to route: String, draft: AccountPlaylistDraft) async throws -> Int {
        let (music, id, owner) = try editablePlaylist(route)
        let revision = music.sessionRevision
        guard editingPlaylistRoutes.insert(route).inserted else { throw PlaylistWriteFailure.message("这张歌单正在保存，请稍后重试。") }
        defer { editingPlaylistRoutes.remove(route) }
        let library = container.playlistLibrary
        func checkSession() throws {
            guard revision == music.sessionRevision, account.profile?.userID == owner, !Task.isCancelled else { throw CancellationError() }
        }
        func write(_ change: NeteasePlaylistChange) async throws {
            try checkSession()
            do { try await music.changeAccountPlaylist(id, change: change) }
            catch { try checkSession(); publish(); throw error }
            try checkSession()
            publish()
        }
        let request: TrackEdit
        switch change {
        case .confirmCreation(let isPublic):
            try await write(.confirmCreation(isPublic: isPublic))
            return 0
        case .title(let value):
            try await write(.name(value))
            return 0
        case .description(let value):
            try await write(.description(value))
            return 0
        case .coverJPEG(let data):
            try await write(.cover(data))
            return 0
        case .publish:
            try await write(.publish)
            return 0
        case .delete:
            try await write(.delete)
            library.releaseRetainedOnlinePlaylist(route)
            return 0
        case .add(let songs): request = .add(songs.map(\.id))
        case .remove(let song): request = .remove(song)
        case let .order(original, tracks):
            request = .order(original: original, desired: tracks.map(\.id))
        }

        func notifyConfirmedRemovals() {
            guard let confirmed = music.fullTrackIDs(id) else { return }
            let candidates: [String]
            switch request {
            case .add: return
            case .remove(let song): candidates = [song]
            case .order(let original, let desired):
                let retained = Set(desired)
                candidates = original.filter { !retained.contains($0) }
            }
            let removed = Set(candidates.compactMap { OnlineSongIdentity.parse($0)?.song }).subtracting(confirmed)
            if !removed.isEmpty { music.onPlaylistTracksRemoved?(owner, id, removed) }
        }

        func checkLocalTrackBaseline() throws {
            try checkSession()
            guard library.onlineOwnerID == String(owner), library.canChangeOnlinePreferences else {
                throw PlaylistWriteFailure.message("无法读取播放列表整理，请重新加载资料库后再试。")
            }
        }
        try checkLocalTrackBaseline()
        let conflict = PlaylistWriteFailure.message("歌单内容已变化，请重新打开编辑页后再排序。")
        let history: TrackEditHistory
        if let existing = trackEditsByDraft.object(forKey: draft) {
            guard existing.revision == revision else { throw CancellationError() }
            history = existing
        } else {
            history = TrackEditHistory(revision: revision)
            trackEditsByDraft.setObject(history, forKey: draft)
        }
        if history.edits[route]?.conflicted == true { throw conflict }
        if let edit = history.edits[route] {
            guard edit.request == request else { throw conflict }
            try checkSession()
            let server = try await music.confirmedEditingOrder(id)
            try checkLocalTrackBaseline()
            guard (library.onlinePreferences[route]?.localTracks ?? []) == edit.previousLocal else {
                history.edits[route]?.conflicted = true
                throw conflict
            }
            if server != edit.remoteOrder {
                guard let pending = edit.remainingRemote, server == pending.intermediate else {
                    history.edits[route]?.conflicted = true
                    throw conflict
                }
                do { try await write(.tracks(.edit(original: server, desired: edit.remoteOrder))) }
                catch let partial as NeteasePartialTrackWrite {
                    history.edits[route]?.remainingRemote = partial
                    throw partial.cause
                }
                history.edits[route]?.remainingRemote = nil
                try checkLocalTrackBaseline()
            }
            if edit.previousLocal != edit.desiredLocal {
                guard (library.onlinePreferences[route]?.localTracks ?? []) == edit.previousLocal else { throw conflict }
                try await library.saveLocalTracks(edit.desiredLocal, in: route)
            }
            try checkSession()
            history.edits.removeValue(forKey: route)
            publish()
            notifyConfirmedRemovals()
            return edit.addedCount
        }

        let current = try await accountTracks(in: route, loadMetadata: false).map(\.id)
        try checkLocalTrackBaseline()
        func canonicalID(_ songID: String) throws -> String {
            if let identity = OnlineSongIdentity.parse(songID) {
                guard identity.owner == owner else { throw NeteaseAccountError.authenticationRequired }
                return songID
            }
            if let number = container.catalog.downloadedOnlineSongID?(songID) {
                return OnlineSongIdentity.format(owner: owner, song: number)
            }
            guard container.songLibrary.song(id: songID)?.isOnline == false || current.contains(songID) else {
                throw PlaylistWriteFailure.message("所选歌曲当前不可用。")
            }
            return songID
        }
        let desired: [String]
        var count = 0
        var remoteChange: NeteaseTrackChange?
        switch request {
        case .add(let songs):
            var known = Set(current)
            let additions = try songs.map(canonicalID).filter { known.insert($0).inserted }
            desired = additions + current
            count = additions.count
            let remote = additions.compactMap { OnlineSongIdentity.parse($0)?.song }
            if !remote.isEmpty { remoteChange = .prepend(remote) }
        case .remove(let song):
            desired = current.filter { $0 != song }
            if let identity = OnlineSongIdentity.parse(song) {
                guard identity.owner == owner else { throw NeteaseAccountError.authenticationRequired }
                remoteChange = .remove([identity.song])
            }
        case let .order(original, tracks):
            var seen = Set<String>()
            desired = try tracks.map(canonicalID).filter { seen.insert($0).inserted }
            guard original == current || current == desired else { throw conflict }
            let old = original.compactMap { OnlineSongIdentity.parse($0)?.song }
            let new = desired.compactMap { OnlineSongIdentity.parse($0)?.song }
            if old != new { remoteChange = .edit(original: old, desired: new) }
        }

        let previous = library.onlinePreferences[route]?.localTracks ?? []
        let localIDs = Set(desired.filter { OnlineSongIdentity.parse($0) == nil })
        let anchors = PlaylistLocalTrack.capture(desired, localIDs: localIDs)
        if let remoteChange {
            let before = current.compactMap { OnlineSongIdentity.parse($0)?.song }
            let after = desired.compactMap { OnlineSongIdentity.parse($0)?.song }
            do {
                try await write(.tracks(anchors == previous ? remoteChange : .edit(original: before, desired: after)))
            } catch let partial as NeteasePartialTrackWrite {
                history.edits[route] = UnfinishedTrackEdit(request: request, remainingRemote: partial,
                    remoteOrder: partial.target, previousLocal: previous, desiredLocal: anchors, addedCount: count)
                throw partial.cause
            }
            if anchors != previous {
                history.edits[route] = UnfinishedTrackEdit(request: request,
                    remoteOrder: after, previousLocal: previous, desiredLocal: anchors, addedCount: count)
            }
        }
        if anchors != previous {
            guard (library.onlinePreferences[route]?.localTracks ?? []) == previous else { throw conflict }
            try await library.saveLocalTracks(anchors, in: route)
            try checkSession()
            publish()
        }
        history.edits.removeValue(forKey: route)
        notifyConfirmedRemovals()
        return count
    }
}
