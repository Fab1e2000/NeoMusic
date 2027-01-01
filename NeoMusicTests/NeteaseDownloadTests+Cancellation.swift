import Foundation
import Observation
import Synchronization
import XCTest
@testable import NeoMusic

extension NeteaseDownloadTests {
    @MainActor func testAccountCredentialReadFailurePreservesDownloadJobsAndFiles() async throws {
        let root = try directory(), job = try stage(root)
        let path = "网易云/Album [3]/01 Existing [99].flac"
        let file = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing-audio".utf8).write(to: file)
        let record = NeteaseDownloadRecord(metadata: song(99), relativePath: path, lyricsRelativePath: nil,
                                           quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record], jobs: [job]), root: root)
        let originalIndex = try Data(contentsOf: root.appending(path: "index.json"))
        let store = store(root)
        await store.restore()
        let account = account(downloads: store) { throw NeteaseAccountError.keychain(-25308) }
        await account.restoreCachedContent()
        await account.resumeRestoredDownloads()
        XCTAssertEqual(account.restoredPlaybackIdentity, .pending)
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertEqual(store.record(forOwner: 1, songID: 99), record)
        XCTAssertEqual(store.resource(forOwner: 1, songID: 99), file)
        XCTAssertTrue(store.records.isEmpty, "Owned downloads must not be exposed while account identity is pending")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "index.json")), originalIndex)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "Transfers/" + job.stagedFilename!).path))
    }
    @MainActor func testAccountLogoutCancelsProcessingAndKeepsOfflineFile() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        let path = "网易云/Album [3]/01 Existing [99].flac"
        let file = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing-audio".utf8).write(to: file)
        let record = NeteaseDownloadRecord(metadata: song(99), relativePath: path, lyricsRelativePath: nil,
                                           quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record], jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        let session = try saved()
        let account = account(downloads: store) { session }
        await account.restoreCachedContent()
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertNil(store.userID)
        XCTAssertTrue(NeteaseReplySequenceProtocol.state.withLock { $0.paths.isEmpty })
        await account.resumeRestoredDownloads()
        await gate.waitUntilStarted()
        let logout = Task { try await account.logout() }
        while store.userID != nil { await Task.yield() }
        await gate.open(); try await logout.value
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedOut)
        XCTAssertNil(store.states[12]); XCTAssertNil(store.records[12])
        XCTAssertTrue(store.records.isEmpty, "Logged-out active records must be empty so User 1 downloads never leak to Guest")
        XCTAssertEqual(store.record(forOwner: 1, songID: 99), record)
        XCTAssertEqual(store.resource(forOwner: 1, songID: 99), file)
        XCTAssertEqual(try Data(contentsOf: file), Data("existing-audio".utf8))
    }
    @MainActor func testFinalCommitRemainsConsistentDuringStopAndAccountSwitch() async throws {
        for switchingAccount in [false, true] {
            let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
            try persist(Saved(jobs: [job]), root: root)
            let held = Mutex(false)
            let store = store(root, responses: [#"{"code":200}"#], writer: { data, url in
                let snapshot = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let shouldPause = (snapshot?["records"] as? [Any])?.count == 1 && held.withLock { value in
                    if value { return false }; value = true; return true
                }
                if shouldPause { await gate.pause() }
                try await NeteaseDownloadStore.writeIndexFile(data, url)
            })
            await store.activate(try saved())
            await gate.waitUntilStarted()
            let replacement = try saved(2)
            let action = Task {
                if switchingAccount { await store.activate(replacement) }
                else { await store.stop(songIDs: [12]) }
            }
            if switchingAccount { while store.userID != 2 { await Task.yield() } }
            else { await Task.yield() }
            await gate.open()
            await action.value
            await store.waitForProcessing()
            let data = try Data(contentsOf: root.appending(path: "index.json"))
            let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((snapshot["jobs"] as? [Any])?.count, 0)
            XCTAssertEqual((snapshot["records"] as? [Any])?.count, 1)
            if switchingAccount {
                XCTAssertNil(store.resource(songID: 12))
                await store.activate(try saved())
            }
            XCTAssertNotNil(store.resource(songID: 12))
        }
    }

    @MainActor func testCorruptIndexDoesNotOverwriteSavedData() async throws {
        let root = try directory(), original = Data("broken-index".utf8)
        try original.write(to: root.appending(path: "index.json"))
        let store = store(root)
        await store.restore(); await store.activate(try saved())
        XCTAssertFalse(store.isRestored)
        XCTAssertNotNil(store.error)
        XCTAssertNotNil(store.storageRestoreError)
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "index.json")), original)
    }
    @MainActor func testAccountSwitchWaitsForProcessingAndRejectsLateResult() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { file, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: file, to: output)
            return output
        }
        await store.restore(); await store.activate(try saved()); await gate.waitUntilStarted()
        let replacement = try saved(2)
        let switchTask = Task { await store.activate(replacement) }
        while store.userID != 2 { await Task.yield() }
        await gate.open(); await switchTask.value
        XCTAssertEqual(store.userID, 2); XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.resource(songID: 12)); XCTAssertNil(store.states[12])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "Processing/" + job.id.uuidString).path))
    }
    @MainActor func testRepeatedCredentialSwitchCleansCancelledProcessing() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        await store.restore()
        await store.activate(try saved())
        await gate.waitUntilStarted()
        let replacement = NeteaseSavedSession(profile: try saved().profile,
            credential: try .init(musicU: "replacement"))
        let originalRevision = store.sessionRevision
        let first = Task { await store.activate(replacement) }
        while store.sessionRevision == originalRevision { await Task.yield() }
        let firstRevision = store.sessionRevision
        let second = Task { await store.activate(replacement) }
        while store.sessionRevision == firstRevision { await Task.yield() }
        await gate.open()
        await first.value
        await second.value
        await store.waitForProcessing()
        XCTAssertEqual(store.userID, replacement.profile.userID)
        XCTAssertNil(store.states[12])
        XCTAssertNil(store.resource(songID: 12))
        let data = try Data(contentsOf: root.appending(path: "index.json"))
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((snapshot["jobs"] as? [Any])?.count, 0)
    }

    @MainActor func testStoppingProcessingRetainsExistingCompletedFiles() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        let path = "网易云/Other [4]/01 Existing [99].flac"
        let existingURL = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: existingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: existingURL)
        let record = NeteaseDownloadRecord(metadata: song(99), relativePath: path, lyricsRelativePath: nil, quality: .high, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record], jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { file, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: file, to: output)
            return output
        }
        await store.restore(); await store.activate(try saved()); await gate.waitUntilStarted()
        let stop = Task { await store.stop(songIDs: [12, 99]) }
        await Task.yield(); await gate.open(); await stop.value
        XCTAssertNil(store.records[12]); XCTAssertEqual(store.records[99], record)
        XCTAssertEqual(try Data(contentsOf: existingURL), Data("existing".utf8))
    }

    @MainActor func testStoppingAnOldAttemptPreservesReplacementDownloadState() async throws {
        let root = try directory(), oldJob = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [oldJob]), root: root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingDownloadProtocol.self]
        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: configuration)
        let cancelled = expectation(description: "old processor cancelled")
        let replacementStarted = expectation(description: "replacement transfer started")
        let store = store(root, transport: transport, responses: [
            #"{"code":200}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#,
            #"{"code":200,"data":{"id":12,"url":"https://download.invalid/pending","type":"flac","level":"lossless"}}"#
        ], processor: { _, _, _, _ in
            await withTaskCancellationHandler { await gate.pause() } onCancel: { cancelled.fulfill() }
            throw CancellationError()
        })
        await store.activate(try saved())
        await gate.waitUntilStarted()
        store.onProgressChanged = { [weak store] id in
            if id == 12, store?.states[id] == .downloading(0) { replacementStarted.fulfill() }
        }

        let stop = Task { await store.stop(songIDs: [12]) }
        await fulfillment(of: [cancelled], timeout: 2)
        let replacement = await Task { try await store.enqueue(songIDs: [12]) }.result
        if case .success = replacement { await fulfillment(of: [replacementStarted], timeout: 2) }
        await gate.open()
        await stop.value
        try replacement.get()

        XCTAssertEqual(store.states[12], .downloading(0))
        let indexURL = root.appending(path: "index.json")
        let index = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: indexURL))
        XCTAssertEqual(index.jobs.count, 1)
        let replacementJob = try XCTUnwrap(index.jobs.first)
        XCTAssertNotEqual(replacementJob.id, oldJob.id)
        XCTAssertFalse(replacementJob.cancelled)
        XCTAssertNil(store.resource(songID: 12))

        await store.stop(songIDs: [12])
        XCTAssertNil(store.states[12])
        XCTAssertTrue(try JSONDecoder().decode(Saved.self, from: Data(contentsOf: indexURL)).jobs.isEmpty)
    }

    @MainActor func testFailedReplacementDoesNotRestoreTheStoppedDownload() async throws {
        let root = try directory(), oldJob = try stage(root)
        var otherJob = NeteaseDownloadJob(id: UUID(), ownerID: 1, metadata: song(99), requestedQuality: .lossless)
        otherJob.error = "Previous transfer failed"
        try persist(Saved(jobs: [oldJob, otherJob]), root: root)
        let processor = DownloadProcessingGate(), indexWrite = DownloadProcessingGate()
        let cancelled = expectation(description: "old processor cancelled")
        let hasFailedWrite = Mutex(false)
        let store = store(root, responses: [
            #"{"code":200}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#
        ], processor: { _, _, _, _ in
            await withTaskCancellationHandler { await processor.pause() } onCancel: { cancelled.fulfill() }
            throw CancellationError()
        }, writer: { data, url in
            let snapshot = try JSONDecoder().decode(Saved.self, from: data)
            let includesReplacement = snapshot.jobs.contains { $0.metadata.song.id == 12 && $0.id != oldJob.id }
            if includesReplacement, hasFailedWrite.withLock({ value in
                if value { return false }
                value = true
                return true
            }) {
                await indexWrite.pause()
                throw CocoaError(.fileWriteUnknown)
            }
            try await NeteaseDownloadStore.writeIndexFile(data, url)
        })
        await store.activate(try saved())
        await processor.waitUntilStarted()

        let stop = Task { await store.stop(songIDs: [12, 99]) }
        await fulfillment(of: [cancelled], timeout: 2)
        let replacement = Task { try await store.enqueue(songIDs: [12]) }
        await indexWrite.waitUntilStarted()
        await processor.open()
        let deadline = ContinuousClock.now + .seconds(2)
        while store.states[99] != nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNil(store.states[99])

        await indexWrite.open()
        if case .success = await replacement.result { XCTFail("Expected the replacement index write to fail") }
        await stop.value

        XCTAssertNil(store.states[12])
        XCTAssertNil(store.resource(songID: 12))
        let index = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: root.appending(path: "index.json")))
        XCTAssertTrue(index.jobs.isEmpty)
        XCTAssertFalse(NeteaseReplySequenceProtocol.state.withLock { $0.paths.contains { $0.contains("/download/") } })
    }

    @MainActor func testFailedPlanIsRemovedFromAnUnrelatedPendingIndexWrite() async throws {
        let root = try directory(), indexWrite = DownloadProcessingGate()
        var stoppedJob = NeteaseDownloadJob(id: UUID(), ownerID: 1, metadata: song(99), requestedQuality: .lossless)
        stoppedJob.error = "Previous transfer failed"
        try persist(Saved(jobs: [stoppedJob]), root: root)
        let store = store(root, responses: [
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#
        ], writer: { data, url in
            let index = try JSONDecoder().decode(Saved.self, from: data)
            let ids = Set(index.jobs.map { $0.metadata.song.id })
            if ids == [12, 99] {
                await indexWrite.pause()
                throw CocoaError(.fileWriteUnknown)
            }
            try await NeteaseDownloadStore.writeIndexFile(data, url)
        })
        await store.activate(try saved())

        let plan = Task { try await store.enqueue(songIDs: [12]) }
        await indexWrite.waitUntilStarted()
        XCTAssertEqual(store.states[12], .queued)

        let stop = Task { await store.stop(songIDs: [99]) }
        let deadline = ContinuousClock.now + .seconds(2)
        while store.states[99] != nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNil(store.states[99])
        await indexWrite.open()
        guard case let .failure(error) = await plan.result else {
            XCTFail("Expected the initial plan index write to fail")
            return
        }
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        await stop.value

        XCTAssertNil(store.states[12])
        let index = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: root.appending(path: "index.json")))
        XCTAssertTrue(index.jobs.isEmpty)
    }
}
