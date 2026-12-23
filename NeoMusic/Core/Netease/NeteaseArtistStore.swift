import Foundation
import Observation

@MainActor @Observable
final class NeteaseArtistStore {
    enum Change {
        case reset, artist(Int64), album(Int64), song(Int64)
        case subscribedArtists(Set<Int64>), subscribedAlbums(Set<Int64>), error(String)
    }

    enum ArtistDetailPart: String, CaseIterable {
        case profile = "artist", biography, releases, similar

        func key(for id: Int64) -> String { "\(rawValue):\(id)" }
    }
    private(set) var userID: Int64?
    private(set) var details: [Int64: NeteaseArtistDetail] = [:]
    private(set) var releases: [Int64: [NeteaseArtistAlbum]] = [:]
    private(set) var similar: [Int64: [NeteaseArtistReference]] = [:]
    private(set) var albums: [Int64: NeteaseArtistAlbumDetail] = [:]
    private(set) var subscribedArtists: [NeteaseArtistReference] = [] {
        didSet { subscribedArtistPortraitIndex = nil }
    }
    private(set) var subscribedAlbums: [NeteaseArtistAlbum] = [] {
        didSet { albumCreditPortraitIndex = nil }
    }
    private(set) var unhydratedSubscribedArtistIDs: Set<Int64> = []
    private(set) var unhydratedSubscribedAlbumIDs: Set<Int64> = []
    var subscribedArtistIDs: Set<Int64> {
        Set(subscribedArtists.map(\.id)).union(unhydratedSubscribedArtistIDs)
    }
    var subscribedAlbumIDs: Set<Int64> {
        Set(subscribedAlbums.map(\.id)).union(unhydratedSubscribedAlbumIDs)
    }
    func isArtistSubscribed(_ id: Int64) -> Bool {
        subscribedArtists.contains { $0.id == id } || unhydratedSubscribedArtistIDs.contains(id)
    }
    func isAlbumSubscribed(_ id: Int64) -> Bool {
        subscribedAlbums.contains { $0.id == id } || unhydratedSubscribedAlbumIDs.contains(id)
    }
    @ObservationIgnored private var subscribedArtistPortraitIndex: [Int64: URL]?
    @ObservationIgnored private var albumCreditPortraitIndex: [Int64: URL]?
    @ObservationIgnored private var portraitArtistIDsByURL: [URL: Set<Int64>]?
    private var albumAdditions = AlbumLibraryAdditions()
    @ObservationIgnored private var subscriptionWriteVersion = 0
    @ObservationIgnored private var confirmedArtistWrites: [Int64: Int] = [:]
    @ObservationIgnored private var confirmedAlbumWrites: [Int64: Int] = [:]
    private(set) var errors: [String: String] = [:]
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onContentChange: ((Change) -> Void)?
    @ObservationIgnored var onArtworkFailure: ((URL) -> Void)?
    @ObservationIgnored var onArtworkChange: ((Set<URL>) -> Void)?
    var sessionRevision: UUID { revision }
    @ObservationIgnored private let client: NeteaseMusicClient
    @ObservationIgnored private var credential: NeteaseCredential?
    @ObservationIgnored let sessionScope = NeteaseSessionScope()
    private var revision: UUID { sessionScope.revision }
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var resolvedSongs: [Int64: NeteaseMusicSong] = [:]
    @ObservationIgnored private var songSources: [String: [Int64: NeteaseMusicSong]] = [:]
    @ObservationIgnored private var songOwners: [Int64: Set<String>] = [:]
    @ObservationIgnored private var biographies: [Int64: String] = [:]
    @ObservationIgnored private var refreshedAt: [String: Date] = [:]
    private(set) var isReady = false
    @ObservationIgnored private let artworkLoader: ScopedArtworkLoader
    @ObservationIgnored private let cacheWriter: KeyedPageCacheWriter
    private var artworkCache: NeteaseArtworkCache { artworkLoader.cache }
    @ObservationIgnored private let pageCache: NeteasePageCache
    @ObservationIgnored private let portraitCache: NeteasePageCache
    private var portraitMetadata: [Int64: PortraitMetadata] = [:] {
        didSet { portraitArtistIDsByURL = nil }
    }
    private var portraitFiles: [Int64: URL] = [:]
    private struct PortraitDownloadTask {
        let id: UUID
        let demand: NeteaseArtworkCache.Demand
        let task: Task<Void, Never>
    }
    private static let maxConcurrentPortraitMetadataTasks = 4
    private static let portraitMetadataBackoffSchedule: [TimeInterval] = [5, 15, 30, 60]
    @ObservationIgnored private var portraitWaiters: [Int64: [UUID: CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var portraitQueue: [Int64] = []
    @ObservationIgnored private var portraitTasks: [Int64: Task<Void, Never>] = [:]
    @ObservationIgnored private var portraitDownloadTasks: [URL: PortraitDownloadTask] = [:]
    @ObservationIgnored private var portraitRetryAfter: [Int64: Date] = [:]
    @ObservationIgnored private var portraitMetadataRetryAfter: Date?
    @ObservationIgnored private var portraitMetadataBackoffStep = 0
    @ObservationIgnored private var restoringPages: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var restoredPages: Set<String> = []
    func cachedSong(_ id: Int64) -> NeteaseMusicSong? { resolvedSongs[id] }
    var cachedSongs: [NeteaseMusicSong] { resolvedSongs.values.sorted { $0.id < $1.id } }
    func restoreCachedSongs(ids: Set<Int64>) async -> [NeteaseMusicSong] {
        guard isReady, !ids.isEmpty, !Task.isCancelled else { return [] }
        let token = revision, owner = scope
        var songs = ids.reduce(into: [Int64: NeteaseMusicSong]()) { $0[$1] = resolvedSongs[$1] }
        var missing = ids.subtracting(songs.keys)
        if !missing.isEmpty {
            let matches = await cachedSongMatches(ArtistPage.self, scope: owner, prefix: "artist:", ids: missing) {
                $0.detail?.songs ?? []
            }
            guard token == revision, isReady, !Task.isCancelled else { return [] }
            for (id, song) in matches { songs[id] = resolvedSongs[id] ?? song }
            missing.subtract(matches.keys)
        }
        if !missing.isEmpty {
            let matches = await cachedSongMatches(AlbumPage.self, scope: owner, prefix: "album:", ids: missing) {
                $0.detail.songs
            }
            guard token == revision, isReady, !Task.isCancelled else { return [] }
            for (id, song) in matches { songs[id] = resolvedSongs[id] ?? song }
        }
        return ids.sorted().compactMap { resolvedSongs[$0] ?? songs[$0] }
    }

    private func cachedSongMatches<Page: Decodable & Sendable>(
        _ type: Page.Type, scope: String, prefix: String, ids: Set<Int64>,
        songs: @Sendable (Page) -> [NeteaseMusicSong]
    ) async -> [Int64: NeteaseMusicSong] {
        (try? await pageCache.reduceEntries(type, scope: scope, prefix: prefix, into: [Int64: NeteaseMusicSong]()) {
            matches, _, page in
            for song in songs(page) where ids.contains(song.id) && matches[song.id] == nil {
                matches[song.id] = song
            }
            return matches.count < ids.count
        }) ?? [:]
    }
    init(client: NeteaseMusicClient = NeteaseMusicClient(), directory: URL? = nil,
         artworkSession: URLSession? = nil, artworkCache: NeteaseArtworkCache? = nil) {
        self.client = client
        let hasCustomDirectory = directory != nil
        let directory = directory ?? AppStoragePaths.neteaseArtistsCache
        self.directory = directory
        pageCache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        portraitCache = NeteasePageCache(directory: directory.appendingPathComponent("Portraits"),
                                         capacity: 4_096, maxCapacity: 4_096)
        let artwork = artworkCache ?? ((artworkSession != nil || hasCustomDirectory) ? NeteaseArtworkCache(directory: directory.appendingPathComponent("Artwork"), session: artworkSession) : .shared)
        artworkLoader = ScopedArtworkLoader(cache: artwork, session: sessionScope)
        cacheWriter = KeyedPageCacheWriter(cache: pageCache, session: sessionScope)
        artworkLoader.scope = { [weak self] in self?.scope }
        artworkLoader.isReady = { [weak self] in self?.isReady == true }
        artworkLoader.onChange = { [weak self] in self?.notifyArtworkChange($0) }
        artworkLoader.onFailure = { [weak self] in self?.onArtworkFailure?($0) }
    }
    private var scope: String { userID.map(String.init) ?? "public" }
    func activate(_ session: NeteaseSavedSession?, refresh: Bool = true) async {
        guard !Task.isCancelled else { return }
        if !isReady || userID != session?.profile.userID || credential != session?.credential {
            let token = await resetSession()
            guard sessionScope.isCurrent(token) else { return }
            userID = session?.profile.userID; credential = session?.credential
            let subscriptions = try? await pageCache.load(Subscriptions.self, scope: scope, key: "subscriptions")
            guard token == revision, !Task.isCancelled else { return }
            if let subscriptions {
                let validArtists = subscriptions.artists.filter { Self.hasDisplayName($0.name) }
                let validAlbums = subscriptions.albums.filter { Self.hasDisplayName($0.title) }
                subscribedArtists = validArtists; subscribedAlbums = validAlbums
                albumAdditions = subscriptions.albumAdditions ?? AlbumLibraryAdditions(baselineRecorded: true)
                refreshedAt.merge(subscriptions.refreshedAt) { _, new in new }
                if validArtists.count != subscriptions.artists.count {
                    refreshedAt.removeValue(forKey: "subscriptions:artists")
                }
                if validAlbums.count != subscriptions.albums.count || validAlbums.contains(where: { $0.artists == nil }) {
                    refreshedAt.removeValue(forKey: "subscriptions:albums")
                }
            }
            isReady = true
            artworkLoader.flushPending()
            recordKnownPortraits(subscribedArtists, token: token)
            publish(.reset)
        }
        if refresh {
            requestArtwork(subscribedArtists.prefix(6).compactMap(\.artworkURL) + subscribedAlbums.prefix(6).compactMap(\.artworkURL), demand: .prefetch)
            await self.refresh()
        }
    }
    func invalidate() async { _ = await resetSession() }

    private func resetSession() async -> UUID {
        let token = sessionScope.advance()
        credential = nil; userID = nil; isReady = false
        var pending = SessionTaskBag()
        artworkLoader.takePending(into: &pending)
        cacheWriter.takePending(into: &pending)
        let consumers = portraitWaiters
        portraitWaiters.removeAll(); portraitQueue.removeAll(); portraitTasks.removeAll()
        portraitDownloadTasks.removeAll()
        portraitMetadata.removeAll(); portraitFiles.removeAll(); portraitRetryAfter.removeAll()
        portraitMetadataRetryAfter = nil
        portraitMetadataBackoffStep = 0
        for waiters in consumers.values { for waiter in waiters.values { waiter.resume() } }
        tasks.removeAll(); restoringPages.removeAll(); restoredPages.removeAll()
        resolvedSongs = [:]; songSources = [:]; songOwners = [:]; biographies = [:]; refreshedAt = [:]
        details = [:]; releases = [:]; similar = [:]; albums = [:]; subscribedArtists = []; subscribedAlbums = []; unhydratedSubscribedArtistIDs = []; unhydratedSubscribedAlbumIDs = []; albumAdditions = AlbumLibraryAdditions(); errors = [:]
        subscriptionWriteVersion = 0; confirmedArtistWrites = [:]; confirmedAlbumWrites = [:]
        publish(.reset)
        await sessionScope.cancelAndDrain(pending).value
        return token
    }
    private func publish(_ change: Change) { onContentChange?(change); onChange?() }
    private func fresh(_ key: String) -> Bool {
        if key == "subscriptions:artists", !unhydratedSubscribedArtistIDs.isEmpty { return false }
        if key == "subscriptions:albums", !unhydratedSubscribedAlbumIDs.isEmpty { return false }
        return errors[key] == nil && refreshedAt[key].map { Date().timeIntervalSince($0) < 300 } == true
    }
    private func run(_ key: String, token: UUID, operation: @escaping @MainActor () async throws -> Change?) async {
        guard token == revision, isReady, !Task.isCancelled else { return }
        if let task = tasks[key] { await task.value; return }
        let task = sessionScope.task { [self] in
            defer { if token == revision { tasks.removeValue(forKey: key) } }
            do {
                let change = try await operation()
                try check(token)
                let hadError = errors.removeValue(forKey: key) != nil
                refreshedAt[key] = Date()
                save(key)
                PerformanceDiagnostics.event("NetworkContentReady")
                if let change { publish(change) }
                else if hadError { publish(.error(key)) }
            } catch is CancellationError { }
            catch {
                guard token == revision else { return }
                sessionScope.report(error, revision: token, signedIn: credential != nil)
                let message = error.localizedDescription
                if errors[key] != message { errors[key] = message; publish(.error(key)) }
            }
        }
        tasks[key] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    private func check(_ token: UUID) throws {
        try Task.checkCancellation()
        if revision != token { throw CancellationError() }
    }
    private func mergeSongs(_ songs: [NeteaseMusicSong], source: String) {
        let previous = Set(songSources[source]?.keys.map { $0 } ?? [])
        let values = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        songSources[source] = values
        for id in previous.subtracting(values.keys) {
            songOwners[id]?.remove(source)
            if let remaining = songOwners[id]?.sorted().first { resolvedSongs[id] = songSources[remaining]?[id] }
            else { songOwners[id] = nil; resolvedSongs[id] = nil }
        }
        for song in songs { songOwners[song.id, default: []].insert(source); resolvedSongs[song.id] = song }
    }
    func refresh(force: Bool = false) async {
        guard let credential else { return }
        let token = revision
        async let artists: Void = refreshArtists(credential, token: token, force: force)
        async let albums: Void = refreshAlbums(credential, token: token, force: force)
        _ = await (artists, albums)
    }
    private func refreshArtists(_ credential: NeteaseCredential, token: UUID, force: Bool) async {
        guard force || !fresh("subscriptions:artists") else { return }
        await run("subscriptions:artists", token: token) { [self] in
            let readVersion = subscriptionWriteVersion
            let fetched = try await client.subscribedArtists(credential: credential)
            try check(token)
            let value = Self.mergingSubscriptions(fetched, current: subscribedArtists, writes: confirmedArtistWrites, since: readVersion)
            let ids = Self.changedArtistIDs(subscribedArtists, value)
            let changed = subscribedArtists != value
            if changed { subscribedArtists = value }
            unhydratedSubscribedArtistIDs.subtract(value.map(\.id))
            recordKnownPortraits(value, token: token)
            cacheArtwork(value.prefix(6).compactMap(\.artworkURL), token: token)
            return changed ? .subscribedArtists(ids) : nil
        }
    }
    private func refreshAlbums(_ credential: NeteaseCredential, token: UUID, force: Bool) async {
        guard force || !fresh("subscriptions:albums") else { return }
        await run("subscriptions:albums", token: token) { [self] in
            let readVersion = subscriptionWriteVersion
            let fetched = try await client.subscribedAlbums(credential: credential)
            try check(token)
            let value = Self.mergingSubscriptions(fetched, current: subscribedAlbums, writes: confirmedAlbumWrites, since: readVersion)
            let ids = Self.changedAlbumIDs(subscribedAlbums, value)
            let previous = subscribedAlbums.map(\.id)
            albumAdditions.observe(previous: previous, current: value.map(\.id), now: Date())
            let changed = !Self.sameAlbums(subscribedAlbums, value)
            if changed { subscribedAlbums = value }
            unhydratedSubscribedAlbumIDs.subtract(value.map(\.id))
            cacheArtwork(value.prefix(6).compactMap(\.artworkURL), token: token)
            return changed ? .subscribedAlbums(ids) : nil
        }
    }
    private func restoreArtistPage(id: Int64) async {
        let key = "artist:\(id)", token = revision, owner = scope
        guard isReady, !Task.isCancelled, !restoredPages.contains(key) else { return }
        if let task = restoringPages[key] {
            await task.value
            if token == revision, !Task.isCancelled, !restoredPages.contains(key) { await restoreArtistPage(id: id) }
            return
        }
        let task = sessionScope.task { [self] in
            defer { if token == revision { restoringPages[key] = nil } }
            let cached = try? await pageCache.load(ArtistPage.self, scope: owner, key: key)
            guard token == revision, !Task.isCancelled else { return }
            restoredPages.insert(key)
            guard let page = cached else { return }
            details[id] = page.detail; releases[id] = page.releases; similar[id] = page.similar
            biographies[id] = page.biography
            refreshedAt.merge(page.refreshedAt) { _, new in new }
            if let detail = page.detail { mergeSongs(detail.songs, source: key) }
            var knownArtists: [NeteaseArtistReference] = []
            if let artist = page.detail?.artist { knownArtists.append(artist) }
            if let related = page.similar { knownArtists.append(contentsOf: related) }
            recordKnownPortraits(knownArtists, token: token)
            publish(.artist(id))
            let urls = [page.detail?.artist.artworkURL].compactMap { $0 }
                + (page.detail?.songs.prefix(NeteaseArtworkPrefetch.artistSongs).compactMap(\.artworkURL) ?? [])
                + (page.releases?.prefix(NeteaseArtworkPrefetch.shelfCards).compactMap(\.artworkURL) ?? [])
                + (page.similar?.prefix(NeteaseArtworkPrefetch.similarArtists).compactMap(\.artworkURL) ?? [])
            requestArtwork(urls, demand: .prefetch)
        }
        restoringPages[key] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    private func restoreAlbumPage(id: Int64) async {
        let key = "album:\(id)", token = revision, owner = scope
        guard isReady, !Task.isCancelled, !restoredPages.contains(key) else { return }
        if let task = restoringPages[key] {
            await task.value
            if token == revision, !Task.isCancelled, !restoredPages.contains(key) { await restoreAlbumPage(id: id) }
            return
        }
        let task = sessionScope.task { [self] in
            defer { if token == revision { restoringPages[key] = nil } }
            let cached = try? await pageCache.load(AlbumPage.self, scope: owner, key: key)
            guard token == revision, !Task.isCancelled else { return }
            restoredPages.insert(key)
            guard let page = cached else { return }
            albums[id] = page.detail
            refreshedAt[key] = page.detail.songs.contains { $0.trackNumber == nil || $0.discNumber == nil } ? nil : page.refreshedAt
            mergeSongs(page.detail.songs, source: key)
            publish(.album(id))
            requestArtwork([page.detail.album.artworkURL].compactMap { $0 } + page.detail.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL), demand: .prefetch)
        }
        restoringPages[key] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func prepareArtistPlayback(id: Int64) async -> Bool {
        guard id > 0 else { return false }
        let token = revision
        await restoreArtistPage(id: id)
        guard token == revision, isReady, !Task.isCancelled else { return false }
        if details[id] == nil { await loadArtistSongs(id: id) }
        return token == revision && !Task.isCancelled && details[id] != nil
    }
    func prepareAlbumPlayback(id: Int64) async -> Bool {
        guard id > 0 else { return false }
        let token = revision
        await restoreAlbumPage(id: id)
        guard token == revision, isReady, !Task.isCancelled else { return false }
        if albums[id] == nil { await loadAlbum(id: id) }
        return token == revision && !Task.isCancelled && albums[id] != nil
    }
    func loadArtistSongs(id: Int64, force: Bool = false) async {
        guard id > 0 else { return }
        let requestedSession = revision
        await restoreArtistPage(id: id)
        guard requestedSession == revision, !Task.isCancelled else { return }
        guard force || !fresh("artist:\(id)") else { return }
        let token = revision, credential = credential
        await run("artist:\(id)", token: token) { [self] in
            let value = try await client.artistDetail(id: id, credential: credential)
            try check(token)
            let detail = NeteaseArtistDetail(artist: value.artist, biography: biographies[id] ?? value.biography, songs: value.songs)
            let previous = details[id]
            let changed = previous?.artist != detail.artist || previous?.biography != detail.biography || previous?.songs != detail.songs
            if changed { details[id] = detail; mergeSongs(detail.songs, source: "artist:\(id)") }
            recordKnownPortraits([detail.artist], token: token)
            cacheArtwork([detail.artist.artworkURL].compactMap { $0 } + detail.songs.prefix(NeteaseArtworkPrefetch.artistSongs).compactMap(\.artworkURL), token: token)
            return changed ? .artist(id) : nil
        }
    }
    func loadArtist(id: Int64, force: Bool = false) async {
        guard id > 0 else { return }
        let requestedSession = revision
        await restoreArtistPage(id: id)
        guard requestedSession == revision, !Task.isCancelled else { return }
        async let profile: Void = loadArtistSongs(id: id, force: force)
        async let biography: Void = loadBiography(id: id, force: force)
        async let works: Void = loadReleases(id: id, force: force)
        async let related: Void = loadSimilar(id: id, force: force)
        _ = await (profile, biography, works, related)
    }

    func retryArtistDetail(_ part: ArtistDetailPart, id: Int64) async {
        switch part {
        case .profile: await loadArtistSongs(id: id)
        case .biography: await loadBiography(id: id, force: false)
        case .releases: await loadReleases(id: id, force: false)
        case .similar: await loadSimilar(id: id, force: false)
        }
    }
    private func loadBiography(id: Int64, force: Bool) async {
        let key = "biography:\(id)"
        guard force || !fresh(key) else { return }
        let token = revision, credential = credential
        await run(key, token: token) { [self] in
            let text = try await client.artistBiography(id: id, credential: credential)
            try check(token); biographies[id] = text
            guard let detail = details[id], detail.biography != text else { return nil }
            details[id] = .init(artist: detail.artist, biography: text, songs: detail.songs)
            return .artist(id)
        }
    }
    private func loadReleases(id: Int64, force: Bool) async {
        let key = "releases:\(id)"
        guard force || !fresh(key) else { return }
        let token = revision, credential = credential
        await run(key, token: token) { [self] in
            let value = try await client.artistAlbums(id: id, credential: credential)
            try check(token)
            let changed = releases[id].map { !Self.sameAlbums($0, value) } ?? true
            if changed { releases[id] = value }
            cacheArtwork(value.prefix(NeteaseArtworkPrefetch.shelfCards).compactMap(\.artworkURL), token: token)
            return changed ? .artist(id) : nil
        }
    }
    private func loadSimilar(id: Int64, force: Bool) async {
        let key = "similar:\(id)"
        guard force || !fresh(key) else { return }
        let token = revision, credential = credential
        await run(key, token: token) { [self] in
            let value = try await client.similarArtists(id: id, credential: credential)
            try check(token)
            let changed = similar[id] != value
            if changed { similar[id] = value }
            recordKnownPortraits(value, token: token)
            cacheArtwork(value.prefix(NeteaseArtworkPrefetch.similarArtists).compactMap(\.artworkURL), token: token, demand: .prefetch)
            return changed ? .artist(id) : nil
        }
    }
    func song(id: Int64) async throws -> NeteaseMusicSong {
        if let song = resolvedSongs[id], (song.albumID ?? 0) > 0, song.artists?.contains(where: { $0.id > 0 }) == true { return song }
        let token = revision, credential = credential
        await run("song:\(id)", token: token) { [self] in
            let value = try await client.songDetail(id: id, credential: credential)
            try check(token); mergeSongs([value], source: "song:\(id)")
            return .song(id)
        }
        try check(token)
        guard let result = resolvedSongs[id] else { throw NeteaseAccountError.invalidResponse }
        return result
    }
    func loadAlbum(id: Int64, force: Bool = false) async {
        guard id > 0 else { return }
        let requestedSession = revision
        await restoreAlbumPage(id: id)
        guard requestedSession == revision, !Task.isCancelled else { return }
        guard force || !fresh("album:\(id)") else { return }
        let token = revision, credential = credential
        await run("album:\(id)", token: token) { [self] in
            let value = try await client.albumDetail(id: id, credential: credential)
            try check(token)
            let previous = albums[id]
            let changed = previous.map { !Self.sameAlbums([$0.album], [value.album]) || $0.songs != value.songs } ?? true
            if changed { albums[id] = value; mergeSongs(value.songs, source: "album:\(id)") }
            cacheArtwork([value.album.artworkURL].compactMap { $0 } + value.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL), token: token)
            return changed ? .album(id) : nil
        }
    }
    func setArtistSubscribed(id: Int64, subscribed: Bool) async throws { try await setSubscription(id: id, subscribed: subscribed, artist: true) }
    func setAlbumSubscribed(id: Int64, subscribed: Bool) async throws { try await setSubscription(id: id, subscribed: subscribed, artist: false) }
    private func setSubscription(id: Int64, subscribed: Bool, artist: Bool) async throws {
        guard let credential else { throw NeteaseAccountError.authenticationRequired }
        let token = revision, key = "write:\(artist):\(id)"
        while let pending = tasks[key] {
            await pending.value
            try check(token)
        }
        guard self.credential == credential else { throw CancellationError() }
        await run(key, token: token) { [self] in
            var failure: Error?
            do {
                if artist { try await client.setArtistSubscribed(id: id, subscribed: subscribed, credential: credential) }
                else { try await client.setAlbumSubscribed(id: id, subscribed: subscribed, credential: credential) }
            } catch {
                guard NeteaseAccountError.shouldReconcileWrite(after: error) else { throw error }
                sessionScope.report(error, revision: token, signedIn: true)
                failure = error
            }
            try check(token)
            let readVersion = subscriptionWriteVersion
            if artist {
                if let failure {
                    let fetched = try await client.subscribedArtists(credential: credential)
                    try check(token)
                    guard fetched.contains(where: { $0.id == id }) == subscribed else { throw failure }
                    let value = Self.mergingSubscriptions(fetched, current: subscribedArtists, writes: confirmedArtistWrites, since: readVersion)
                    let ids = Self.changedArtistIDs(subscribedArtists, value)
                    subscriptionWriteVersion += 1
                    confirmedArtistWrites[id] = subscriptionWriteVersion
                    subscribedArtists = value
                    unhydratedSubscribedArtistIDs.subtract(value.map(\.id))
                    if !subscribed { unhydratedSubscribedArtistIDs.remove(id) }
                    recordKnownPortraits(value, token: token)
                    return .subscribedArtists(ids)
                }
                if subscribed {
                    if !subscribedArtists.contains(where: { $0.id == id }) {
                        if let known = try await resolveArtistMetadata(id: id, credential: credential, token: token) {
                            let previous = subscribedArtists
                            var updated = previous
                            if !updated.contains(where: { $0.id == id }) {
                                updated.insert(known, at: 0)
                            }
                            unhydratedSubscribedArtistIDs.remove(id)
                            subscriptionWriteVersion += 1
                            confirmedArtistWrites[id] = subscriptionWriteVersion
                            subscribedArtists = updated
                            recordKnownPortraits(updated, token: token)
                            cacheArtwork([known.artworkURL].compactMap { $0 }, token: token)
                            return .subscribedArtists(Self.changedArtistIDs(previous, updated).union([id]))
                        }
                        unhydratedSubscribedArtistIDs.insert(id)
                        refreshedAt.removeValue(forKey: "subscriptions:artists")
                        return .subscribedArtists([id])
                    }
                    unhydratedSubscribedArtistIDs.remove(id)
                    subscriptionWriteVersion += 1
                    confirmedArtistWrites[id] = subscriptionWriteVersion
                    return .subscribedArtists([id])
                }
                let previous = subscribedArtists
                var updated = previous
                updated.removeAll { $0.id == id }
                unhydratedSubscribedArtistIDs.remove(id)
                subscriptionWriteVersion += 1
                confirmedArtistWrites[id] = subscriptionWriteVersion
                subscribedArtists = updated
                recordKnownPortraits(updated, token: token)
                return .subscribedArtists(Self.changedArtistIDs(previous, updated).union([id]))
            }
            if let failure {
                let fetched = try await client.subscribedAlbums(credential: credential)
                try check(token)
                guard fetched.contains(where: { $0.id == id }) == subscribed else { throw failure }
                let value = Self.mergingSubscriptions(fetched, current: subscribedAlbums, writes: confirmedAlbumWrites, since: readVersion)
                let now = Date()
                if subscribed { albumAdditions.stamp(id, at: now) }
                albumAdditions.observe(previous: subscribedAlbums.map(\.id), current: value.map(\.id), now: now)
                let ids = Self.changedAlbumIDs(subscribedAlbums, value)
                subscriptionWriteVersion += 1
                confirmedAlbumWrites[id] = subscriptionWriteVersion
                subscribedAlbums = value
                unhydratedSubscribedAlbumIDs.subtract(value.map(\.id))
                if !subscribed { unhydratedSubscribedAlbumIDs.remove(id) }
                return .subscribedAlbums(ids)
            }
            let now = Date()
            if subscribed {
                if !subscribedAlbums.contains(where: { $0.id == id }) {
                    if let known = try await resolveAlbumMetadata(id: id, credential: credential, token: token) {
                        let previous = subscribedAlbums
                        var updated = previous
                        if !updated.contains(where: { $0.id == id }) {
                            updated.insert(known, at: 0)
                        }
                        unhydratedSubscribedAlbumIDs.remove(id)
                        albumAdditions.stamp(id, at: now)
                        subscriptionWriteVersion += 1
                        confirmedAlbumWrites[id] = subscriptionWriteVersion
                        subscribedAlbums = updated
                        cacheArtwork([known.artworkURL].compactMap { $0 }, token: token)
                        return .subscribedAlbums(Self.changedAlbumIDs(previous, updated).union([id]))
                    }
                    unhydratedSubscribedAlbumIDs.insert(id)
                    albumAdditions.stamp(id, at: now)
                    refreshedAt.removeValue(forKey: "subscriptions:albums")
                    return .subscribedAlbums([id])
                }
                unhydratedSubscribedAlbumIDs.remove(id)
                albumAdditions.stamp(id, at: now)
                subscriptionWriteVersion += 1
                confirmedAlbumWrites[id] = subscriptionWriteVersion
                return .subscribedAlbums([id])
            }
            let previous = subscribedAlbums
            var updated = previous
            updated.removeAll { $0.id == id }
            unhydratedSubscribedAlbumIDs.remove(id)
            albumAdditions.remove(id)
            subscriptionWriteVersion += 1
            confirmedAlbumWrites[id] = subscriptionWriteVersion
            subscribedAlbums = updated
            return .subscribedAlbums(Self.changedAlbumIDs(previous, updated).union([id]))
        }
        try check(token)
        if let error = errors[key] { throw NSError(domain: "NeteaseArtist", code: 1, userInfo: [NSLocalizedDescriptionKey: error]) }
        if artist {
            AppLogger.library.notice("action.artist.subscribe.ok artist_id=\(id) subscribed=\(subscribed)")
        } else {
            AppLogger.library.notice("action.album.subscribe.ok album_id=\(id) subscribed=\(subscribed)")
        }
    }

    private static func hasDisplayName(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func cachedArtistMetadata(id: Int64) -> NeteaseArtistReference? {
        if let artist = details[id]?.artist, Self.hasDisplayName(artist.name) { return artist }
        if let artist = similar.values.lazy.flatMap({ $0 }).first(where: { $0.id == id && Self.hasDisplayName($0.name) }) { return artist }
        if let artist = albums.values.lazy.compactMap(\.album.artists).flatMap({ $0 }).first(where: { $0.id == id && Self.hasDisplayName($0.name) }) { return artist }
        if let artist = releases.values.lazy.flatMap({ $0 }).compactMap(\.artists).flatMap({ $0 }).first(where: { $0.id == id && Self.hasDisplayName($0.name) }) { return artist }
        if let artist = resolvedSongs.values.lazy.compactMap(\.artists).flatMap({ $0 }).first(where: { $0.id == id && Self.hasDisplayName($0.name) }) { return artist }
        return nil
    }

    private func resolveArtistMetadata(id: Int64, credential: NeteaseCredential, token: UUID) async throws -> NeteaseArtistReference? {
        if let cached = cachedArtistMetadata(id: id) { return cached }
        if let page = try? await pageCache.load(ArtistPage.self, scope: scope, key: "artist:\(id)") {
            try check(token)
            if let artist = page.detail?.artist, artist.id == id, Self.hasDisplayName(artist.name) { return artist }
        }
        try check(token)
        if let detail = try? await client.artistDetail(id: id, credential: credential) {
            try check(token)
            if detail.artist.id == id, Self.hasDisplayName(detail.artist.name) { return detail.artist }
        }
        try check(token)
        if let fetched = try? await client.subscribedArtists(credential: credential) {
            try check(token)
            if let artist = fetched.first(where: { $0.id == id && Self.hasDisplayName($0.name) }) { return artist }
        }
        try check(token)
        return nil
    }

    private func cachedAlbumMetadata(id: Int64) -> NeteaseArtistAlbum? {
        if let album = albums[id]?.album, Self.hasDisplayName(album.title) { return album }
        if let album = releases.values.lazy.flatMap({ $0 }).first(where: { $0.id == id && Self.hasDisplayName($0.title) }) { return album }
        return nil
    }

    private func resolveAlbumMetadata(id: Int64, credential: NeteaseCredential, token: UUID) async throws -> NeteaseArtistAlbum? {
        if let cached = cachedAlbumMetadata(id: id) { return cached }
        if let page = try? await pageCache.load(AlbumPage.self, scope: scope, key: "album:\(id)") {
            try check(token)
            if page.detail.album.id == id, Self.hasDisplayName(page.detail.album.title) { return page.detail.album }
        }
        try check(token)
        if let detail = try? await client.albumDetail(id: id, credential: credential) {
            try check(token)
            if detail.album.id == id, Self.hasDisplayName(detail.album.title) { return detail.album }
        }
        try check(token)
        if let fetched = try? await client.subscribedAlbums(credential: credential) {
            try check(token)
            if let album = fetched.first(where: { $0.id == id && Self.hasDisplayName($0.title) }) { return album }
        }
        try check(token)
        return nil
    }
    func cachedArtworkURL(_ remote: URL) -> URL? { artworkLoader.cachedURL(remote) }
    func cachedArtworkFile(_ remote: URL) async -> URL? { await artworkLoader.cachedFile(remote) }
    func resolveArtworkFile(_ remote: URL, cachedOnly: Bool = false) async -> URL? {
        await artworkLoader.resolveFile(remote, cachedOnly: cachedOnly)
    }
    func requestArtwork(_ urls: [URL], demand: NeteaseArtworkCache.Demand = .standard) {
        artworkLoader.request(urls, demand: demand)
    }
    private func cacheArtwork(_ urls: [URL], token: UUID, demand: NeteaseArtworkCache.Demand = .prefetch) {
        guard sessionScope.isCurrent(token) else { return }
        artworkLoader.request(urls, notifyCached: false, demand: demand)
    }
    private func cachedPortraitURL(_ remote: URL) -> URL? {
        artworkCache.cachedURL(for: remote, scope: scope, maxPixelSize: NeteaseArtworkURL.avatarPixelSize)
    }
    private func cachedPortraitFile(_ remote: URL) async -> URL? {
        guard isReady, !Task.isCancelled else { return nil }
        let token = revision, owner = scope
        let file = await artworkCache.cachedFileURL(for: remote, scope: owner, maxPixelSize: NeteaseArtworkURL.avatarPixelSize)
        guard isReady, sessionScope.isCurrent(token), owner == scope else { return nil }
        return file
    }
    private func recordKnownPortraits(_ artists: [NeteaseArtistReference], token: UUID) {
        guard token == revision, isReady else { return }
        let now = Date()
        let owner = scope
        var toPersist: [(Int64, PortraitMetadata)] = []
        for artist in artists {
            guard artist.id > 0, let url = artist.artworkURL, Self.isArtistPortrait(url) else { continue }
            if portraitMetadata[artist.id]?.url != url {
                let metadata = PortraitMetadata(url: url, checkedAt: now)
                portraitMetadata[artist.id] = metadata
                portraitFiles[artist.id] = cachedPortraitURL(url)
                toPersist.append((artist.id, metadata))
            } else if portraitFiles[artist.id] == nil, let file = cachedPortraitURL(url) {
                portraitFiles[artist.id] = file
            }
        }
        guard !toPersist.isEmpty else { return }
        _ = sessionScope.task { [portraitCache] in
            for (id, metadata) in toPersist {
                guard !Task.isCancelled else { return }
                try? await portraitCache.save(metadata, scope: owner, key: String(id))
            }
        }
    }
    private func startPortraitImageDownload(_ remote: URL, owner: String, token: UUID,
                                            demand: NeteaseArtworkCache.Demand) {
        guard sessionScope.isCurrent(token), owner == scope, remote.scheme == "https" else { return }
        if cachedPortraitURL(remote) != nil {
            notifyArtworkChange([remote])
            return
        }
        if let existing = portraitDownloadTasks[remote], demand.rank <= existing.demand.rank {
            return
        }
        let taskID = UUID()
        let task = sessionScope.task { [self] in
            defer {
                if token == revision, portraitDownloadTasks[remote]?.id == taskID {
                    portraitDownloadTasks[remote] = nil
                }
            }
            do {
                _ = try await artworkCache.imageURL(
                    for: remote,
                    scope: owner,
                    demand: demand,
                    maxPixelSize: NeteaseArtworkURL.avatarPixelSize
                )
                guard token == revision, owner == scope else { return }
                notifyArtworkChange([remote])
            } catch {
                guard token == revision, owner == scope, !Task.isCancelled else { return }
            }
        }
        portraitDownloadTasks[remote] = PortraitDownloadTask(id: taskID, demand: demand, task: task)
    }
    private struct PortraitMetadata: Codable, Sendable {
        let url: URL?
        let checkedAt: Date
    }

    func knownPortraitURL(_ id: Int64) -> URL? {
        if subscribedArtistPortraitIndex == nil {
            var map: [Int64: URL] = Dictionary(minimumCapacity: subscribedArtists.count)
            for artist in subscribedArtists {
                if let url = artist.artworkURL, Self.isArtistPortrait(url), map[artist.id] == nil {
                    map[artist.id] = url
                }
            }
            subscribedArtistPortraitIndex = map
        }
        if let url = subscribedArtistPortraitIndex?[id] { return url }
        if let url = details[id]?.artist.artworkURL, Self.isArtistPortrait(url) { return url }
        if albumCreditPortraitIndex == nil {
            var map: [Int64: URL] = [:]
            for album in subscribedAlbums {
                for artist in album.artists ?? [] {
                    if let url = artist.artworkURL, Self.isArtistPortrait(url), map[artist.id] == nil {
                        map[artist.id] = url
                    }
                }
            }
            albumCreditPortraitIndex = map
        }
        return albumCreditPortraitIndex?[id]
    }

    private static func isArtistPortrait(_ url: URL) -> Bool {
        url.scheme == "https" && !NeteaseArtworkURL.isDefaultArtistAvatar(url)
    }

    func libraryPortraitFile(_ id: Int64) -> URL? {
        let metadata = portraitMetadata[id]
        if let known = knownPortraitURL(id), metadata?.url != known { return nil }
        return portraitFiles[id]
    }

    func prepareLibraryPortrait(_ id: Int64) async {
        guard id > 0, isReady, !Task.isCancelled, libraryPortraitFile(id) == nil else { return }
        let known = knownPortraitURL(id)
        if let remote = known ?? portraitMetadata[id]?.url {
            if let file = cachedPortraitURL(remote) {
                if portraitMetadata[id]?.url != remote {
                    portraitMetadata[id] = .init(url: remote, checkedAt: Date())
                }
                portraitFiles[id] = file
                return
            }
            if known != nil, portraitMetadata[id]?.url != remote {
                let metadata = PortraitMetadata(url: remote, checkedAt: Date())
                portraitFiles[id] = nil
                portraitMetadata[id] = metadata
                let owner = scope, key = String(id)
                _ = sessionScope.task { [portraitCache] in
                    try? await portraitCache.save(metadata, scope: owner, key: key)
                }
            }
            startPortraitImageDownload(remote, owner: scope, token: revision, demand: .foreground)
            return
        }
        let token = revision, consumer = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard token == revision, !Task.isCancelled else { continuation.resume(); return }
                if portraitTasks[id] == nil {
                    if let existingIndex = portraitQueue.firstIndex(of: id) {
                        portraitQueue.remove(at: existingIndex)
                    }
                    portraitQueue.append(id)
                }
                portraitWaiters[id, default: [:]][consumer] = continuation
                startPortraitRequests()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelPortraitConsumer(id, consumer: consumer, token: token) }
        }
    }

    private func cancelPortraitConsumer(_ id: Int64, consumer: UUID, token: UUID) {
        guard token == revision, let continuation = portraitWaiters[id]?.removeValue(forKey: consumer) else { return }
        continuation.resume()
        guard portraitWaiters[id]?.isEmpty == true else { return }
        portraitWaiters[id] = nil
        if portraitTasks[id] == nil { portraitQueue.removeAll { $0 == id } }
    }

    private func startPortraitRequests() {
        while portraitTasks.count < Self.maxConcurrentPortraitMetadataTasks && !portraitQueue.isEmpty {
            let id = portraitQueue.removeLast(), token = revision
            portraitTasks[id] = sessionScope.task { [self] in
                while true {
                    let previousURL = knownPortraitURL(id)
                    await resolveLibraryPortrait(id, token: token)
                    guard token == revision else { return }
                    guard portraitWaiters[id] != nil, let updatedURL = knownPortraitURL(id),
                          updatedURL != previousURL else { break }
                    portraitRetryAfter[id] = nil
                }
                portraitTasks[id] = nil
                if let waiters = portraitWaiters.removeValue(forKey: id) {
                    for waiter in waiters.values { waiter.resume() }
                }
                startPortraitRequests()
            }
        }
    }

    private func savedPortraitMetadata(_ id: Int64, token: UUID) async throws -> PortraitMetadata? {
        if let saved = portraitMetadata[id] { return saved }
        let saved = try? await portraitCache.load(PortraitMetadata.self, scope: scope, key: String(id))
        try check(token)
        if let saved { return saved }
        let page = try? await pageCache.load(ArtistPage.self, scope: scope, key: "artist:\(id)")
        try check(token)
        guard let artist = page?.detail?.artist, artist.id == id,
              let url = artist.artworkURL, Self.isArtistPortrait(url) else { return nil }
        return .init(url: url, checkedAt: Date())
    }

    func restoreCachedLibraryPortrait(_ id: Int64, session token: UUID) async -> URL? {
        guard isReady, sessionScope.isCurrent(token) else { return nil }
        if let existing = libraryPortraitFile(id) { return existing }
        let known = knownPortraitURL(id)
        let metadata: PortraitMetadata?
        if let known { metadata = .init(url: known, checkedAt: Date()) }
        else { metadata = try? await savedPortraitMetadata(id, token: token) }
        guard let metadata, let remote = metadata.url, sessionScope.isCurrent(token),
              let file = await cachedPortraitFile(remote), sessionScope.isCurrent(token),
              knownPortraitURL(id) == known else { return nil }
        portraitMetadata[id] = metadata
        portraitFiles[id] = file
        return file
    }

    private func resolveLibraryPortrait(_ id: Int64, token: UUID) async {
        let owner = scope, key = String(id)
        do {
            try check(token)
            let known = knownPortraitURL(id)
            if let retry = portraitRetryAfter[id], retry > Date(), known == nil || known == portraitMetadata[id]?.url { return }
            let metadata: PortraitMetadata
            let shouldPersist: Bool
            if let url = known {
                metadata = .init(url: url, checkedAt: Date())
                shouldPersist = portraitMetadata[id]?.url != url
            } else {
                let saved = try await savedPortraitMetadata(id, token: token)
                let cached: URL?
                if let remote = saved?.url {
                    cached = await cachedPortraitFile(remote)
                    try check(token)
                } else { cached = nil }
                if let saved, cached != nil || Date().timeIntervalSince(saved.checkedAt) < 86_400 {
                    metadata = saved
                    shouldPersist = false
                } else if let retry = portraitMetadataRetryAfter, retry > Date() {
                    if let saved, saved.url != nil {
                        metadata = saved
                        shouldPersist = false
                    } else {
                        return
                    }
                } else {
                    let url: URL?
                    do {
                        url = try await client.artistPortraitURL(id: id, credential: credential)
                    } catch let error where Self.isRateLimitedError(error) {
                        try check(token)
                        let step = min(portraitMetadataBackoffStep, Self.portraitMetadataBackoffSchedule.count - 1)
                        let delay = Self.portraitMetadataBackoffSchedule[step]
                        portraitMetadataBackoffStep = min(portraitMetadataBackoffStep + 1, Self.portraitMetadataBackoffSchedule.count - 1)
                        portraitMetadataRetryAfter = Date().addingTimeInterval(delay)
                        throw error
                    }
                    try check(token)
                    portraitMetadataBackoffStep = 0
                    portraitMetadataRetryAfter = nil
                    metadata = .init(url: url.flatMap { Self.isArtistPortrait($0) ? $0 : nil }, checkedAt: Date())
                    shouldPersist = true
                }
            }
            if portraitMetadata[id]?.url != metadata.url { portraitFiles[id] = nil }
            portraitMetadata[id] = metadata
            if shouldPersist {
                try? await portraitCache.save(metadata, scope: owner, key: key)
                try check(token)
            }
            if let remote = metadata.url {
                if let file = cachedPortraitURL(remote) {
                    if portraitFiles[id] != file { portraitFiles[id] = file }
                } else {
                    startPortraitImageDownload(remote, owner: owner, token: token, demand: .foreground)
                }
            }
        } catch {
            guard token == revision, !Task.isCancelled else { return }
            sessionScope.report(error, revision: token, signedIn: credential != nil)
            if !Self.isRateLimitedError(error) {
                portraitRetryAfter[id] = Date().addingTimeInterval(15)
            }
        }
    }

    private static func isRateLimitedError(_ error: Error) -> Bool {
        if let accountError = error as? NeteaseAccountError {
            return accountError == .server(-460) || accountError == .server(429) || accountError == .http(429)
        }
        if let webError = error as? NeteaseWebResponseError {
            return webError.code == -460 || webError.code == 429
        }
        return false
    }

    private func notifyArtworkChange(_ urls: Set<URL>) {
        if portraitArtistIDsByURL == nil {
            var index: [URL: Set<Int64>] = Dictionary(minimumCapacity: portraitMetadata.count)
            for (id, metadata) in portraitMetadata {
                if let remote = metadata.url {
                    index[remote, default: []].insert(id)
                }
            }
            portraitArtistIDsByURL = index
        }
        if let reverse = portraitArtistIDsByURL {
            for remote in urls {
                guard let ids = reverse[remote] else { continue }
                let file = cachedPortraitURL(remote)
                for id in ids {
                    if portraitFiles[id] != file { portraitFiles[id] = file }
                }
            }
        }
        onArtworkChange?(urls)
    }

    fileprivate struct ArtistPage: Codable, Sendable {
        let detail: NeteaseArtistDetail?
        let biography: String?
        let releases: [NeteaseArtistAlbum]?
        let similar: [NeteaseArtistReference]?
        let refreshedAt: [String: Date]
    }
    fileprivate struct AlbumPage: Codable, Sendable { let detail: NeteaseArtistAlbumDetail; let refreshedAt: Date? }
    func albumAddedDate(_ id: Int64) -> Date? { albumAdditions.date(id) }

    private struct Subscriptions: Codable, Sendable {
        let artists: [NeteaseArtistReference]; let albums: [NeteaseArtistAlbum]; let refreshedAt: [String: Date]
        var albumAdditions: AlbumLibraryAdditions? = nil
    }
    private func save(_ resource: String) {
        let parts = resource.split(separator: ":")
        if ["artist", "biography", "releases", "similar"].contains(parts.first.map(String.init) ?? ""), let id = parts.last.flatMap({ Int64($0) }) {
            let keys = ["artist:\(id)", "biography:\(id)", "releases:\(id)", "similar:\(id)"]
            save(ArtistPage(detail: details[id], biography: biographies[id], releases: releases[id], similar: similar[id],
                            refreshedAt: keys.reduce(into: [:]) { result, key in result[key] = refreshedAt[key] }), key: "artist:\(id)")
        } else if resource.hasPrefix("album:"), let id = parts.last.flatMap({ Int64($0) }), let detail = albums[id] {
            save(AlbumPage(detail: detail, refreshedAt: refreshedAt[resource]), key: resource)
        } else if resource.hasPrefix("subscriptions") || resource.hasPrefix("write:") {
            save(Subscriptions(artists: subscribedArtists, albums: subscribedAlbums,
                               refreshedAt: refreshedAt.filter { $0.key.hasPrefix("subscriptions:") }, albumAdditions: albumAdditions), key: "subscriptions")
        }
    }
    func waitForCacheWrites() async { await cacheWriter.flush() }

    private func save<Value: Encodable & Sendable>(_ value: Value, key: String) {
        cacheWriter.save(value, scope: scope, key: key) { [weak self] error in
            self?.errors["cache"] = error.localizedDescription
        }
    }
    private static func mergingSubscriptions<Item: Identifiable>(_ fetched: [Item], current: [Item],
                                                                 writes: [Int64: Int], since readVersion: Int) -> [Item]
    where Item.ID == Int64 {
        let protectedIDs = Set(writes.compactMap { $0.value > readVersion ? $0.key : nil })
        guard !protectedIDs.isEmpty else { return fetched }
        var protectedItems = Dictionary(current.lazy.filter { protectedIDs.contains($0.id) }.map { ($0.id, $0) },
                                        uniquingKeysWith: { first, _ in first })
        var result = fetched.compactMap { item in
            protectedIDs.contains(item.id) ? protectedItems.removeValue(forKey: item.id) : item
        }
        result.append(contentsOf: current.filter { protectedItems[$0.id] != nil })
        return result
    }

    private static func changedArtistIDs(_ old: [NeteaseArtistReference], _ new: [NeteaseArtistReference]) -> Set<Int64> {
        let previous = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] }
    }
    private static func changedAlbumIDs(_ old: [NeteaseArtistAlbum], _ new: [NeteaseArtistAlbum]) -> Set<Int64> {
        let previous = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(previous.keys).union(current.keys).filter { id in
            guard let old = previous[id], let new = current[id] else { return true }
            return !sameAlbums([old], [new])
        }
    }
    private static func sameAlbums(_ lhs: [NeteaseArtistAlbum], _ rhs: [NeteaseArtistAlbum]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.id == $1.id && $0.title == $1.title && $0.artist == $1.artist && $0.artworkURL == $1.artworkURL
                && $0.publishTime == $1.publishTime && $0.type == $1.type && $0.trackCount == $1.trackCount
                && $0.artists == $1.artists
        }
    }
}
