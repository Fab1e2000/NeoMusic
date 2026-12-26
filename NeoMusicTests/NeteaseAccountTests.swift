import Foundation
import Observation
import SwiftUI
import UIKit
import XCTest
@testable import NeoMusic

@MainActor
final class NeteaseAccountTests: XCTestCase {
    let first = NeteaseProfile(userID: 1, nickname: "First", avatarURL: nil)
    let second = NeteaseProfile(userID: 2, nickname: "Second", avatarURL: nil)

    func credential(_ value: String) throws -> NeteaseCredential {
        try NeteaseCredential(musicU: value)
    }

    func testFailedLoginCandidatesReleaseOnlyTheirOwnCookieStorage() async throws {
        let active = try credential("active")
        let storage = AccountTestStorage()
        var removed: [String] = []
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in
                if let error = storage.validationError { throw error }
                return self.first
            }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            clearSessionCookies: { removed.append($0.musicU) })
        try await account.completeLogin(credential: active)
        storage.validationError = NeteaseAccountError.authenticationRequired
        for value in ["invalid-a", "invalid-b", "active"] {
            do { try await account.completeLogin(credential: credential(value)); XCTFail("Invalid login accepted") }
            catch { XCTAssertEqual(account.profile?.userID, first.userID) }
        }
        XCTAssertEqual(removed, ["invalid-a", "invalid-b"])
    }

    func testCachedContentRestorationFinishesBeforeNetworkValidation() async throws {
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        let network = AccountTestRequest<NeteaseProfile>()
        var validations = 0
        let account = makeAccount(storage, validate: { _ in
            validations += 1
            return try await network.value()
        })
        await account.restoreCachedContent()
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(account.validationState, .unverified)
        XCTAssertEqual(validations, 0)
        XCTAssertEqual(storage.reads, 1)

        let validation = Task { await account.revalidate() }
        await network.started.wait()
        await account.restoreCachedContent()
        XCTAssertEqual(storage.reads, 1)
        XCTAssertEqual(validations, 1)
        network.finish(.success(first))
        await validation.value
        XCTAssertEqual(account.validationState, .valid)
    }

    func testRevalidationPersistsOnlyChangedProfile() async throws {
        let storage = AccountTestStorage()
        let saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        storage.saved = saved
        let updated = NeteaseProfile(userID: first.userID, nickname: "Updated", avatarURL: nil)
        var profile = first
        let account = makeAccount(storage) { _ in profile }

        await account.restore()
        await account.revalidate()
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertEqual(storage.saved, saved)
        XCTAssertTrue(storage.writes.isEmpty)

        profile = updated
        await account.revalidate()
        XCTAssertEqual(account.profile, updated)
        XCTAssertEqual(storage.writes.map(\.profile), [updated])
    }

    func testEmptyOrUnreadableCredentialFinishesCachePhaseWithoutNetwork() async {
        for fails in [false, true] {
            let storage = AccountTestStorage()
            if fails { storage.readError = NeteaseAccountError.keychain(-1) }
            let account = makeAccount(storage, validate: { _ in
                XCTFail("The cache phase must not validate credentials")
                return self.first
            })
            await account.restoreCachedContent()
            XCTAssertNil(account.profile)
            XCTAssertEqual(storage.reads, 1)
            XCTAssertEqual(account.validationState, fails ? .unverified : .signedOut)
            XCTAssertEqual(account.error != nil, fails)
            XCTAssertEqual(storage.deletions, 0)
            XCTAssertEqual(account.restoredPlaybackIdentity, fails ? .pending : .signedOut)
        }
    }

    func testTransientCredentialReadRetainsQueueSnapshotUntilIdentityRecovery() async throws {
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        storage.readError = NeteaseAccountError.keychain(-25308)
        let account = makeAccount(storage, validate: { _ in self.first })
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let song = LibrarySongItem(id: "netease:1:9", title: "Saved song", artist: "Saved artist",
                                  album: "", albumArtist: "", trackNumber: 0, artwork: .file(URL(fileURLWithPath: "/tmp/saved-cover.jpg")))
        let saved = NowPlayingModel.SavedQueue(ids: [song.id], index: 0, elapsed: 32,
            repeatMode: .off, shuffled: false, songs: [PlaybackSongSnapshot(song)])
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback(); try? FileManager.default.removeItem(at: url) }
        player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(player.restoreQueue(songs: [], restoredState: .success(saved)))

        await account.restoreCachedContent()
        XCTAssertEqual(account.restoredPlaybackIdentity, .pending)
        player.saveQueueForBackground()
        await player.flushQueuePersistence()
        let retained = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(retained.songs?.first?.title, song.title)
        XCTAssertEqual(retained.elapsed, 32)
        XCTAssertFalse(player.hasAudioEngine)

        storage.readError = nil
        await account.restoreCachedContent()
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedIn("1"))
        guard case let .signedIn(owner) = account.restoredPlaybackIdentity else {
            return XCTFail("Recovered credentials must publish the saved owner")
        }
        player.restoreOnlineIdentity(ownerID: owner)
        XCTAssertEqual(player.current.title, song.title)
        XCTAssertEqual(player.current.artist, song.artist)
        XCTAssertEqual(player.current.artwork, song.artwork)
        XCTAssertEqual(player.elapsed, 32)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.hasAudioEngine)
        XCTAssertEqual(storage.reads, 2)
        XCTAssertEqual(storage.deletions, 0)
        await player.flushQueuePersistence()
    }

    func testLibraryCacheRestorationLeavesHomeForItsIndependentPhase() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = NeteaseHomeStore(directory: directory)
        let saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        var validations = 0
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in validations += 1; return self.first }, cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() }, clearAvatarCache: {}, home: home)

        await account.restoreCachedContent()
        XCTAssertEqual(account.profile, first)
        XCTAssertNil(home.userID)
        XCTAssertEqual(validations, 0)

        await account.restoreHomeCachedContent()
        XCTAssertEqual(home.userID, first.userID)
        XCTAssertEqual(validations, 0)
        XCTAssertEqual(account.validationState, .unverified)
    }

    func testUnreadableCredentialStillRestoresOnlyPublicHomeCache() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let publicPlaylist = NeteaseMusicPlaylist(id: 12, title: "Public", creator: "Creator", creatorID: 42,
                                                  artworkURL: nil, trackCount: 1, isFavorites: false)
        let privatePlaylist = NeteaseMusicPlaylist(id: 13, title: "Private", creator: "Creator", creatorID: 42,
                                                   artworkURL: nil, trackCount: 1, isFavorites: false)
        let cache = NeteasePageCache(directory: directory)
        try await cache.save([publicPlaylist], scope: "public", key: "recommendations")
        try await cache.save([privatePlaylist], scope: String(first.userID), key: "recommendations")
        let home = NeteaseHomeStore(directory: directory)
        let account = NeteaseAccount(readSession: { throw NeteaseAccountError.keychain(-34018) },
            saveSession: { _ in XCTFail("Public restoration must not save credentials") },
            deleteSession: { XCTFail("Public restoration must not delete credentials") },
            validateCredential: { _ in XCTFail("Public restoration must not validate credentials"); return self.first },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, home: home)

        await account.restoreCachedContent()
        await account.restoreHomeCachedContent()

        XCTAssertTrue(home.isReady)
        XCTAssertNil(home.userID)
        XCTAssertEqual(home.recommendations, [publicPlaylist])
        XCTAssertFalse(account.hasRestored)
        XCTAssertEqual(account.restoredPlaybackIdentity, .pending)
        XCTAssertEqual(account.errorTechnicalDetails, "Keychain OSStatus -34018")
    }

    func testLogoutWaitsForCacheReadAndRejectsItsLateSession() async throws {
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        let read = AccountTestRequest<Void>()
        storage.beforeRead = { try await read.value() }
        let account = makeAccount(storage, validate: { _ in
            XCTFail("Cancelled cache restoration must not validate credentials")
            return self.first
        })
        let restoration = Task { await account.restoreCachedContent() }
        await read.started.wait()
        let loggingOut = expectation(description: "Logout cancels cached session restoration")
        _ = withObservationTracking { account.isLoggingOut } onChange: { loggingOut.fulfill() }
        let logout = Task { try await account.logout() }
        await fulfillment(of: [loggingOut], timeout: 2)
        read.finish(.success(()))
        await restoration.value
        try await logout.value
        XCTAssertNil(account.profile)
        XCTAssertNil(storage.saved)
        XCTAssertEqual(account.validationState, .signedOut)
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedOut)
    }

    func makeAccount(_ storage: AccountTestStorage,
                             validate: @escaping @MainActor (NeteaseCredential) async throws -> NeteaseProfile,
                             cached: @escaping @MainActor (URL) async -> Data? = { _ in nil },
                             avatar: @escaping @MainActor (URL) async throws -> Data = { _ in Data() },
                             startupAvatar: NeteaseAvatarSnapshot? = nil) -> NeteaseAccount {
        NeteaseAccount(readSession: { try await storage.read() },
                       saveSession: { try await storage.save($0) },
                       deleteSession: { try await storage.delete() },
                       validateCredential: validate, cachedAvatar: cached, loadAvatar: avatar,
                       clearAvatarCache: { storage.clearAvatars() },
                       startupAvatar: startupAvatar,
                       saveAvatarSnapshot: { await storage.saveAvatar($0, profile: $1) })
    }

    func testServiceAuthenticationErrorPreservesValidCredential() async throws {
        let storage = AccountTestStorage()
        var requests = 0
        let account = makeAccount(storage) { _ in requests += 1; return self.first }
        try await account.completeLogin(credential: credential("valid"))
        await account.recheckAuthentication()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(account.profile?.userID, first.userID)
        XCTAssertEqual(storage.saved?.profile.userID, first.userID)
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertNil(account.error)
    }

    func testServiceAuthenticationRecheckClearsExpiredCredential() async throws {
        let storage = AccountTestStorage()
        let account = makeAccount(storage) { _ in
            if let error = storage.validationError { throw error }
            return self.first
        }
        try await account.completeLogin(credential: credential("expired"))
        storage.validationError = NeteaseAccountError.authenticationRequired
        await account.recheckAuthentication()
        XCTAssertNil(storage.saved)
        XCTAssertNil(account.profile)
        XCTAssertEqual(account.validationState, .requiresLogin)
        XCTAssertNotNil(account.error)
    }

    func testInitializationHasNoSideEffectsAndEmptyRestoreDoesNotRequestAccount() async {
        let storage = AccountTestStorage()
        var requests = 0
        let account = makeAccount(storage) { _ in requests += 1; return self.first }
        XCTAssertEqual(storage.reads, 0)
        XCTAssertEqual(requests, 0)
        await account.restore()
        await account.restore()
        await account.revalidate()
        XCTAssertEqual(storage.reads, 1)
        XCTAssertEqual(requests, 0)
        XCTAssertNil(account.profile)
        XCTAssertEqual(account.validationState, .signedOut)
    }

    func testRestoreAndForegroundValidationJoinTheSameRequest() async throws {
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        let request = AccountTestRequest<NeteaseProfile>()
        var requests = 0
        let account = makeAccount(storage) { _ in requests += 1; return try await request.value() }
        let original = Task { await account.restore() }
        await request.started.wait()
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(account.validationState, .validating)
        let restoring = AccountTestSignal(), foregrounding = AccountTestSignal()
        let duplicate = Task { restoring.open(); await account.restore() }
        let foreground = Task { foregrounding.open(); await account.revalidate() }
        await restoring.wait()
        await foregrounding.wait()
        request.finish(.success(first))
        await original.value
        await duplicate.value
        await foreground.value
        XCTAssertEqual(storage.reads, 1)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertNil(account.error)
        XCTAssertEqual(storage.cacheClears, 0)
    }

    func testRestorePublishesSavedAvatarWhileAccountValidationIsPending() async throws {
        let storage = AccountTestStorage()
        let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: URL(string: "https://example.com/restored.png"))
        storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
        let validation = AccountTestRequest<NeteaseProfile>()
        let image = AccountTestRequest<Data>()
        let imageReturned = AccountTestSignal()
        let bytes = Data([1, 2, 3])
        let account = makeAccount(storage, validate: { _ in try await validation.value() }, avatar: { _ in
            defer { imageReturned.open() }
            return try await image.value()
        })
        let restore = Task { await account.restore() }
        await validation.started.wait()
        await image.started.wait()
        XCTAssertEqual(account.profile, profile)
        XCTAssertEqual(account.validationState, .validating)
        XCTAssertNil(account.avatarData)
        image.finish(.success(bytes))
        await imageReturned.wait()
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertEqual(account.validationState, .validating)
        XCTAssertTrue(storage.writes.isEmpty)
        validation.finish(.success(profile))
        await restore.value
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertNil(account.error)
    }

    func testRestorePublishesCachedAvatarBeforeNetworkAndKeepsItUntilAuthenticationFails() async throws {
        let storage = AccountTestStorage()
        let url = try XCTUnwrap(URL(string: "https://example.com/cached.png"))
        let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: url)
        storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
        let validation = AccountTestRequest<NeteaseProfile>()
        let image = AccountTestRequest<Data>()
        let imageReturned = AccountTestSignal()
        let bytes = Data([4, 5, 6])
        let account = makeAccount(storage, validate: { _ in try await validation.value() }, cached: {
            XCTAssertEqual($0, url)
            return bytes
        }, avatar: { _ in
            defer { imageReturned.open() }
            return try await image.value()
        })
        let restore = Task { await account.restore() }
        await validation.started.wait()
        await image.started.wait()
        XCTAssertEqual(account.profile, profile)
        XCTAssertEqual(account.validationState, .validating)
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertTrue(storage.writes.isEmpty)
        image.finish(.failure(URLError(.notConnectedToInternet)))
        await imageReturned.wait()
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertEqual(account.validationState, .validating)
        XCTAssertEqual(storage.cacheClears, 0)
        validation.finish(.failure(NeteaseAccountError.authenticationRequired))
        await restore.value
        XCTAssertEqual(account.validationState, .requiresLogin)
        XCTAssertNil(account.avatarData)
        XCTAssertNil(storage.saved)
        XCTAssertEqual(storage.cacheClears, 1)
    }

    func testAuthenticationFailureClearsRestoredAvatarAndRejectsItsLateResponse() async throws {
        for imageFinishesFirst in [true, false] {
            let storage = AccountTestStorage()
            let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: URL(string: "https://example.com/restored.png"))
            storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("expired"))
            let validation = AccountTestRequest<NeteaseProfile>()
            let image = AccountTestRequest<Data>()
            let imageReturned = AccountTestSignal()
            let bytes = Data([1, 2, 3])
            let account = makeAccount(storage, validate: { _ in try await validation.value() }, avatar: { _ in
                defer { imageReturned.open() }
                return try await image.value()
            })
            let restore = Task { await account.restore() }
            await validation.started.wait()
            await image.started.wait()
            if imageFinishesFirst {
                image.finish(.success(bytes))
                await imageReturned.wait()
                XCTAssertEqual(account.avatarData, bytes)
            }
            validation.finish(.failure(NeteaseAccountError.authenticationRequired))
            if !imageFinishesFirst {
                await image.cancelled.wait()
                XCTAssertEqual(account.validationState, .requiresLogin)
                XCTAssertEqual(storage.cacheClears, 0)
                image.finish(.success(bytes))
            }
            await restore.value
            XCTAssertEqual(account.validationState, .requiresLogin)
            XCTAssertNil(account.avatarData)
            XCTAssertNil(storage.saved)
            XCTAssertEqual(storage.deletions, 1)
            XCTAssertTrue(storage.writes.isEmpty)
            XCTAssertEqual(storage.cacheClears, 1)
        }
    }

    func testOfflineValidationKeepsAvatarLoadedFromRestoredProfile() async throws {
        let storage = AccountTestStorage()
        let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: URL(string: "https://example.com/restored.png"))
        let saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
        storage.saved = saved
        let validation = AccountTestRequest<NeteaseProfile>()
        let image = AccountTestRequest<Data>()
        let imageReturned = AccountTestSignal()
        let bytes = Data([1, 2, 3])
        let account = makeAccount(storage, validate: { _ in try await validation.value() }, avatar: { _ in
            defer { imageReturned.open() }
            return try await image.value()
        })
        let restore = Task { await account.restore() }
        await validation.started.wait()
        await image.started.wait()
        image.finish(.success(bytes))
        await imageReturned.wait()
        XCTAssertEqual(account.avatarData, bytes)
        validation.finish(.failure(URLError(.notConnectedToInternet)))
        await restore.value
        XCTAssertEqual(account.profile, profile)
        XCTAssertEqual(account.validationState, .unverified)
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertNotNil(account.error)
        XCTAssertEqual(storage.saved, saved)
        XCTAssertEqual(storage.deletions, 0)
        XCTAssertTrue(storage.writes.isEmpty)
        XCTAssertEqual(storage.cacheClears, 0)
    }

    func testReadFailureIsReportedAndCanBeRetriedWithoutErasingCredential() async throws {
        let storage = AccountTestStorage()
        let saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        storage.saved = saved
        storage.readError = NeteaseAccountError.keychain(-1)
        let account = makeAccount(storage) { _ in self.first }
        await account.restore()
        XCTAssertEqual(account.validationState, .unverified)
        XCTAssertNotNil(account.error)
        XCTAssertEqual(storage.saved, saved)
        XCTAssertEqual(storage.deletions, 0)
        storage.readError = nil
        await account.restore()
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(account.validationState, .valid)
    }

    func testTemporaryFailuresPreserveSavedAccountAndSuccessfulRetryRefreshesIt() async throws {
        let failures: [Error] = [URLError(.notConnectedToInternet), URLError(.timedOut),
                                 NeteaseAccountError.http(503), NeteaseAccountError.invalidResponse]
        for failure in failures {
            let storage = AccountTestStorage()
            let saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
            storage.saved = saved
            storage.validationError = failure
            let refreshed = NeteaseProfile(userID: first.userID, nickname: "Updated", avatarURL: nil)
            let account = makeAccount(storage) { _ in
                if let failure = storage.validationError { throw failure }
                return refreshed
            }
            await account.restore()
            XCTAssertEqual(account.profile, first)
            XCTAssertEqual(account.validationState, .unverified)
            XCTAssertNotNil(account.error)
            XCTAssertEqual(storage.saved, saved)
            XCTAssertEqual(storage.deletions, 0)
            storage.validationError = nil
            await account.revalidate()
            XCTAssertEqual(account.profile, refreshed)
            XCTAssertEqual(account.validationState, .valid)
            XCTAssertNil(account.error)
        }
    }

    func testExplicitAuthenticationFailureRequiresLoginAndRemovesCredential() async throws {
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("expired"))
        var requests = 0
        let account = makeAccount(storage) { _ in requests += 1; throw NeteaseAccountError.authenticationRequired }
        await account.restore()
        XCTAssertNil(account.profile)
        XCTAssertEqual(account.validationState, .requiresLogin)
        XCTAssertNotNil(account.error)
        XCTAssertNil(storage.saved)
        XCTAssertEqual(storage.deletions, 1)
        await account.revalidate()
        XCTAssertEqual(requests, 1)
    }
}

@MainActor
final class AccountTestStorage {
    var saved: NeteaseSavedSession?
    var reads = 0
    var writes: [NeteaseSavedSession] = []
    var deletions = 0
    var cacheClears = 0
    var avatarSnapshot: NeteaseAvatarSnapshot?
    var snapshotWrites: [NeteaseAvatarSnapshot] = []
    var avatarEvents: [String] = []
    var readError: Error?
    var saveError: Error?
    var deleteError: Error?
    var validationError: Error?
    var requiresValidationGate = false
    var beforeRead: (@MainActor () async throws -> Void)?
    var beforeSave: (@MainActor (NeteaseSavedSession) async throws -> Void)?
    var beforeSnapshotSave: (@MainActor (NeteaseAvatarSnapshot) async -> Void)?
    var afterSnapshotSave: (@MainActor (NeteaseAvatarSnapshot) -> Void)?

    func read() async throws -> NeteaseSavedSession? {
        reads += 1
        if let readError { throw readError }
        try await beforeRead?()
        return saved
    }
    func save(_ value: NeteaseSavedSession) async throws {
        if let saveError { throw saveError }
        try await beforeSave?(value)
        saved = value
        writes.append(value)
    }
    func delete() async throws {
        if let deleteError { throw deleteError }
        deletions += 1
        saved = nil
    }

    func saveAvatar(_ data: Data, profile: NeteaseProfile) async {
        guard let url = profile.avatarURL else { return }
        let snapshot = NeteaseAvatarSnapshot(userID: profile.userID, avatarURL: url, data: data)
        await beforeSnapshotSave?(snapshot)
        avatarSnapshot = snapshot
        snapshotWrites.append(snapshot)
        avatarEvents.append("saved:\(profile.userID)")
        afterSnapshotSave?(snapshot)
    }

    func clearAvatars() {
        cacheClears += 1
        avatarSnapshot = nil
        avatarEvents.append("cleared")
    }
}

@MainActor
final class AccountTestSignal {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

@MainActor
final class AccountTestRequest<Value: Sendable> {
    let started = AccountTestSignal()
    let cancelled = AccountTestSignal()
    private var continuation: CheckedContinuation<Value, Error>?

    func value() async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                started.open()
            }
        } onCancel: {
            Task { @MainActor in self.cancelled.open() }
        }
    }
    func finish(_ result: Result<Value, Error>) {
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}
