import Foundation
import Observation
import SwiftUI
import UIKit
import XCTest
@testable import NeoMusic

extension NeteaseAccountTests {
    func testSuccessfulLoginPersistsAndNewAccountInstanceRestoresIt() async throws {
        let storage = AccountTestStorage()
        let account = makeAccount(storage) { _ in self.first }
        try await account.completeLogin(credential: credential("first"))
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertFalse(account.isAuthenticating)
        let restored = makeAccount(storage) { _ in self.first }
        XCTAssertNil(restored.profile)
        await restored.restore()
        XCTAssertEqual(restored.profile, first)
        XCTAssertEqual(restored.validationState, .valid)
    }

    func testCandidateValidationAndPersistenceFailuresKeepThePreviousAccount() async throws {
        let storage = AccountTestStorage()
        let oldCredential = try credential("first")
        let account = makeAccount(storage) { credential in
            if credential == oldCredential { return self.first }
            if let failure = storage.validationError { throw failure }
            return self.second
        }
        try await account.completeLogin(credential: oldCredential)
        let oldSaved = storage.saved
        let oldCacheClears = storage.cacheClears
        storage.validationError = NeteaseAccountError.authenticationRequired
        do { try await account.completeLogin(credential: credential("second")); XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? NeteaseAccountError, .authenticationRequired) }
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertNil(account.error)
        XCTAssertEqual(storage.saved, oldSaved)
        XCTAssertEqual(storage.cacheClears, oldCacheClears)
        storage.validationError = nil
        storage.saveError = NeteaseAccountError.keychain(-1)
        do { try await account.completeLogin(credential: credential("second")); XCTFail("Expected save failure") }
        catch { XCTAssertEqual(error as? NeteaseAccountError, .keychain(-1)) }
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(storage.saved, oldSaved)
        XCTAssertNil(account.error)
        XCTAssertEqual(storage.cacheClears, oldCacheClears)
        storage.saveError = nil
        try await account.completeLogin(credential: credential("second"))
        XCTAssertEqual(account.profile, second)
        XCTAssertEqual(storage.saved?.profile, second)
        XCTAssertEqual(storage.cacheClears, oldCacheClears + 1)
    }

    func testLogoutWaitsForCancelledValidationAndRejectsItsLateSuccess() async throws {
        let storage = AccountTestStorage()
        let request = AccountTestRequest<NeteaseProfile>()
        let account = makeAccount(storage) { _ in try await request.value() }
        let login = Task { try await account.completeLogin(credential: credential("first")) }
        await request.started.wait()
        let logout = Task { try await account.logout() }
        await request.cancelled.wait()
        XCTAssertTrue(account.isLoggingOut)
        XCTAssertEqual(storage.deletions, 0)
        request.finish(.success(first))
        if case .success = await login.result { XCTFail("Cancelled login must fail") }
        try await logout.value
        XCTAssertNil(account.profile)
        XCTAssertNil(storage.saved)
        XCTAssertTrue(storage.writes.isEmpty)
        XCTAssertEqual(account.validationState, .signedOut)
    }

    func testNewLoginWaitsForOlderLoginAndOnlyNewCredentialIsPublished() async throws {
        let storage = AccountTestStorage()
        let request = AccountTestRequest<NeteaseProfile>()
        let oldCredential = try credential("first")
        var requests = 0
        let account = makeAccount(storage) { credential in
            requests += 1
            if credential == oldCredential { return try await request.value() }
            return self.second
        }
        let older = Task { try await account.completeLogin(credential: oldCredential) }
        await request.started.wait()
        let newer = Task { try await account.completeLogin(credential: credential("second")) }
        await request.cancelled.wait()
        XCTAssertEqual(requests, 1)
        request.finish(.success(first))
        if case .success = await older.result { XCTFail("Older login must be cancelled") }
        try await newer.value
        XCTAssertEqual(account.profile, second)
        XCTAssertEqual(storage.writes.map(\.profile), [second])
    }

    func testCancelDuringCredentialSaveRestoresPreviousCredentialBeforeReturning() async throws {
        let storage = AccountTestStorage()
        let oldCredential = try credential("first")
        let account = makeAccount(storage) { $0 == oldCredential ? self.first : self.second }
        try await account.completeLogin(credential: oldCredential)
        let oldSaved = storage.saved
        let oldCacheClears = storage.cacheClears
        let write = AccountTestRequest<Void>()
        storage.beforeSave = { value in if value.profile.userID == self.second.userID { try await write.value() } }
        let login = Task { try await account.completeLogin(credential: credential("second")) }
        await write.started.wait()
        login.cancel()
        await write.cancelled.wait()
        XCTAssertEqual(account.profile, first)
        write.finish(.success(()))
        if case .success = await login.result { XCTFail("Cancelled save must roll back") }
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(storage.saved, oldSaved)
        XCTAssertEqual(storage.writes.suffix(2).map(\.profile), [second, first])
        XCTAssertNil(account.error)
        XCTAssertEqual(storage.cacheClears, oldCacheClears)
    }

    func testLogoutDuringSaveWaitsForRollbackThenDeletesCredential() async throws {
        let storage = AccountTestStorage()
        let write = AccountTestRequest<Void>()
        storage.beforeSave = { _ in try await write.value() }
        let account = makeAccount(storage) { _ in self.first }
        let login = Task { try await account.completeLogin(credential: credential("first")) }
        await write.started.wait()
        let logout = Task { try await account.logout() }
        await write.cancelled.wait()
        XCTAssertEqual(storage.deletions, 0)
        XCTAssertTrue(account.isLoggingOut)
        write.finish(.success(()))
        if case .success = await login.result { XCTFail("Cancelled login must fail") }
        try await logout.value
        XCTAssertNil(storage.saved)
        XCTAssertNil(account.profile)
        XCTAssertEqual(account.validationState, .signedOut)
    }

    func testLogoutDeletionFailureKeepsProfileAndRetryRemovesSavedSession() async throws {
        let storage = AccountTestStorage()
        let account = makeAccount(storage) { _ in self.first }
        try await account.completeLogin(credential: credential("first"))
        let oldCacheClears = storage.cacheClears
        storage.deleteError = NeteaseAccountError.keychain(-1)
        do { try await account.logout(); XCTFail("Expected failed logout") }
        catch { XCTAssertEqual(error as? NeteaseAccountError, .keychain(-1)) }
        XCTAssertEqual(account.profile, first)
        XCTAssertNotNil(storage.saved)
        XCTAssertNotNil(account.error)
        XCTAssertFalse(account.isLoggingOut)
        XCTAssertEqual(storage.cacheClears, oldCacheClears)
        storage.deleteError = nil
        try await account.logout()
        XCTAssertNil(account.profile)
        XCTAssertEqual(storage.cacheClears, oldCacheClears + 1)
        let restored = makeAccount(storage) { _ in XCTFail("Logged-out account must not validate"); return self.first }
        await restored.restore()
        XCTAssertNil(restored.profile)
        XCTAssertEqual(restored.validationState, .signedOut)
        XCTAssertEqual(storage.cacheClears, oldCacheClears + 1)
    }

    func testFailedLogoutRestoresAccountOwnedServices() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "failed-logout-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("first"))
        let artworkSession = PlayerTestFixtures.makeOfflineURLSession()
        defer { artworkSession.invalidateAndCancel() }
        let artworkCache = NeteaseArtworkCache(directory: directory.appendingPathComponent("Artwork"), session: artworkSession)
        let music = NeteaseMusicStore(directory: directory, defaults: defaults, artworkCache: artworkCache)
        let search = NeteaseSearchStore(defaults: defaults, artworkCache: artworkCache)
        let account = NeteaseAccount(readSession: { try await storage.read() },
            saveSession: { try await storage.save($0) }, deleteSession: { try await storage.delete() },
            validateCredential: { _ in self.first }, cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() }, clearAvatarCache: {}, music: music, search: search)
        await account.restoreCachedContent()
        search.record("Account query")
        storage.deleteError = NeteaseAccountError.keychain(-1)

        do { try await account.logout(); XCTFail("Expected failed logout") }
        catch { XCTAssertEqual(error as? NeteaseAccountError, .keychain(-1)) }

        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(music.userID, first.userID)
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedIn(String(first.userID)))
        XCTAssertEqual(search.history, ["Account query"])
        XCTAssertNotNil(account.error)

        storage.deleteError = nil
        try await account.logout()
        XCTAssertNil(music.userID)
        XCTAssertTrue(search.history.isEmpty)
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedOut)
    }

    func testNewLoginWaitsForCancelledSaveRollbackBeforePublishingNextAccount() async throws {
        let storage = AccountTestStorage()
        let firstCredential = try credential("first"), secondCredential = try credential("second")
        let third = NeteaseProfile(userID: 3, nickname: "Third", avatarURL: nil)
        var requests = 0
        let account = makeAccount(storage) {
            requests += 1
            if $0 == firstCredential { return self.first }
            return $0 == secondCredential ? self.second : third
        }
        try await account.completeLogin(credential: firstCredential)
        let write = AccountTestRequest<Void>()
        storage.beforeSave = { value in if value.profile.userID == self.second.userID { try await write.value() } }
        let older = Task { try await account.completeLogin(credential: secondCredential) }
        await write.started.wait()
        let newer = Task { try await account.completeLogin(credential: credential("third")) }
        await write.cancelled.wait()
        XCTAssertEqual(requests, 2)
        write.finish(.success(()))
        if case .success = await older.result { XCTFail("Cancelled write must roll back") }
        try await newer.value
        XCTAssertEqual(account.profile, third)
        XCTAssertEqual(storage.saved?.profile, third)
        XCTAssertEqual(storage.writes.map(\.profile), [first, second, first, third])
    }

    func testSwitchWaitsForOldRevalidationAndRejectsItsLateProfile() async throws {
        let storage = AccountTestStorage()
        let request = AccountTestRequest<NeteaseProfile>()
        let firstCredential = try credential("first")
        let account = makeAccount(storage) { credential in
            if credential != firstCredential { return self.second }
            if storage.requiresValidationGate { return try await request.value() }
            return self.first
        }
        try await account.completeLogin(credential: firstCredential)
        storage.requiresValidationGate = true
        let validation = Task { await account.revalidate() }
        await request.started.wait()
        let replacement = Task { try await account.completeLogin(credential: credential("second")) }
        await request.cancelled.wait()
        XCTAssertEqual(account.profile, first)
        XCTAssertEqual(storage.writes.count, 1)
        request.finish(.success(NeteaseProfile(userID: 1, nickname: "Late", avatarURL: nil)))
        await validation.value
        try await replacement.value
        XCTAssertEqual(account.profile, second)
        XCTAssertEqual(storage.writes.map(\.profile), [first, second])
    }

    func testLogoutDuringCredentialReadWaitsAndNeverRestoresOldProfile() async throws {
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("first"))
        let read = AccountTestRequest<Void>()
        storage.beforeRead = { try await read.value() }
        var requests = 0
        let account = makeAccount(storage) { _ in requests += 1; return self.first }
        let restore = Task { await account.restore() }
        await read.started.wait()
        let logout = Task { try await account.logout() }
        await read.cancelled.wait()
        XCTAssertEqual(storage.deletions, 0)
        read.finish(.success(()))
        await restore.value
        try await logout.value
        XCTAssertEqual(requests, 0)
        XCTAssertNil(account.profile)
        XCTAssertNil(storage.saved)
    }

    func testAvatarFailureKeepsValidatedAccountUsable() async throws {
        let storage = AccountTestStorage()
        let finished = AccountTestSignal()
        let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: URL(string: "https://example.com/a.png"))
        let account = makeAccount(storage, validate: { _ in profile }, avatar: { _ in
            defer { finished.open() }
            throw URLError(.notConnectedToInternet)
        })
        try await account.completeLogin(credential: credential("first"))
        await finished.wait()
        XCTAssertEqual(account.profile, profile)
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertNil(account.error)
        XCTAssertNil(account.avatarData)
    }

    func testSwitchWaitsForOldAvatarAndDoesNotPublishLateImage() async throws {
        let storage = AccountTestStorage()
        let image = AccountTestRequest<Data>()
        let avatarProfile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: URL(string: "https://example.com/a.png"))
        let oldCredential = try credential("first")
        let account = makeAccount(storage, validate: { $0 == oldCredential ? avatarProfile : self.second },
                                  avatar: { _ in try await image.value() })
        try await account.completeLogin(credential: oldCredential)
        let oldCacheClears = storage.cacheClears
        await image.started.wait()
        let replacement = Task { try await account.completeLogin(credential: credential("second")) }
        await image.cancelled.wait()
        XCTAssertEqual(account.profile, avatarProfile)
        XCTAssertEqual(storage.writes.count, 1)
        XCTAssertEqual(storage.cacheClears, oldCacheClears)
        image.finish(.success(Data([1, 2, 3])))
        try await replacement.value
        XCTAssertEqual(account.profile, second)
        XCTAssertNil(account.avatarData)
        XCTAssertEqual(storage.cacheClears, oldCacheClears + 1)
    }

    func testLogoutWaitsForAvatarAndAvatarFailureDoesNotInvalidateAccount() async throws {
        let storage = AccountTestStorage()
        let image = AccountTestRequest<Data>()
        let avatarProfile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: URL(string: "https://example.com/a.png"))
        let account = makeAccount(storage, validate: { _ in avatarProfile }, avatar: { _ in try await image.value() })
        try await account.completeLogin(credential: credential("first"))
        await image.started.wait()
        XCTAssertEqual(account.validationState, .valid)
        XCTAssertFalse(account.isAuthenticating)
        let logout = Task { try await account.logout() }
        await image.cancelled.wait()
        XCTAssertEqual(storage.deletions, 0)
        image.finish(.failure(URLError(.notConnectedToInternet)))
        try await logout.value
        XCTAssertNil(account.avatarData)
        XCTAssertNil(account.error)
        XCTAssertNil(account.profile)
    }

    func testRollbackFailureIsReportedAndLogoutCanClearTheRemainingCredential() async throws {
        let storage = AccountTestStorage()
        let write = AccountTestRequest<Void>()
        storage.beforeSave = { _ in try await write.value() }
        storage.deleteError = NeteaseAccountError.keychain(-1)
        let account = makeAccount(storage) { _ in self.first }
        let login = Task { try await account.completeLogin(credential: credential("first")) }
        await write.started.wait()
        login.cancel()
        await write.cancelled.wait()
        write.finish(.success(()))
        if case .success = await login.result { XCTFail("Rollback failure must be reported") }
        XCTAssertNil(account.profile)
        XCTAssertNotNil(account.error)
        XCTAssertNotNil(storage.saved)
        storage.deleteError = nil
        try await account.logout()
        XCTAssertNil(storage.saved)
        XCTAssertNil(account.error)
    }

    func testRevalidateDuringCacheOnlyRestorationStillValidatesSession() async throws {
        let storage = AccountTestStorage()
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        let read = AccountTestRequest<Void>()
        storage.beforeRead = { try await read.value() }
        var validations = 0
        let account = makeAccount(storage, validate: { _ in
            validations += 1
            return self.first
        })

        let cached = Task { await account.restoreCachedContent() }
        await read.started.wait()
        let revalidate = Task { await account.revalidate() }
        await Task.yield()
        read.finish(.success(()))
        await cached.value
        await revalidate.value

        XCTAssertEqual(storage.reads, 1)
        XCTAssertEqual(validations, 1)
        XCTAssertEqual(account.validationState, .valid)
    }

    func testOnlineLibraryIntegrationSyncsAccountWriterWithSessionState() async throws {
        let storage = AccountTestStorage()
        let account = makeAccount(storage) { _ in
            if let error = storage.validationError { throw error }
            return self.first
        }
        let container = AppContainer()
        let integration = OnlineLibraryIntegration(account: account, container: container)

        // Signed out: accountWriter is nil so local playlist creation works without NetEase login.
        XCTAssertNil(container.playlistLibrary.accountWriter)
        let created = container.playlistLibrary.createPlaylist(named: "本地歌单", artwork: .playlist, in: nil)
        XCTAssertNotNil(created)
        XCTAssertEqual(created?.title, "本地歌单")
        XCTAssertTrue(container.playlistLibrary.playlists.contains { $0.id == created?.id })

        // Signing in restores accountWriter.
        try await account.completeLogin(credential: credential("valid"))
        integration.syncAccountWriter()
        XCTAssertTrue(container.playlistLibrary.accountWriter as AnyObject === integration)

        // Expired session (.requiresLogin) clears accountWriter.
        storage.validationError = NeteaseAccountError.authenticationRequired
        await account.recheckAuthentication()
        integration.syncAccountWriter()
        XCTAssertEqual(account.validationState, .requiresLogin)
        XCTAssertNil(container.playlistLibrary.accountWriter)

        // Cached offline session (.unverified) keeps accountWriter attached.
        storage.validationError = nil
        storage.saved = NeteaseSavedSession(profile: first, credential: try credential("saved"))
        let cachedAccount = makeAccount(storage) { _ in self.first }
        let cachedContainer = AppContainer()
        let cachedIntegration = OnlineLibraryIntegration(account: cachedAccount, container: cachedContainer)
        XCTAssertNil(cachedContainer.playlistLibrary.accountWriter)
        await cachedAccount.restoreCachedContent()
        cachedIntegration.syncAccountWriter()
        XCTAssertEqual(cachedAccount.validationState, .unverified)
        XCTAssertTrue(cachedContainer.playlistLibrary.accountWriter as AnyObject === cachedIntegration)

        // Logout clears accountWriter.
        try await cachedAccount.logout()
        cachedIntegration.syncAccountWriter()
        XCTAssertNil(cachedContainer.playlistLibrary.accountWriter)
    }
}
