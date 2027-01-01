import Foundation
import Observation

@MainActor @Observable
final class NeteaseDownloadStore {
    typealias IndexWriter = @Sendable (Data, URL) async throws -> Void
    typealias Processor = @Sendable (URL, String, DownloadedAudioTags.Metadata, URL) async throws -> URL
    var states: [Int64: NeteaseDownloadState] = [:]
    @ObservationIgnored private var recordSongIDsByPath: [String: Int64]?
    @ObservationIgnored private var allRecordsByPath: [String: NeteaseDownloadRecord]?
    /// All persisted download records across every account (plus any legacy unowned records).
    var allRecords: [NeteaseDownloadKey: NeteaseDownloadRecord] = [:] {
        didSet { allRecordsByPath = nil }
    }
    /// Active-account-scoped download records (`ownerID == userID`). Empty when signed out.
    var records: [Int64: NeteaseDownloadRecord] = [:] {
        didSet { recordSongIDsByPath = nil }
    }
    /// Legacy records without an owner ID (treated as local-file assets; never leaked into accounts).
    private(set) var unownedRecords: [Int64: NeteaseDownloadRecord] = [:]
    struct DownloadedStorageSummary: Equatable, Sendable {
        var songCount: Int = 0
        var totalBytes: Int64 = 0
    }

    var availableFileIDs: Set<Int64> = []
    private(set) var downloadedStorage = DownloadedStorageSummary()
    /// All persisted download collections across every account.
    var allCollections: [NeteaseDownloadCollectionKey: NeteaseDownloadCollection] = [:]
    /// Active-account-scoped download collections (`ownerID == userID`). Empty when signed out.
    var collections: [String: NeteaseDownloadCollection] = [:]
    var isRestored = false
    private(set) var storageRestoreError: String?
    var error: String?
    var userID: Int64?
    @ObservationIgnored let sessionScope = NeteaseSessionScope()
    var sessionRevision: UUID { sessionScope.revision }
    var quality: NeteaseMusicQuality {
        didSet { defaults.set(quality.rawValue, forKey: AppDefaultsKey.neteaseDownloadQuality) }
    }
    var allowsCellular: Bool {
        didSet {
            defaults.set(allowsCellular, forKey: AppDefaultsKey.neteaseDownloadCellular)
            guard oldValue != allowsCellular else { return }
            onChange?()
            Task { await restartTransfersForNetworkPolicy() }
        }
    }
    @ObservationIgnored let artworkSession = URLSession(configuration: NeteaseAccountClient.sessionConfiguration())
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onProgressChanged: ((Int64) -> Void)?
    @ObservationIgnored var onFileCommitted: ((String, Data?) -> Void)?
    @ObservationIgnored var onRecordsChanged: (() -> Void)?
    /// Called with the audio/lyrics file URLs unlinked by `remove(songIDs:)` so playback can drop preloaded nodes.
    @ObservationIgnored var onFilesRemoved: (([URL]) -> Void)?
    /// Called with removed download records before their provenance entries are cleared so backing state and local file cache stay in sync.
    @ObservationIgnored var onRecordsRemoved: (([NeteaseDownloadRecord]) -> Void)?
    @ObservationIgnored var resumeBackgroundSession: (() async -> Void)?
    let musicDirectory: URL
    @ObservationIgnored let directory: URL
    @ObservationIgnored let client: NeteaseMusicClient
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let transport: NeteaseDownloadTransport
    @ObservationIgnored private var nonCellularPathUnavailable = false
    @ObservationIgnored let process: Processor
    @ObservationIgnored let writeIndex: IndexWriter
    @ObservationIgnored var committingJobs: Set<UUID> = []
    @ObservationIgnored var session: NeteaseSavedSession?
    @ObservationIgnored var jobs: [UUID: NeteaseDownloadJob] = [:]
    @ObservationIgnored var jobIDsBySong: [Int64: Set<UUID>] = [:]
    @ObservationIgnored var restoredStagedIDs: Set<UUID> = []
    @ObservationIgnored var workers: [UUID: Task<Void, Never>] = [:]
    // Only jobs created in this session have provable owners. Snapshots and UI progress
    // cannot establish which playlist (if any) requested a restored job.
    @ObservationIgnored var jobSources: [UUID: Set<String>] = [:]
    private struct PlanningTask {
        let id: UUID
        let task: Task<Void, Error>
        var removedSongIDs: Set<Int64> = []
    }
    @ObservationIgnored private var plans: [String: PlanningTask] = [:]
    // Another worker can call pump() while a plan is writing its initial snapshot.
    @ObservationIgnored var unpersistedJobIDs: Set<UUID> = []
    // A restored task without a verifiable request policy must go through reconciliation.
    @ObservationIgnored var transferring: [UUID: Bool?] = [:]
    @ObservationIgnored var eventsBeforeRestore: [NeteaseDownloadTransport.Event] = []
    @ObservationIgnored var changingSession = false
    @ObservationIgnored var changingNetwork = false
    @ObservationIgnored var hasActivated = false
    @ObservationIgnored var persistenceTask: Task<Void, Error>?
    @ObservationIgnored private var restoreTask: Task<Void, Never>?

    struct Snapshot: Codable, Sendable {
        var records: [NeteaseDownloadRecord]
        var collections: [NeteaseDownloadCollection]
        var jobs: [NeteaseDownloadJob]
    }

    init(client: NeteaseMusicClient = NeteaseMusicClient(),
         directory: URL = AppStoragePaths.neteaseDownloads,
         musicDirectory: URL = AppStoragePaths.music,
         defaults: UserDefaults = .standard, transport: NeteaseDownloadTransport? = nil,
         process: @escaping Processor = NeteaseDownloadStore.prepare,
         writeIndex: @escaping IndexWriter = NeteaseDownloadStore.writeIndexFile) {
        self.client = client; self.directory = directory; self.musicDirectory = musicDirectory; self.defaults = defaults
        self.quality = defaults.string(forKey: AppDefaultsKey.neteaseDownloadQuality).flatMap(NeteaseMusicQuality.init(rawValue:)) ?? .lossless
        self.allowsCellular = defaults.object(forKey: AppDefaultsKey.neteaseDownloadCellular) as? Bool ?? true
        self.transport = transport ?? NeteaseDownloadTransport(spool: directory.appending(path: "Transfers"))
        self.process = process; self.writeIndex = writeIndex
        self.transport.onEvent = { [weak self] in self?.receive($0) }
        self.transport.onFinishedEvents = { [weak self] ids in
            await self?.finishBackgroundDelivery(ids)
        }
    }

    func updateNonCellularPath(unavailable: Bool) {
        guard nonCellularPathUnavailable != unavailable else { return }
        nonCellularPathUnavailable = unavailable
        if !allowsCellular { onChange?() }
    }

    func presentationState(_ state: NeteaseDownloadState) -> NeteaseDownloadState {
        guard !allowsCellular, nonCellularPathUnavailable else { return state }
        switch state {
        case .queued, .downloading: return .waiting
        default: return state
        }
    }

    nonisolated private static func prepare(_ source: URL, _ type: String, _ tags: DownloadedAudioTags.Metadata,
                                           _ staging: URL) async throws -> URL {
        let file = try await NeteaseDownloadedAudio.prepare(source, declaredType: type, staging: staging)
        do {
            try await DownloadedAudioTags.write(tags, to: file)
            try Task.checkCancellation()
            return file
        } catch { try? FileManager.default.removeItem(at: file); throw error }
    }

    @concurrent private static func readSnapshot(from directory: URL) async throws -> Snapshot? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try AtomicJSONStore.read(Snapshot.self, from: directory.appending(path: "index.json"))
    }

    func restore() async {
        if let restoreTask { await restoreTask.value; return }
        guard !isRestored else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRestore()
        }
        restoreTask = task
        await task.value
        restoreTask = nil
    }

    func setRecord(_ record: NeteaseDownloadRecord?, for key: NeteaseDownloadKey) {
        allRecords[key] = record
        if key.ownerID == nil {
            unownedRecords[key.songID] = record
        } else if key.ownerID == userID {
            records[key.songID] = record
        }
    }

    func setCollection(_ collection: NeteaseDownloadCollection?, for key: NeteaseDownloadCollectionKey) {
        allCollections[key] = collection
        if key.ownerID == userID {
            let shortKey = "\(key.kind.rawValue):\(key.id)"
            collections[shortKey] = collection
        }
    }

    func syncActiveOwnerViews() {
        var nextActiveRecords: [Int64: NeteaseDownloadRecord] = [:]
        var nextUnownedRecords: [Int64: NeteaseDownloadRecord] = [:]
        for record in allRecords.values {
            if record.ownerID == nil {
                nextUnownedRecords[record.songID] = record
            } else if record.ownerID == userID {
                nextActiveRecords[record.songID] = record
            }
        }
        if records != nextActiveRecords { records = nextActiveRecords }
        if unownedRecords != nextUnownedRecords { unownedRecords = nextUnownedRecords }
        var nextCollections: [String: NeteaseDownloadCollection] = [:]
        if let userID {
            for collection in allCollections.values where collection.ownerID == userID {
                nextCollections[collection.key] = collection
            }
        }
        if collections != nextCollections { collections = nextCollections }
    }

    var allOwnedPathToLogicalID: [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(allRecords.count)
        for record in allRecords.values where record.ownerID != nil {
            map[record.relativePath] = record.canonicalLogicalID
        }
        return map
    }

    func record(forOwner ownerID: Int64, songID: Int64) -> NeteaseDownloadRecord? {
        allRecords[.init(ownerID: ownerID, songID: songID)]
    }

    func resource(forOwner ownerID: Int64, songID: Int64) -> URL? {
        guard let record = record(forOwner: ownerID, songID: songID),
              let url = try? ownedFile(record.relativePath),
              Self.isRegularFile(url) else { return nil }
        return url
    }

    private func performRestore() async {
        do {
            let snapshot = try await Self.readSnapshot(from: directory)
            if let snapshot {
                allCollections = Dictionary(
                    snapshot.collections.map { ($0.collectionKey, $0) },
                    uniquingKeysWith: { _, last in last }
                )
                var collectionOwnersBySong: [Int64: Set<Int64>] = [:]
                for collection in allCollections.values {
                    for songID in collection.orderedSongIDs {
                        collectionOwnersBySong[songID, default: []].insert(collection.ownerID)
                    }
                }
                var restoredRecords: [NeteaseDownloadKey: NeteaseDownloadRecord] = [:]
                restoredRecords.reserveCapacity(snapshot.records.count)
                for var record in snapshot.records {
                    if record.ownerID == nil,
                       let owners = collectionOwnersBySong[record.songID],
                       owners.count == 1,
                       let soleOwner = owners.first {
                        record.ownerID = soleOwner
                    }
                    restoredRecords[record.downloadKey] = record
                }
                allRecords = restoredRecords
                syncActiveOwnerViews()
                for job in snapshot.jobs { updateJob(job.id, to: job) }
            }
            transferring = await transport.activeTransferPolicies()
            for job in jobs.values {
                if job.cancelled { continue }
                if userID == nil || job.ownerID == userID {
                    states[job.metadata.song.id] = job.error.map(NeteaseDownloadState.failed) ?? .queued
                }
                if let persisted = job.sources {
                    jobSources[job.id] = persisted
                } else if job.isSongSelection == true {
                    jobSources[job.id] = [Self.selectionSourceKey]
                } else {
                    let inferred = Set(allCollections.values.compactMap { collection in
                        collection.ownerID == job.ownerID && collection.orderedSongIDs.contains(job.metadata.song.id)
                            ? collection.key : nil
                    })
                    if !inferred.isEmpty { jobSources[job.id] = inferred }
                }
            }
            let available = records.isEmpty ? Set<Int64>() : await Self.availableSongIDs(records: records, musicDirectory: musicDirectory)
            availableFileIDs = available
            for id in available { states[id] = .downloaded }
            for id in jobs.keys where transferring[id] == nil {
                let filename = Self.transferFilename(id)
                if Self.isDirectory(transport.spool), Self.isRegularFile(transferFile(id)) {
                    jobs[id]?.stagedFilename = filename
                }
                if jobs[id]?.stagedFilename != nil { restoredStagedIDs.insert(id) }
            }
            if snapshot != nil {
                recoverStaging(keeping: Set(jobs.keys).union(transferring.keys))
            }
            if error == storageRestoreError { error = nil }
            storageRestoreError = nil
            isRestored = true
            let buffered = eventsBeforeRestore; eventsBeforeRestore = []
            for event in buffered { receive(event) }
            onRecordsChanged?(); onChange?()
        } catch {
            _ = await transport.activeTransferPolicies()
            AppLogger.failure(AppLogger.download, "download.index.restore", error: error)
            let message = "读取下载记录失败：\(error.localizedDescription)"
            storageRestoreError = message
            self.error = message
            onChange?()
        }
    }

    func activate(_ saved: NeteaseSavedSession?) async {
        await restore()
        guard isRestored, !Task.isCancelled else { return }
        let sameIdentity = userID == saved?.profile.userID && session?.credential == saved?.credential
        if hasActivated, !changingSession, sameIdentity {
            session = saved
            await restartTransfersForNetworkPolicy()
            return
        }
        changingSession = true
        let revision = sessionScope.advance()
        session = saved; userID = saved?.profile.userID
        syncActiveOwnerViews()
        let obsolete = Set(jobs.values.filter {
            $0.cancelled || $0.ownerID != saved?.profile.userID || (hasActivated && !sameIdentity)
        }.map(\.id))
        for id in obsolete { jobs[id]?.cancelled = true }
        let transfers = obsolete.union(transferring.keys.filter { jobs[$0] == nil })
        let drain = sessionScope.cancelAndDrain { await self.transport.cancel(ids: transfers) }
        await drain.value
        guard sessionRevision == revision else { return }
        plans = [:]; workers = [:]
        for id in transfers { transferring.removeValue(forKey: id) }
        for id in obsolete {
            guard let job = jobs[id] else { continue }
            cleanupTransfer(job)
            updateJob(id, to: nil)
        }
        jobSources = jobSources.filter { jobs[$0.key] != nil }
        let activeSnapshot = records
        let available = activeSnapshot.isEmpty ? Set<Int64>() : await Self.availableSongIDs(records: activeSnapshot, musicDirectory: musicDirectory)
        guard sessionRevision == revision else { return }
        availableFileIDs = available
        var nextStates: [Int64: NeteaseDownloadState] = [:]
        for job in jobs.values where !job.cancelled && job.ownerID == userID {
            nextStates[job.metadata.song.id] = job.error.map(NeteaseDownloadState.failed) ?? .queued
        }
        for id in available { nextStates[id] = .downloaded }
        states = nextStates
        hasActivated = true; changingSession = false
        do { try await persist() }
        catch { if sessionRevision == revision { self.error = error.localizedDescription } }
        guard sessionRevision == revision else { return }
        onRecordsChanged?(); onChange?()
        await restartTransfersForNetworkPolicy()
    }

    func enqueue(songIDs: [Int64], localPlaylistID: String? = nil) async throws {
        let ids = Array(Set(songIDs)).sorted()
        if ids.count == 1, let songID = ids.first {
            AppLogger.download.notice("action.download.enqueue kind=song song_id=\(songID)")
        } else {
            AppLogger.download.notice("action.download.enqueue kind=songs count=\(ids.count)")
        }
        try await plan(key: Self.songPlanKey(ids, localPlaylistID: localPlaylistID), isSongSelection: localPlaylistID == nil) { saved in
            let values = try await self.downloadSongs(ids: ids, credential: saved.credential)
            return (values, nil)
        }
    }

    nonisolated static let selectionSourceKey = "selection"

    func ownedSources(for songID: Int64) -> Set<String> {
        guard let ids = jobIDsBySong[songID] else { return [] }
        var result: Set<String> = []
        for id in ids {
            guard let job = jobs[id], !job.cancelled else { continue }
            if let sources = jobSources[id] {
                result.formUnion(sources)
            }
        }
        return result
    }

    func isSongSelection(_ songID: Int64) -> Bool {
        jobIDsBySong[songID]?.contains { id in
            guard let job = jobs[id] else { return false }
            return !job.cancelled && job.isSongSelection == true
        } == true
    }

    private static func songPlanKey(_ sortedIDs: [Int64], localPlaylistID: String?) -> String {
        if let localPlaylistID { return "local:\(localPlaylistID)" }
        return "songs:" + sortedIDs.map(String.init).joined(separator: ",")
    }

    func enqueueAlbum(id: Int64) async throws {
        AppLogger.download.notice("action.download.enqueue kind=album album_id=\(id)")
        try await plan(key: "album:\(id)") { saved in
            let detail = try await self.client.albumDetail(id: id, credential: saved.credential)
            var values = try await self.downloadSongs(ids: detail.songs.map(\.id), credential: saved.credential)
            for index in values.indices {
                values[index].albumArtist = detail.album.artist
                if values[index].trackNumber == 0 { values[index].trackNumber = index + 1 }
            }
            return (values, .init(kind: .album, id: id, ownerID: saved.profile.userID,
                                 title: detail.album.title, artist: detail.album.artist, orderedSongIDs: detail.songs.map(\.id)))
        }
    }

    func enqueuePlaylist(id: Int64) async throws {
        AppLogger.download.notice("action.download.enqueue kind=playlist playlist_id=\(id)")
        try await plan(key: "playlist:\(id)") { saved in
            let detail = try await self.client.detail(id: id, credential: saved.credential, trackLimit: 0)
            let values = try await self.downloadSongs(ids: detail.orderedTrackIDs, credential: saved.credential)
            return (values, .init(kind: .playlist, id: id, ownerID: saved.profile.userID,
                                 title: detail.playlist.title, artist: detail.playlist.creator, orderedSongIDs: detail.orderedTrackIDs))
        }
    }

    private func downloadSongs(ids: [Int64], credential: NeteaseCredential) async throws -> [NeteaseDownloadSong] {
        try await client.downloadSongs(ids: ids, credential: credential,
            onAuthenticationRequired: sessionScope.authenticationHandler(signedIn: true))
    }

    private func plan(key: String, isSongSelection: Bool = false, build: @escaping @MainActor (NeteaseSavedSession) async throws -> ([NeteaseDownloadSong], NeteaseDownloadCollection?)) async throws {
        try Task.checkCancellation()
        if let plan = plans[key] { return try await plan.task.value }
        guard let saved = session, !changingSession else { throw NeteaseAccountError.authenticationRequired }
        let revision = sessionRevision, selectedQuality = quality, planID = UUID()
        let task = sessionScope.throwingTask { [weak self] in
            guard let self else { return }
            let (songs, collection): ([NeteaseDownloadSong], NeteaseDownloadCollection?)
            do {
                (songs, collection) = try await build(saved)
            } catch {
                AppLogger.failure(AppLogger.download, "download.plan.prepare", error: error)
                self.sessionScope.report(error, revision: revision, signedIn: true)
                throw error
            }
            try Task.checkCancellation()
            guard self.sessionRevision == revision else { throw NeteaseDownloadError.accountChanged }
            guard !songs.isEmpty else { throw NeteaseDownloadError.unavailable }
            var existingRecords: [Int64: NeteaseDownloadRecord] = [:]
            for song in songs {
                let id = song.song.id
                existingRecords[id] = self.records[id]
            }
            let checkedFiles = existingRecords.isEmpty ? [] : await Self.availableSongIDs(
                records: existingRecords, musicDirectory: self.musicDirectory)
            try Task.checkCancellation()
            guard self.sessionRevision == revision else { throw NeteaseDownloadError.accountChanged }
            let oldCollection = collection.flatMap { self.collections[$0.key] }
            let source = isSongSelection ? Self.selectionSourceKey : key
            var sharedJobs: [(id: UUID, previousSources: Set<String>?)] = []
            var adoptedJobs: [UUID] = []
            var replacedJobs: [(job: NeteaseDownloadJob, sources: Set<String>?)] = []
            var addedJobs: [Int64: NeteaseDownloadJob] = [:]
            var songsWithStoppingJobs = Set<Int64>()
            var oldStates: [Int64: NeteaseDownloadState] = [:]
            var submittedStates: [Int64: NeteaseDownloadState] = [:]
            if let collection { self.setCollection(collection, for: collection.collectionKey) }
            for metadata in songs {
                let songID = metadata.song.id
                let nextState: NeteaseDownloadState
                let hasFile = self.records[songID] == existingRecords[songID]
                    ? checkedFiles.contains(songID) : self.availableFileIDs.contains(songID)
                if hasFile {
                    nextState = .downloaded
                } else {
                    let previousJobs = self.jobIDsBySong[songID, default: []].compactMap { self.jobs[$0] }
                    if let active = previousJobs.first(where: { !$0.cancelled && $0.error == nil }) {
                        let previousSources = self.jobSources[active.id]
                        if self.jobSources[active.id, default: []].insert(source).inserted {
                            sharedJobs.append((active.id, previousSources))
                            self.jobs[active.id]?.sources = self.jobSources[active.id]
                        }
                        if !isSongSelection, active.isSongSelection == true {
                            self.jobs[active.id]?.isSongSelection = false
                            adoptedJobs.append(active.id)
                        }
                        continue
                    }
                    if previousJobs.contains(where: \.cancelled) { songsWithStoppingJobs.insert(songID) }
                    var initialSources: Set<String> = [source]
                    for previous in previousJobs where !previous.cancelled {
                        let previousSources = self.jobSources[previous.id]
                        if let previousSources { initialSources.formUnion(previousSources) }
                        replacedJobs.append((previous, previousSources))
                        self.updateJob(previous.id, to: nil)
                    }
                    let effectiveSongSelection = initialSources == [Self.selectionSourceKey]
                    let job = NeteaseDownloadJob(id: UUID(), ownerID: saved.profile.userID, metadata: metadata,
                                                requestedQuality: selectedQuality, isSongSelection: effectiveSongSelection,
                                                sources: initialSources)
                    addedJobs[songID] = job
                    self.updateJob(job.id, to: job)
                    self.jobSources[job.id] = initialSources
                    nextState = .queued
                }
                if submittedStates[songID] == nil { oldStates[songID] = self.states[songID] }
                submittedStates[songID] = nextState
                self.states[songID] = nextState
            }
            let newJobIDs = addedJobs.values.map(\.id)
            self.unpersistedJobIDs.formUnion(newJobIDs)
            let write = self.enqueuePersistence()
            do {
                defer { self.unpersistedJobIDs.subtract(newJobIDs) }
                try await write.value
            } catch {
                for entry in sharedJobs {
                    self.jobSources[entry.id] = entry.previousSources
                    self.jobs[entry.id]?.sources = entry.previousSources
                }
                for id in adoptedJobs { self.jobs[id]?.isSongSelection = true }
                var restoredCollection = false
                if let collection, self.collections[collection.key] == collection {
                    self.setCollection(oldCollection, for: collection.collectionKey)
                    restoredCollection = oldCollection != collection
                }
                let rolledBackSongs = Set(addedJobs.compactMap { songID, job -> Int64? in
                    guard self.jobs[job.id] == job else { return nil }
                    self.updateJob(job.id, to: nil)
                    return songID
                })
                for entry in replacedJobs where rolledBackSongs.contains(entry.job.metadata.song.id) && self.jobs[entry.job.id] == nil {
                    self.updateJob(entry.job.id, to: entry.job)
                    self.jobSources[entry.job.id] = entry.sources
                }
                for (id, state) in submittedStates where self.states[id] == state {
                    guard addedJobs[id] == nil || rolledBackSongs.contains(id) else { continue }
                    if songsWithStoppingJobs.contains(id), self.jobIDsBySong[id] == nil {
                        self.states.removeValue(forKey: id)
                    } else {
                        self.states[id] = oldStates[id]
                    }
                }
                if self.persistenceTask != write, restoredCollection || !rolledBackSongs.isEmpty || !adoptedJobs.isEmpty || !sharedJobs.isEmpty {
                    // A newer write may still contain changes from this failed plan.
                    try? await self.persist()
                }
                throw error
            }
            for entry in replacedJobs where self.jobs[entry.job.id] == nil { self.cleanupTransfer(entry.job) }
            try Task.checkCancellation()
            guard self.sessionRevision == revision else { throw NeteaseDownloadError.accountChanged }
            for (id, record) in existingRecords where self.records[id] == record {
                if checkedFiles.contains(id) { self.availableFileIDs.insert(id) }
                else { self.availableFileIDs.remove(id) }
            }
            self.error = nil
            if let plan = self.plans[key], plan.id == planID {
                self.plans.removeValue(forKey: key)
                if !plan.removedSongIDs.isEmpty {
                    self.applyPlaylistRemovals(key: key, songIDs: plan.removedSongIDs)
                }
            }
            self.onRecordsChanged?(); self.onChange?(); self.pump()
        }
        plans[key] = PlanningTask(id: planID, task: task)
        defer { if plans[key]?.id == planID { plans.removeValue(forKey: key) } }
        do { try await task.value }
        catch {
            if sessionRevision != revision || task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            self.error = error.localizedDescription
            throw error
        }
    }

    private func cancelPlan(key: String) async {
        guard let plan = plans[key] else { return }
        plan.task.cancel()
        _ = await plan.task.result
        if plans[key]?.id == plan.id { plans.removeValue(forKey: key) }
    }

    func stopCollection(key: String) async {
        let revision = sessionRevision
        await cancelPlan(key: key)
        guard sessionRevision == revision else { return }
        await stopOwnedJobs(forSource: key)
    }

    /// 只移除合集记录；已下载的歌曲与歌词文件保留。
    func removeCollection(key: String) async throws {
        plans[key]?.task.cancel()
        guard let removed = collections[key] else { return }
        setCollection(nil, for: removed.collectionKey)
        onRecordsChanged?(); onChange?()
        do { try await persist() }
        catch {
            if collections[key] == nil {
                setCollection(removed, for: removed.collectionKey)
                onRecordsChanged?(); onChange?()
            }
            throw error
        }
        guard collections[key] == nil, removed.ownerID == userID else { return }
        await applyPlaylistRemovals(key: key, songIDs: Set(removed.orderedSongIDs))?.value
    }

    /// Called only for committed edits. A plan still resolving metadata may submit
    /// the original track list, so apply its edits before starting any workers.
    func playlistTracksRemoved(key: String, songIDs: Set<Int64>) {
        guard !changingSession, !songIDs.isEmpty else { return }
        if plans[key] != nil {
            plans[key]?.removedSongIDs.formUnion(songIDs)
            return
        }
        applyPlaylistRemovals(key: key, songIDs: songIDs)
    }

    @discardableResult
    private func applyPlaylistRemovals(key: String, songIDs: Set<Int64>) -> Task<Void, Never>? {
        let active = jobSources.compactMap { id, sources -> NeteaseDownloadJob? in
            guard sources.contains(key), let job = jobs[id], job.ownerID == userID,
                  !job.cancelled, job.error == nil, !committingJobs.contains(id) else { return nil }
            return job
        }
        guard !active.isEmpty else { return nil }
        var changed = false
        var stopping = Set<UUID>()
        for job in active where songIDs.contains(job.metadata.song.id) {
            let id = job.id
            jobSources[id]?.remove(key)
            jobs[id]?.sources = jobSources[id]
            changed = true
            if jobSources[id] == [Self.selectionSourceKey] { jobs[id]?.isSongSelection = true }
            if jobSources[id]?.isEmpty == true, job.isSongSelection != true,
               !availableFileIDs.contains(job.metadata.song.id) {
                stopping.insert(id)
            }
        }
        if let collection = collections[key], collection.ownerID == userID {
            let remaining = collection.orderedSongIDs.filter { !songIDs.contains($0) }
            if remaining.count != collection.orderedSongIDs.count {
                let updated: NeteaseDownloadCollection? = remaining.isEmpty ? nil : NeteaseDownloadCollection(
                    kind: collection.kind, id: collection.id, ownerID: collection.ownerID,
                    title: collection.title, artist: collection.artist, orderedSongIDs: remaining)
                setCollection(updated, for: collection.collectionKey)
                changed = true
                onRecordsChanged?()
            }
        }
        guard changed else { return nil }
        // Mark these exact jobs before yielding. A later request may reuse the song ID.
        let songs = Set(stopping.compactMap { jobs[$0]?.metadata.song.id })
        cancelJobs(stopping)
        onChange?()
        return Task { await finishStopping(stopping, songs: songs) }
    }

    func stopSongSelection(songIDs: [Int64], localPlaylistID: String? = nil) async {
        let revision = sessionRevision
        let ids = Array(Set(songIDs)).sorted()
        let key = Self.songPlanKey(ids, localPlaylistID: localPlaylistID)
        await cancelPlan(key: key)
        guard sessionRevision == revision else { return }
        if localPlaylistID != nil {
            await stopOwnedJobs(forSource: key)
        } else {
            await stop(songIDs: songIDs)
        }
    }

    private func stopOwnedJobs(forSource key: String) async {
        let owned = jobSources.compactMap { id, sources -> NeteaseDownloadJob? in
            guard sources.contains(key), let job = jobs[id], !job.cancelled else { return nil }
            return job
        }
        var changed = false
        var stopping = Set<UUID>()
        for job in owned {
            let id = job.id
            jobSources[id]?.remove(key)
            jobs[id]?.sources = jobSources[id]
            changed = true
            if jobSources[id] == [Self.selectionSourceKey] {
                jobs[id]?.isSongSelection = true
            }
            if (jobSources[id]?.isEmpty ?? true), !committingJobs.contains(id) {
                stopping.insert(id)
            }
        }
        var removedEmptyCollection = false
        if let collection = collections[key],
           !collection.orderedSongIDs.contains(where: { availableFileIDs.contains($0) || resource(songID: $0) != nil }) {
            setCollection(nil, for: collection.collectionKey)
            removedEmptyCollection = true
        }
        if !stopping.isEmpty {
            let songs = Set(stopping.compactMap { jobs[$0]?.metadata.song.id })
            cancelJobs(stopping)
            if removedEmptyCollection { onRecordsChanged?() }
            await finishStopping(stopping, songs: songs)
            return
        }
        guard changed || removedEmptyCollection else { return }
        do { try await persist() } catch { self.error = error.localizedDescription }
        if removedEmptyCollection { onRecordsChanged?() }
        onChange?()
    }

    func stop(songIDs: [Int64]) async {
        let songs = Set(songIDs)
        let ids = Set(songs.flatMap { jobIDsBySong[$0, default: []] })
        cancelJobs(ids)
        await finishStopping(ids, songs: songs)
    }

    private func cancelJobs(_ ids: Set<UUID>) {
        for id in ids { jobs[id]?.cancelled = true; workers[id]?.cancel() }
    }

    private func finishStopping(_ ids: Set<UUID>, songs: Set<Int64>) async {
        await transport.cancel(ids: ids)
        for id in ids {
            await workers[id]?.value
            if let job = jobs[id] { cleanupTransfer(job) }
            updateJob(id, to: nil)
        }
        for id in ids { transferring.removeValue(forKey: id) }
        for songID in songs where !availableFileIDs.contains(songID) {
            let hasCurrentJob = jobIDsBySong[songID, default: []].contains { jobs[$0]?.cancelled == false }
            if !hasCurrentJob { states.removeValue(forKey: songID) }
        }
        do { try await persist() } catch { self.error = error.localizedDescription }
        onChange?(); pump()
    }

    /// Removes downloaded files and clears their index records after notifying `onRecordsRemoved`
    /// so library and queue references can remap back to their online identity.
    func remove(songIDs: [Int64]) async throws {
        AppLogger.download.notice("action.download.remove count=\(songIDs.count)")
        await stop(songIDs: songIDs)
        var removedFiles: [URL] = []
        var removedRecords: [NeteaseDownloadRecord] = []
        var finalized = false
        let finalizeRemovals: () -> Void = {
            guard !finalized else { return }
            finalized = true
            let missing = Set(songIDs).filter { self.resource(songID: $0) == nil }
            for id in missing { self.states.removeValue(forKey: id) }
            if !self.availableFileIDs.isDisjoint(with: missing) { self.availableFileIDs.subtract(missing) }
            if !removedRecords.isEmpty {
                self.onRecordsRemoved?(removedRecords)
            }
            if !removedFiles.isEmpty {
                self.onFilesRemoved?(removedFiles)
                NotificationCenter.default.post(name: .neomusicLocalAudioFilesInvalidated, object: removedFiles)
            }
            self.onRecordsChanged?(); self.onChange?()
        }
        defer { finalizeRemovals() }
        for id in Set(songIDs) {
            guard let record = records[id] else { continue }
            for path in [record.relativePath, Self.indexedLyricsPath(record)].compactMap({ $0 }) {
                guard let url = try? ownedFile(path), Self.isRegularFile(url) else { continue }
                try Self.unlinkFile(url)
                removedFiles.append(url)
            }
            removedRecords.append(record)
            setRecord(nil, for: record.downloadKey)
            states.removeValue(forKey: id)
        }
        finalizeRemovals()
        try await persist()
    }

    func invalidate() {
        artworkSession.invalidateAndCancel()
        transport.invalidate()
    }

    func isMissingDownloadFile(at path: String) -> Bool {
        guard path.hasPrefix(Self.downloadPathPrefix) else { return false }
        guard let url = try? ownedFile(path) else { return true }
        return !Self.isRegularFile(url)
    }

    func recordedSongID(at path: String) -> Int64? {
        let records = records
        if let recordSongIDsByPath { return recordSongIDsByPath[path] }
        let index = Dictionary(records.values.lazy.map { ($0.relativePath, $0.songID) },
                               uniquingKeysWith: { first, _ in first })
        recordSongIDsByPath = index
        return index[path]
    }

    func record(at path: String) -> NeteaseDownloadRecord? {
        if let allRecordsByPath { return allRecordsByPath[path] }
        let index = Dictionary(allRecords.values.lazy.map { ($0.relativePath, $0) },
                               uniquingKeysWith: { first, _ in first })
        allRecordsByPath = index
        return index[path]
    }

    func resource(songID: Int64) -> URL? {
        guard let record = records[songID], let url = try? ownedFile(record.relativePath),
              Self.isRegularFile(url) else { return nil }
        return url
    }

    func waitForProcessing() async {
        while !workers.isEmpty { for task in workers.values { await task.value } }
        _ = await persistenceTask?.result
    }
    func lyricsURL(songID: Int64) -> URL? {
        guard let record = records[songID], let path = Self.indexedLyricsPath(record),
              let url = try? ownedFile(path), Self.isRegularFile(url) else { return nil }
        return url
    }

    func reconcileFiles() async {
        let snapshot = records
        let available = await Self.availableSongIDs(records: snapshot, musicDirectory: musicDirectory)
        guard !Task.isCancelled, records == snapshot else { return }
        if reconcileFileAvailability(available) { onRecordsChanged?() }
    }

    @discardableResult
    func reconcileFileAvailability(_ availableSongIDs: Set<Int64>) -> Bool {
        let checked = availableSongIDs.filter {
            records[$0] != nil && (states[$0] != .processing || availableFileIDs.contains($0))
        }
        let availabilityChanged = availableFileIDs != checked
        if availabilityChanged { availableFileIDs = checked }
        let missing = records.keys.filter { states[$0] == .downloaded && !checked.contains($0) }
        let returned = checked.filter { states[$0] == nil }
        guard availabilityChanged || !missing.isEmpty || !returned.isEmpty else { return false }
        for id in missing { states.removeValue(forKey: id) }
        for id in returned { states[id] = .downloaded }
        onChange?()
        return true
    }

    func refreshDownloadedStorage() async {
        await restore()
        guard !Task.isCancelled else { return }
        let snapshot = records
        let summary = await Self.measureDownloadedStorage(records: snapshot, musicDirectory: musicDirectory)
        guard !Task.isCancelled else { return }
        downloadedStorage = summary
    }

    @concurrent private static func measureDownloadedStorage(records: [Int64: NeteaseDownloadRecord],
                                                             musicDirectory: URL) async -> DownloadedStorageSummary {
        let root = musicDirectory.standardizedFileURL
        var songCount = 0
        var totalBytes: Int64 = 0
        for record in records.values {
            if Task.isCancelled { return DownloadedStorageSummary() }
            guard let audioURL = try? ownedFile(record.relativePath, root: root),
                  Self.isRegularFile(audioURL) else { continue }
            songCount += 1
            if let values = try? audioURL.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize {
                totalBytes += Int64(size)
            }
            if let lyricPath = Self.indexedLyricsPath(record),
               let lyricURL = try? ownedFile(lyricPath, root: root),
               Self.isRegularFile(lyricURL),
               let values = try? lyricURL.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize {
                totalBytes += Int64(size)
            }
        }
        return DownloadedStorageSummary(songCount: songCount, totalBytes: totalBytes)
    }

    @concurrent private static func availableSongIDs(records: [Int64: NeteaseDownloadRecord],
                                                     musicDirectory: URL) async -> Set<Int64> {
        let root = musicDirectory.standardizedFileURL
        var available = Set<Int64>()
        for record in records.values {
            if Task.isCancelled { return [] }
            if let url = try? ownedFile(record.relativePath, root: root),
               Self.isRegularFile(url) {
                available.insert(record.songID)
            }
        }
        return available
    }
}
