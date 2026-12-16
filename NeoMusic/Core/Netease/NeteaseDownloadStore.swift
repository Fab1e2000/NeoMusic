import Foundation
import Observation

@MainActor @Observable
final class NeteaseDownloadStore {
    typealias IndexWriter = @Sendable (Data, URL) async throws -> Void
    typealias Processor = @Sendable (URL, String, DownloadedAudioTags.Metadata, URL) async throws -> URL
    private(set) var states: [Int64: NeteaseDownloadState] = [:]
    @ObservationIgnored private var recordSongIDsByPath: [String: Int64]?
    private(set) var records: [Int64: NeteaseDownloadRecord] = [:] {
        didSet { recordSongIDsByPath = nil }
    }
    private(set) var availableFileIDs: Set<Int64> = []
    private(set) var collections: [String: NeteaseDownloadCollection] = [:]
    private(set) var isRestored = false
    private(set) var storageRestoreError: String?
    private(set) var error: String?
    private(set) var userID: Int64?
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
    @ObservationIgnored private let artworkSession = URLSession(configuration: NeteaseAccountClient.sessionConfiguration())
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onProgressChanged: ((Int64) -> Void)?
    @ObservationIgnored var onFileCommitted: ((String) -> Void)?
    @ObservationIgnored var onRecordsChanged: (() -> Void)?
    @ObservationIgnored var resumeBackgroundSession: (() async -> Void)?
    let musicDirectory: URL
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let client: NeteaseMusicClient
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let transport: NeteaseDownloadTransport
    @ObservationIgnored private var nonCellularPathUnavailable = false
    @ObservationIgnored private let process: Processor
    @ObservationIgnored private let writeIndex: IndexWriter
    @ObservationIgnored private var committingJobs: Set<UUID> = []
    @ObservationIgnored private var session: NeteaseSavedSession?
    @ObservationIgnored private var jobs: [UUID: NeteaseDownloadJob] = [:]
    @ObservationIgnored private var jobIDsBySong: [Int64: Set<UUID>] = [:]
    @ObservationIgnored private var restoredStagedIDs: Set<UUID> = []
    @ObservationIgnored private var workers: [UUID: Task<Void, Never>] = [:]
    private struct PlanningTask { let id: UUID; let task: Task<Void, Error> }
    @ObservationIgnored private var plans: [String: PlanningTask] = [:]
    // Another worker can call pump() while a plan is writing its initial snapshot.
    @ObservationIgnored private var unpersistedJobIDs: Set<UUID> = []
    // A restored task without a verifiable request policy must go through reconciliation.
    @ObservationIgnored private var transferring: [UUID: Bool?] = [:]
    @ObservationIgnored private var eventsBeforeRestore: [NeteaseDownloadTransport.Event] = []
    @ObservationIgnored private var changingSession = false
    @ObservationIgnored private var changingNetwork = false
    @ObservationIgnored private var hasActivated = false
    @ObservationIgnored private var persistenceTask: Task<Void, Error>?
    @ObservationIgnored private var restoreTask: Task<Void, Never>?

    private struct Snapshot: Codable, Sendable {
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

    private func performRestore() async {
        do {
            let snapshot = try await Self.readSnapshot(from: directory)
            if let snapshot {
                records = Dictionary(snapshot.records.map { ($0.songID, $0) }, uniquingKeysWith: { _, last in last })
                collections = Dictionary(snapshot.collections.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
                for job in snapshot.jobs { updateJob(job.id, to: job) }
            }
            transferring = await transport.activeTransferPolicies()
            for job in jobs.values {
                if job.cancelled { continue }
                states[job.metadata.song.id] = job.error.map(NeteaseDownloadState.failed) ?? .queued
            }
            let available = await Self.availableSongIDs(records: records, musicDirectory: musicDirectory)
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
            if !availableFileIDs.contains(job.metadata.song.id) { states.removeValue(forKey: job.metadata.song.id) }
            updateJob(id, to: nil)
        }
        hasActivated = true; changingSession = false
        do { try await persist() }
        catch { if sessionRevision == revision { self.error = error.localizedDescription } }
        guard sessionRevision == revision else { return }
        onChange?()
        await restartTransfersForNetworkPolicy()
    }

    func enqueue(songIDs: [Int64], forLocalPlaylist: Bool = false) async throws {
        let ids = Array(Set(songIDs)).sorted()
        try await plan(key: Self.songPlanKey(ids, forLocalPlaylist: forLocalPlaylist), isSongSelection: !forLocalPlaylist) { saved in
            let values = try await self.downloadSongs(ids: ids, credential: saved.credential)
            return (values, nil)
        }
    }

    func isSongSelection(_ songID: Int64) -> Bool {
        jobIDsBySong[songID]?.contains { id in
            guard let job = jobs[id] else { return false }
            return !job.cancelled && job.isSongSelection == true
        } == true
    }

    private static func songPlanKey(_ sortedIDs: [Int64], forLocalPlaylist: Bool) -> String {
        (forLocalPlaylist ? "playlist-songs:" : "songs:") + sortedIDs.map(String.init).joined(separator: ",")
    }

    func enqueueAlbum(id: Int64) async throws {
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
            var adoptedJobs: [UUID] = []
            var replacedJobs: [UUID: NeteaseDownloadJob] = [:]
            var addedJobs: [Int64: NeteaseDownloadJob] = [:]
            var songsWithStoppingJobs = Set<Int64>()
            var oldStates: [Int64: NeteaseDownloadState] = [:]
            var submittedStates: [Int64: NeteaseDownloadState] = [:]
            if let collection { self.collections[collection.key] = collection }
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
                        if !isSongSelection, active.isSongSelection == true {
                            self.jobs[active.id]?.isSongSelection = false
                            adoptedJobs.append(active.id)
                        }
                        continue
                    }
                    if previousJobs.contains(where: \.cancelled) { songsWithStoppingJobs.insert(songID) }
                    for previous in previousJobs where !previous.cancelled {
                        replacedJobs[previous.id] = previous
                        self.updateJob(previous.id, to: nil)
                    }
                    let job = NeteaseDownloadJob(id: UUID(), ownerID: saved.profile.userID, metadata: metadata,
                                                requestedQuality: selectedQuality, isSongSelection: isSongSelection)
                    addedJobs[songID] = job
                    self.updateJob(job.id, to: job)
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
                for id in adoptedJobs { self.jobs[id]?.isSongSelection = true }
                var restoredCollection = false
                if let collection, self.collections[collection.key] == collection {
                    self.collections[collection.key] = oldCollection
                    restoredCollection = oldCollection != collection
                }
                let rolledBackSongs = Set(addedJobs.compactMap { songID, job -> Int64? in
                    guard self.jobs[job.id] == job else { return nil }
                    self.updateJob(job.id, to: nil)
                    return songID
                })
                for (id, job) in replacedJobs where rolledBackSongs.contains(job.metadata.song.id) && self.jobs[id] == nil {
                    self.updateJob(id, to: job)
                }
                for (id, state) in submittedStates where self.states[id] == state {
                    guard addedJobs[id] == nil || rolledBackSongs.contains(id) else { continue }
                    if songsWithStoppingJobs.contains(id), self.jobIDsBySong[id] == nil {
                        self.states.removeValue(forKey: id)
                    } else {
                        self.states[id] = oldStates[id]
                    }
                }
                if self.persistenceTask != write, restoredCollection || !rolledBackSongs.isEmpty || !adoptedJobs.isEmpty {
                    // A newer write may still contain changes from this failed plan.
                    try? await self.persist()
                }
                throw error
            }
            for (id, previous) in replacedJobs where self.jobs[id] == nil { self.cleanupTransfer(previous) }
            try Task.checkCancellation()
            guard self.sessionRevision == revision else { throw NeteaseDownloadError.accountChanged }
            for (id, record) in existingRecords where self.records[id] == record {
                if checkedFiles.contains(id) { self.availableFileIDs.insert(id) }
                else { self.availableFileIDs.remove(id) }
            }
            self.error = nil; self.onRecordsChanged?(); self.onChange?(); self.pump()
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
        guard sessionRevision == revision, let collection = collections[key] else { return }
        await stop(songIDs: collection.orderedSongIDs)
    }

    /// 只移除合集记录；已下载的歌曲与歌词文件保留。
    func removeCollection(key: String) async throws {
        plans[key]?.task.cancel()
        guard let removed = collections.removeValue(forKey: key) else { return }
        onRecordsChanged?(); onChange?()
        do { try await persist() }
        catch {
            if collections[key] == nil {
                collections[key] = removed
                onRecordsChanged?(); onChange?()
            }
            throw error
        }
        let shared = Set(collections.values.flatMap(\.orderedSongIDs))
        await stop(songIDs: removed.orderedSongIDs.filter { !shared.contains($0) })
    }

    func stopSongSelection(songIDs: [Int64], forLocalPlaylist: Bool = false) async {
        let revision = sessionRevision
        let ids = Array(Set(songIDs)).sorted()
        await cancelPlan(key: Self.songPlanKey(ids, forLocalPlaylist: forLocalPlaylist))
        guard sessionRevision == revision else { return }
        await stop(songIDs: songIDs)
    }

    func stop(songIDs: [Int64]) async {
        let songs = Set(songIDs)
        let ids = Set(songs.flatMap { jobIDsBySong[$0, default: []] })
        for id in ids { jobs[id]?.cancelled = true; workers[id]?.cancel() }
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

    func remove(songIDs: [Int64]) async throws {
        await stop(songIDs: songIDs)
        defer {
            let missing = Set(songIDs).filter { resource(songID: $0) == nil }
            for id in missing { states.removeValue(forKey: id) }
            if !availableFileIDs.isDisjoint(with: missing) { availableFileIDs.subtract(missing) }
            onRecordsChanged?(); onChange?()
        }
        for id in Set(songIDs) {
            guard let record = records[id] else { continue }
            for path in [record.relativePath, Self.indexedLyricsPath(record)].compactMap({ $0 }) {
                guard let url = try? ownedFile(path), Self.isRegularFile(url) else { continue }
                try Self.unlinkFile(url)
            }
            states.removeValue(forKey: id)
        }
        try await persist()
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

    private func pump(backgroundIDs: Set<UUID>? = nil) {
        guard isRestored, let saved = session, !changingSession else { return }
        guard !changingNetwork || backgroundIDs != nil else { return }
        let candidates = backgroundIDs.map { ids in ids.compactMap { jobs[$0] }.filter { $0.stagedFilename != nil } }
            ?? Array(jobs.values)
        let orderedJobs = candidates.sorted { lhs, rhs in
            if (lhs.stagedFilename != nil) != (rhs.stagedFilename != nil) { return lhs.stagedFilename != nil }
            let a = lhs.id.uuid
            let b = rhs.id.uuid
            if a.0 != b.0 { return a.0 < b.0 }; if a.1 != b.1 { return a.1 < b.1 }
            if a.2 != b.2 { return a.2 < b.2 }; if a.3 != b.3 { return a.3 < b.3 }
            if a.4 != b.4 { return a.4 < b.4 }; if a.5 != b.5 { return a.5 < b.5 }
            if a.6 != b.6 { return a.6 < b.6 }; if a.7 != b.7 { return a.7 < b.7 }
            if a.8 != b.8 { return a.8 < b.8 }; if a.9 != b.9 { return a.9 < b.9 }
            if a.10 != b.10 { return a.10 < b.10 }; if a.11 != b.11 { return a.11 < b.11 }
            if a.12 != b.12 { return a.12 < b.12 }; if a.13 != b.13 { return a.13 < b.13 }
            if a.14 != b.14 { return a.14 < b.14 }; return a.15 < b.15
        }
        for job in orderedJobs {
            let occupied = workers.count + (job.stagedFilename == nil ? transferring.count : 0)
            guard backgroundIDs != nil || occupied < 3 else { break }
            guard !job.cancelled, job.error == nil, job.ownerID == saved.profile.userID,
                  !unpersistedJobIDs.contains(job.id),
                  workers[job.id] == nil, transferring[job.id] == nil else { continue }
            let revision = sessionRevision
            workers[job.id] = sessionScope.task { [weak self] in
                guard let self else { return }
                defer { self.workers.removeValue(forKey: job.id); self.pump() }
                do {
                    if job.stagedFilename != nil {
                        try await self.finish(job, file: self.transferFile(job.id), saved: saved, revision: revision)
                    } else {
                        let source = try await self.client.downloadSource(id: job.metadata.song.id, quality: job.requestedQuality, credential: saved.credential)
                        try self.check(job.id, revision: revision)
                        guard self.jobs[job.id]?.stagedFilename == nil else { return }
                        self.jobs[job.id]?.actualQuality = source.quality; self.jobs[job.id]?.type = source.type
                        self.jobs[job.id]?.expectedSize = source.size
                        try await self.persist()
                        try self.check(job.id, revision: revision)
                        guard self.jobs[job.id]?.stagedFilename == nil else { return }
                        guard !self.changingNetwork else {
                            self.set(.queued, for: job.metadata.song.id)
                            return
                        }
                        let allowsCellular = self.allowsCellular
                        self.transferring[job.id] = allowsCellular
                        self.transport.start(id: job.id, url: source.url, allowsCellular: allowsCellular)
                        self.set(.downloading(0), for: job.metadata.song.id)
                    }
                } catch {
                    guard self.sessionRevision == revision, self.jobs[job.id]?.cancelled == false,
                          !(error is CancellationError) else { return }
                    AppLogger.failure(AppLogger.download, "download.worker.failed", error: error)
                    self.sessionScope.report(error, revision: revision, signedIn: true)
                    self.fail(job.id, message: error.localizedDescription)
                }
            }
        }
    }

    private func receive(_ event: NeteaseDownloadTransport.Event) {
        guard isRestored else { eventsBeforeRestore.append(event); return }
        switch event {
        case let .progress(id, progress):
            // The staged-file event owns the transition from the ring to the downloaded badge.
            guard progress < 1 else { return }
            guard let job = jobs[id], !job.cancelled, job.stagedFilename == nil else { return }
            set(.downloading((progress * 100).rounded(.down) / 100), for: job.metadata.song.id)
        case let .waiting(id):
            guard let job = jobs[id], !job.cancelled, job.stagedFilename == nil else { return }
            set(.waiting, for: job.metadata.song.id)
        case let .completed(id, file):
            transferring.removeValue(forKey: id)
            guard let job = jobs[id], !job.cancelled else {
                if Self.isRegularFile(file) { try? Self.unlinkFile(file) }
                return
            }
            jobs[id]?.stagedFilename = file.lastPathComponent
            set(.processing, for: job.metadata.song.id)
            let revision = sessionRevision
            let write = enqueuePersistence()
            workers[id] = sessionScope.task { [weak self] in
                guard let self else { return }
                defer { self.workers.removeValue(forKey: id); self.pump() }
                do { try await write.value }
                catch {
                    guard self.sessionScope.isCurrent(revision), self.jobs[id]?.cancelled == false else { return }
                    self.fail(id, message: error.localizedDescription)
                }
            }
        case let .failed(id, message, cancelled):
            transferring.removeValue(forKey: id)
            guard let job = jobs[id], !job.cancelled, !changingSession else { return }
            if cancelled {
                set(.queued, for: job.metadata.song.id); pump(); return
            }
            AppLogger.download.error("download.transfer.failed")
            fail(id, message: message); pump()
        }
    }

    private func finish(_ job: NeteaseDownloadJob, file: URL, saved: NeteaseSavedSession, revision: UUID) async throws {
        try check(job.id, revision: revision)
        guard let type = job.type, let actual = job.actualQuality else { throw NeteaseDownloadError.invalidFile }
        guard Self.isDirectory(transport.spool), Self.isRegularFile(file) else { throw NeteaseDownloadError.invalidFile }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, job.expectedSize.map({ $0 == Int64(size) }) ?? true else { throw NeteaseDownloadError.invalidFile }
        set(.processing, for: job.metadata.song.id)
        let song = job.metadata.song
        async let cover = Self.cachedOptionalArtwork(song.artworkURL, session: artworkSession)
        async let lyrics = optionalLyrics(song.id, credential: saved.credential, revision: revision)
        let (artwork, lyricText) = await (cover, lyrics)
        try check(job.id, revision: revision)
        let processing = directory.appending(path: "Processing", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: processing, withIntermediateDirectories: true)
        guard Self.isDirectory(processing) else { throw NeteaseDownloadError.invalidFile }
        let staging = processing.appendingPathComponent(job.id.uuidString, isDirectory: true)
        if !Self.isDirectory(staging) { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false) }
        guard Self.isDirectory(staging) else { throw NeteaseDownloadError.invalidFile }
        let recoveryCandidates = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        defer { try? FileManager.default.removeItem(at: staging) }
        let tags = DownloadedAudioTags.Metadata(title: song.title, artist: song.artist, album: song.album,
            albumArtist: job.metadata.albumArtist, trackNumber: job.metadata.trackNumber, discNumber: job.metadata.discNumber,
            artwork: artwork, lyrics: lyricText)
        let prepared = try await process(file, type, tags, staging)
        try check(job.id, revision: revision)
        let folder = "网易云/\(Self.component(song.album, fallback: "未知专辑")) [\(song.albumID ?? 0)]"
        let filename = String(format: "%02d-%02d ", job.metadata.discNumber, job.metadata.trackNumber)
            + Self.component(song.title, fallback: "歌曲") + " [\(song.id)]." + prepared.pathExtension
        let relative = folder + "/" + filename
        let destination = try ownedFile(relative)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if resource(songID: song.id) != nil {
            committingJobs.insert(job.id)
            defer { committingJobs.remove(job.id) }
            try await persist()
            updateJob(job.id, to: nil)
            cleanupTransfer(job)
            if !availableFileIDs.contains(song.id) { availableFileIDs.insert(song.id) }
            set(.downloaded, for: song.id)
            return
        }
        let recoveringCommit = job.destinationRelativePath == relative
            && Self.hasStagedLink(to: destination, candidates: recoveryCandidates)
        let audioIdentity: FileIdentity?
        if recoveringCommit {
            audioIdentity = nil
        } else {
            guard Self.fileStat(destination) == nil else { throw CocoaError(.fileWriteFileExists) }
            jobs[job.id]?.destinationRelativePath = relative
            try await persist()
            try check(job.id, revision: revision)
            guard let identity = Self.fileIdentity(prepared) else { throw NeteaseDownloadError.invalidFile }
            try Self.claimFile(prepared, at: ownedFile(relative))
            audioIdentity = identity
        }
        let previousRecord = records[song.id]
        var newLyricIdentity: FileIdentity?
        let lyricPath = (relative as NSString).deletingPathExtension + ".lrc"
        do {
            let lyricDestination = try ownedFile(lyricPath)
            let recoveredLyrics = recoveringCommit && Self.hasStagedLink(to: lyricDestination, candidates: recoveryCandidates)
            if let lyricText, !recoveredLyrics {
                let candidate = staging.appending(path: UUID().uuidString + ".lrc")
                try Data(lyricText.utf8).write(to: candidate, options: .withoutOverwriting)
                guard let identity = Self.fileIdentity(candidate) else { throw NeteaseDownloadError.invalidFile }
                do {
                    try Self.claimFile(candidate, at: lyricDestination)
                    newLyricIdentity = identity
                } catch CocoaError.fileWriteFileExists {
                }
            }
            records[song.id] = .init(metadata: job.metadata, relativePath: relative,
                                     lyricsRelativePath: recoveredLyrics || newLyricIdentity != nil ? lyricPath : nil,
                                     quality: actual, downloadedAt: Date(), ownerID: saved.profile.userID)
            committingJobs.insert(job.id)
            try await persist()
            committingJobs.remove(job.id)
            updateJob(job.id, to: nil)
        } catch {
            AppLogger.failure(AppLogger.download, "download.commit.rollback", error: error)
            committingJobs.remove(job.id)
            records[song.id] = previousRecord
            if jobs[job.id] == nil { updateJob(job.id, to: job) }
            if let audioIdentity { removeClaimedFile(relative, identity: audioIdentity) }
            if let newLyricIdentity { removeClaimedFile(lyricPath, identity: newLyricIdentity) }
            _ = enqueuePersistence()
            throw error
        }
        cleanupTransfer(job)
        if !availableFileIDs.contains(song.id) { availableFileIDs.insert(song.id) }
        set(.downloaded, for: song.id)
        if let onFileCommitted { onFileCommitted(relative) } else { onRecordsChanged?() }
    }

    private func optionalLyrics(_ id: Int64, credential: NeteaseCredential, revision: UUID) async -> String? {
        do {
            let lyrics = try await client.lyrics(id: id, credential: credential)
            guard !lyrics.original.isEmpty else { return nil }
            return LyricsDocument.storedText(original: lyrics.original, translation: lyrics.translation)
        } catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            return nil
        }
    }
    private actor CoverArtworkCache {
        static let shared = CoverArtworkCache()
        private var entries: [(url: URL, data: Data)] = []
        private var totalBytes = 0
        private static let maxEntries = 8
        private static let maxBytes = 24 * 1024 * 1024

        func get(_ url: URL) -> Data? {
            guard let index = entries.firstIndex(where: { $0.url == url }) else { return nil }
            let hit = entries.remove(at: index)
            entries.append(hit)
            return hit.data
        }

        func store(_ data: Data, for url: URL) {
            guard data.count <= Self.maxBytes else { return }
            if let index = entries.firstIndex(where: { $0.url == url }) {
                totalBytes -= entries[index].data.count
                entries.remove(at: index)
            }
            entries.append((url, data))
            totalBytes += data.count
            while entries.count > Self.maxEntries || totalBytes > Self.maxBytes, !entries.isEmpty {
                totalBytes -= entries.removeFirst().data.count
            }
        }
    }

    private final class BoundedDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data = Data()
        private var continuation: CheckedContinuation<Data?, Never>?
        private var finished = false

        init(limit: Int, continuation: CheckedContinuation<Data?, Never>) {
            self.limit = limit
            self.continuation = continuation
        }

        func cancel() {
            finish(nil)
        }

        private func finish(_ result: Data?) {
            let pending: CheckedContinuation<Data?, Never>?
            lock.lock()
            if finished {
                pending = nil
            } else {
                finished = true
                pending = continuation
                continuation = nil
                data.removeAll(keepingCapacity: false)
            }
            lock.unlock()
            pending?.resume(returning: result)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  response.expectedContentLength <= Int64(limit) else {
                finish(nil)
                completionHandler(.cancel)
                return
            }
            lock.lock()
            let cancelled = finished
            if !cancelled, response.expectedContentLength > 0 {
                data.reserveCapacity(Int(response.expectedContentLength))
            }
            lock.unlock()
            completionHandler(cancelled ? .cancel : .allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            let exceeded = data.count + chunk.count > limit
            if exceeded {
                data.removeAll(keepingCapacity: false)
            } else {
                data.append(chunk)
            }
            lock.unlock()
            if exceeded {
                finish(nil)
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            lock.lock()
            let result = (!finished && error == nil) ? data : nil
            lock.unlock()
            finish(result)
        }
    }

    private final class ArtworkRequestCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private let task: URLSessionDataTask
        private var delegate: BoundedDataDelegate?
        private var cancelled = false

        init(task: URLSessionDataTask) {
            self.task = task
        }

        func attach(_ delegate: BoundedDataDelegate) {
            lock.lock()
            self.delegate = delegate
            let alreadyCancelled = cancelled
            lock.unlock()
            if alreadyCancelled {
                delegate.cancel()
                task.cancel()
                return
            }
            task.delegate = delegate
            task.resume()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let current = delegate
            lock.unlock()
            task.cancel()
            current?.cancel()
        }
    }

    private static func cachedOptionalArtwork(_ url: URL?, session: URLSession, limit: Int = 20_000_000) async -> Data? {
        guard let url, !Task.isCancelled else { return nil }
        if let cached = await CoverArtworkCache.shared.get(url) { return cached }
        guard let data = await optionalArtwork(url, session: session, limit: limit) else { return nil }
        await CoverArtworkCache.shared.store(data, for: url)
        return data
    }

    @concurrent static func optionalArtwork(_ url: URL?, session: URLSession, limit: Int = 20_000_000) async -> Data? {
        guard let url, !Task.isCancelled else { return nil }
        let cancellation = ArtworkRequestCancellation(task: session.dataTask(with: url))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                let delegate = BoundedDataDelegate(limit: limit, continuation: continuation)
                cancellation.attach(delegate)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
    private func restartTransfersForNetworkPolicy() async {
        guard hasActivated, !changingNetwork, !changingSession else { return }
        changingNetwork = true
        while !changingSession {
            let ids = Set(transferring.compactMap { id, policy in policy == allowsCellular ? nil : id })
            if ids.isEmpty { break }
            await transport.cancel(ids: ids)
            for id in ids { transferring.removeValue(forKey: id) }
        }
        changingNetwork = false
        pump()
    }
    private func check(_ id: UUID, revision: UUID) throws {
        try Task.checkCancellation()
        guard revision == sessionRevision, jobs[id]?.cancelled == false, jobs[id]?.ownerID == userID else {
            throw NeteaseDownloadError.accountChanged
        }
    }
    private func fail(_ id: UUID, message: String) {
        guard let job = jobs[id] else { return }
        jobs[id]?.error = message
        set(.failed(message), for: job.metadata.song.id)
        let revision = sessionRevision
        let write = enqueuePersistence()
        Task { [weak self] in
            do { try await write.value }
            catch {
                if self?.sessionScope.isCurrent(revision) == true { self?.error = error.localizedDescription }
            }
        }
    }
    private func set(_ state: NeteaseDownloadState, for id: Int64) {
        guard states[id] != state else { return }
        states[id] = state
        if let onProgressChanged { onProgressChanged(id) } else { onChange?() }
    }

    private func updateJob(_ id: UUID, to job: NeteaseDownloadJob?) {
        if let previous = jobs[id] {
            let songID = previous.metadata.song.id
            jobIDsBySong[songID]?.remove(id)
            if jobIDsBySong[songID]?.isEmpty == true { jobIDsBySong.removeValue(forKey: songID) }
        }
        jobs[id] = job
        if let job { jobIDsBySong[job.metadata.song.id, default: []].insert(id) }
    }

    nonisolated static func transferFilename(_ id: UUID) -> String { id.uuidString + ".transfer" }

    private func transferFile(_ id: UUID) -> URL { transport.spool.appendingPathComponent(Self.transferFilename(id)) }

    private func cleanupTransfer(_ job: NeteaseDownloadJob) {
        let file = transferFile(job.id)
        if Self.isDirectory(transport.spool), Self.isRegularFile(file) { try? Self.unlinkFile(file) }
    }

    private func recoverStaging(keeping liveIDs: Set<UUID>) {
        let files = FileManager.default
        if Self.isDirectory(transport.spool),
           let transfers = try? files.contentsOfDirectory(at: transport.spool, includingPropertiesForKeys: nil) {
            for file in transfers where file.pathExtension == "transfer" && Self.isRegularFile(file) {
                guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                      file.lastPathComponent == Self.transferFilename(id), !liveIDs.contains(id) else { continue }
                try? Self.unlinkFile(file)
            }
        }
        let processing = directory.appending(path: "Processing", directoryHint: .isDirectory)
        if Self.isDirectory(processing),
           let entries = try? files.contentsOfDirectory(at: processing, includingPropertiesForKeys: nil) {
            for entry in entries where Self.isDirectory(entry) {
                guard let id = UUID(uuidString: entry.lastPathComponent), entry.lastPathComponent == id.uuidString,
                      !liveIDs.contains(id),
                      let children = try? files.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil),
                      children.allSatisfy({ child in
                          let name = child.deletingPathExtension().lastPathComponent
                          guard let id = UUID(uuidString: name), id.uuidString == name else { return false }
                          return ["flac", "mp3", "partial", "lrc"].contains(child.pathExtension) && Self.isRegularFile(child)
                      }) else { continue }
                for child in children { try? Self.unlinkFile(child) }
                _ = rmdir(entry.path)
            }
        }
    }

    private func finishBackgroundDelivery(_ deliveredIDs: Set<UUID>) async {
        await restore()
        guard isRestored else { return }
        let ids = deliveredIDs.union(restoredStagedIDs)
        restoredStagedIDs.subtract(ids)
        if ids.contains(where: { jobs[$0]?.stagedFilename != nil }), !hasActivated {
            await resumeBackgroundSession?()
        }
        while true {
            pump(backgroundIDs: ids)
            let tasks = ids.compactMap { workers[$0] }
            guard !tasks.isEmpty else { break }
            for task in tasks { await task.value }
        }
        _ = await persistenceTask?.result
    }

    private func persist() async throws {
        try await enqueuePersistence().value
    }
    private func enqueuePersistence() -> Task<Void, Error> {
        let value = Snapshot(records: Array(records.values), collections: Array(collections.values), jobs: jobs.values.filter { !committingJobs.contains($0.id) })
        let previous = persistenceTask, directory = directory, writeIndex = writeIndex
        let task = Task.detached {
            _ = await previous?.result
            do { try await writeIndex(AtomicJSONStore.encode(value), directory.appending(path: "index.json")) }
            catch {
                AppLogger.failure(AppLogger.download, "download.index.write", error: error)
                throw error
            }
        }
        persistenceTask = task
        return task
    }
    @concurrent static func writeIndexFile(_ data: Data, _ url: URL) async throws {
        try AtomicJSONStore.writeData(data, to: url)
    }
    nonisolated private static func indexedLyricsPath(_ record: NeteaseDownloadRecord) -> String? {
        guard let path = record.lyricsRelativePath, path != record.relativePath,
              path == (record.relativePath as NSString).deletingPathExtension + ".lrc" else { return nil }
        return path
    }

    private func ownedFile(_ path: String) throws -> URL {
        let root = musicDirectory.standardizedFileURL
        return try Self.ownedFile(path, root: root)
    }
    nonisolated private static let downloadPathPrefix = "网易云/"

    nonisolated static func ownedFile(_ path: String, root: URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix(downloadPathPrefix), components.count >= 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        var parent = root
        for name in components.dropLast() {
            if let value = fileStat(parent), value.st_mode & mode_t(S_IFMT) != mode_t(S_IFDIR) {
                throw CocoaError(.fileReadInvalidFileName)
            }
            parent.appendPathComponent(String(name), isDirectory: true)
        }
        if let value = fileStat(parent), value.st_mode & mode_t(S_IFMT) != mode_t(S_IFDIR) {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return parent.appendingPathComponent(String(components[components.count - 1]))
    }

    nonisolated static func isRegularFile(_ url: URL) -> Bool {
        fileStat(url).map { $0.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) } ?? false
    }

    nonisolated private static func isDirectory(_ url: URL) -> Bool {
        fileStat(url).map { $0.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) } ?? false
    }

    nonisolated private static func fileStat(_ url: URL) -> stat? {
        var value = stat()
        return lstat(url.path, &value) == 0 ? value : nil
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    nonisolated private static func fileIdentity(_ url: URL) -> FileIdentity? {
        guard let value = fileStat(url), value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        return .init(device: value.st_dev, inode: value.st_ino)
    }

    nonisolated private static func hasStagedLink(to destination: URL, candidates: [URL]) -> Bool {
        guard let identity = fileIdentity(destination) else { return false }
        return candidates.contains { $0.pathExtension == destination.pathExtension && fileIdentity($0) == identity }
    }

    private func removeClaimedFile(_ path: String, identity: FileIdentity) {
        guard let url = try? ownedFile(path), Self.fileIdentity(url) == identity else { return }
        try? Self.unlinkFile(url)
    }

    nonisolated private static func claimFile(_ source: URL, at destination: URL) throws {
        guard link(source.path, destination.path) != 0 else { return }
        if errno == EEXIST { throw CocoaError(.fileWriteFileExists) }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    nonisolated private static func unlinkFile(_ url: URL) throws {
        if unlink(url.path) != 0, errno != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    nonisolated private static func component(_ value: String, fallback: String) -> String {
        let cleaned = value.components(separatedBy: CharacterSet(charactersIn: "/\\:\n\r\0")).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? fallback : String(cleaned.prefix(100))
    }
}
