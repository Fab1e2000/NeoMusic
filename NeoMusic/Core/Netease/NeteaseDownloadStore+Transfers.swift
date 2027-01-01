import Foundation

extension NeteaseDownloadStore {
    func pump(backgroundIDs: Set<UUID>? = nil) {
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

    func receive(_ event: NeteaseDownloadTransport.Event) {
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
            AppLogger.download.error("download.transfer.failed song_id=\(job.metadata.song.id)")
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
        let realTitle = NeteaseSongPayload.realText(song.title) ?? ""
        let realArtist = NeteaseSongPayload.realText(song.artist) ?? ""
        let realAlbum = NeteaseSongPayload.realText(song.album) ?? ""
        let realAlbumArtist = NeteaseSongPayload.realText(job.metadata.albumArtist) ?? realArtist
        let tags = DownloadedAudioTags.Metadata(title: realTitle, artist: realArtist, album: realAlbum,
            albumArtist: realAlbumArtist, trackNumber: job.metadata.trackNumber, discNumber: job.metadata.discNumber,
            artwork: artwork, lyrics: lyricText,
            provenance: LocalTrackProvenance(source: "netease", ownerID: String(saved.profile.userID), songID: song.id))
        let prepared = try await process(file, type, tags, staging)
        try check(job.id, revision: revision)
        let folder: String
        if let albumID = NeteaseSongPayload.validCatalogID(song.albumID) {
            folder = "网易云/\(Self.component(realAlbum, fallback: "未知专辑")) [\(albumID)]"
        } else if !realAlbum.isEmpty {
            folder = "网易云/\(Self.component(realAlbum, fallback: "未知专辑")) [cloud]"
        } else {
            folder = "网易云/未归类单曲 [\(song.id)]"
        }
        let stem = String(format: "%02d-%02d ", job.metadata.discNumber, job.metadata.trackNumber)
            + Self.component(realTitle, fallback: "歌曲") + " [\(song.id)]"
        var relative = folder + "/" + stem + "." + prepared.pathExtension
        var destination = try ownedFile(relative)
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
        if let stagedRelative = job.destinationRelativePath {
            relative = stagedRelative
            destination = try ownedFile(relative)
        } else if Self.fileStat(destination) != nil {
            for suffix in 2...32 {
                let candidateRelative = folder + "/" + stem + " (\(suffix))." + prepared.pathExtension
                let candidateDestination = try ownedFile(candidateRelative)
                if Self.fileStat(candidateDestination) == nil {
                    relative = candidateRelative
                    destination = candidateDestination
                    break
                }
            }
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
        let recordKey = NeteaseDownloadKey(ownerID: saved.profile.userID, songID: song.id)
        let previousRecord = allRecords[recordKey]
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
            let committedRecord = NeteaseDownloadRecord(
                metadata: job.metadata, relativePath: relative,
                lyricsRelativePath: recoveredLyrics || newLyricIdentity != nil ? lyricPath : nil,
                quality: actual, downloadedAt: Date(), ownerID: saved.profile.userID
            )
            setRecord(committedRecord, for: recordKey)
            committingJobs.insert(job.id)
            try await persist()
            committingJobs.remove(job.id)
            updateJob(job.id, to: nil)
        } catch {
            AppLogger.failure(AppLogger.download, "download.commit.rollback", error: error)
            committingJobs.remove(job.id)
            setRecord(previousRecord, for: recordKey)
            if jobs[job.id] == nil { updateJob(job.id, to: job) }
            if let audioIdentity { removeClaimedFile(relative, identity: audioIdentity) }
            if let newLyricIdentity { removeClaimedFile(lyricPath, identity: newLyricIdentity) }
            _ = enqueuePersistence()
            throw error
        }
        cleanupTransfer(job)
        if !availableFileIDs.contains(song.id) { availableFileIDs.insert(song.id) }
        set(.downloaded, for: song.id)
        AppLogger.download.notice("download.completed song_id=\(song.id) quality=\(actual.rawValue, privacy: .public)")
        if let onFileCommitted {
            let embedded = DownloadedAudioTags.tagWritableExtensions.contains(prepared.pathExtension.lowercased())
            onFileCommitted(relative, embedded ? nil : artwork)
        } else { onRecordsChanged?() }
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
            let result = (!finished && error == nil && !data.isEmpty) ? data : nil
            lock.unlock()
            finish(result)
        }
    }

    private final class ArtworkRequestCancellation: @unchecked Sendable {
        private let lock = NSLock()
        let task: URLSessionDataTask
        private var delegate: BoundedDataDelegate?
        var cancelled = false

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
        let fetchURL = NeteaseArtworkURL.downloadURL(for: url)
        if let cached = await CoverArtworkCache.shared.get(fetchURL) { return cached }
        guard let data = await optionalArtwork(fetchURL, session: session, limit: limit),
              LocalAudioMetadataReader.validArtwork(data) else { return nil }
        await CoverArtworkCache.shared.store(data, for: fetchURL)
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
    func restartTransfersForNetworkPolicy() async {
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
    func set(_ state: NeteaseDownloadState, for id: Int64) {
        guard states[id] != state else { return }
        states[id] = state
        if let onProgressChanged { onProgressChanged(id) } else { onChange?() }
    }

    func updateJob(_ id: UUID, to job: NeteaseDownloadJob?) {
        if let previous = jobs[id] {
            let songID = previous.metadata.song.id
            jobIDsBySong[songID]?.remove(id)
            if jobIDsBySong[songID]?.isEmpty == true { jobIDsBySong.removeValue(forKey: songID) }
        }
        jobs[id] = job
        if job == nil { jobSources[id] = nil }
        if let job { jobIDsBySong[job.metadata.song.id, default: []].insert(id) }
    }

    nonisolated static func transferFilename(_ id: UUID) -> String { id.uuidString + ".transfer" }

    func transferFile(_ id: UUID) -> URL { transport.spool.appendingPathComponent(Self.transferFilename(id)) }

    func cleanupTransfer(_ job: NeteaseDownloadJob) {
        let file = transferFile(job.id)
        if Self.isDirectory(transport.spool), Self.isRegularFile(file) { try? Self.unlinkFile(file) }
    }

    func recoverStaging(keeping liveIDs: Set<UUID>) {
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
                          return ["flac", "mp3", "m4a", "aac", "wav", "ogg", "partial", "lrc"].contains(child.pathExtension) && Self.isRegularFile(child)
                      }) else { continue }
                for child in children { try? Self.unlinkFile(child) }
                _ = rmdir(entry.path)
            }
        }
    }

    func finishBackgroundDelivery(_ deliveredIDs: Set<UUID>) async {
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

    func persist() async throws {
        try await enqueuePersistence().value
    }
    func enqueuePersistence() -> Task<Void, Error> {
        let value = Snapshot(records: Array(allRecords.values), collections: Array(allCollections.values), jobs: jobs.values.filter { !committingJobs.contains($0.id) })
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
    nonisolated static func indexedLyricsPath(_ record: NeteaseDownloadRecord) -> String? {
        guard let path = record.lyricsRelativePath, path != record.relativePath,
              path == (record.relativePath as NSString).deletingPathExtension + ".lrc" else { return nil }
        return path
    }

    func ownedFile(_ path: String) throws -> URL {
        let root = musicDirectory.standardizedFileURL
        return try Self.ownedFile(path, root: root)
    }
    nonisolated static let downloadPathPrefix = "网易云/"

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

    nonisolated static func isDirectory(_ url: URL) -> Bool {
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

    nonisolated static func unlinkFile(_ url: URL) throws {
        if unlink(url.path) != 0, errno != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    nonisolated private static func component(_ value: String, fallback: String) -> String {
        let cleaned = value.components(separatedBy: CharacterSet(charactersIn: "/\\:\n\r\0")).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? fallback : String(cleaned.prefix(100))
    }
}
