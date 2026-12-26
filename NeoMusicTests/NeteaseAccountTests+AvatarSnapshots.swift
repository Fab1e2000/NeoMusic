import Foundation
import Observation
import SwiftUI
import UIKit
import XCTest
@testable import NeoMusic

extension NeteaseAccountTests {
    func testStartupSnapshotRendersBeforeRestoreAndSurvivesPendingKeychainRead() async throws {
        let storage = AccountTestStorage()
        let url = try XCTUnwrap(URL(string: "https://example.com/startup.png"))
        let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: url)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 38, height: 38), format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 38, height: 38))
        }
        let snapshot = NeteaseAvatarSnapshot(userID: profile.userID, avatarURL: url, data: bytes)
        storage.avatarSnapshot = snapshot
        storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
        let read = AccountTestRequest<Void>()
        storage.beforeRead = { try await read.value() }
        var validations = 0
        let account = makeAccount(storage, validate: { _ in
            validations += 1
            return profile
        }, avatar: { _ in bytes }, startupAvatar: snapshot)

        XCTAssertNil(account.profile)
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertEqual(storage.reads, 0)
        XCTAssertEqual(validations, 0)
        let renderer = ImageRenderer(content: AccountAvatar(account: account, size: 38))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage)
        assertRedCenter(of: image)
        let attachment = XCTAttachment(image: image)
        attachment.name = "Account avatar before Keychain restoration"
        attachment.lifetime = .keepAlways
        add(attachment)

        let restore = Task { await account.restore() }
        await read.started.wait()
        XCTAssertNil(account.profile)
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertEqual(validations, 0)
        XCTAssertEqual(storage.cacheClears, 0)
        read.finish(.success(()))
        await restore.value
        XCTAssertEqual(account.profile, profile)
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertEqual(account.validationState, .valid)
    }

    func testMatchingStartupSnapshotRemainsVisibleWhileValidationAndAvatarRefreshArePending() async throws {
        let storage = AccountTestStorage()
        let url = try XCTUnwrap(URL(string: "https://example.com/startup.png"))
        let profile = NeteaseProfile(userID: 1, nickname: "Updated name", avatarURL: url)
        let original = Data([11, 12, 13]), refreshed = Data([21, 22, 23])
        let snapshot = NeteaseAvatarSnapshot(userID: profile.userID, avatarURL: url, data: original)
        storage.avatarSnapshot = snapshot
        storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
        let validation = AccountTestRequest<NeteaseProfile>()
        let image = AccountTestRequest<Data>()
        let saved = AccountTestSignal()
        storage.afterSnapshotSave = { _ in saved.open() }
        let account = makeAccount(storage, validate: { _ in try await validation.value() },
                                  avatar: { _ in try await image.value() }, startupAvatar: snapshot)
        let restore = Task { await account.restore() }
        await validation.started.wait()
        await image.started.wait()
        XCTAssertEqual(account.profile, profile)
        XCTAssertEqual(account.avatarData, original)
        XCTAssertEqual(account.startupAvatarData, original)
        XCTAssertEqual(account.validationState, .validating)
        XCTAssertEqual(storage.cacheClears, 0)
        image.finish(.success(refreshed))
        await saved.wait()
        XCTAssertEqual(account.avatarData, refreshed)
        XCTAssertNil(account.startupAvatarData)
        XCTAssertEqual(storage.avatarSnapshot?.data, refreshed)
        XCTAssertEqual(account.validationState, .validating)
        validation.finish(.success(profile))
        await restore.value
        XCTAssertEqual(account.avatarData, refreshed)
        XCTAssertEqual(storage.cacheClears, 0)
    }

    func testMissingCredentialClearsStartupSnapshotAndItsCache() async throws {
        let storage = AccountTestStorage()
        let url = try XCTUnwrap(URL(string: "https://example.com/startup.png"))
        let snapshot = NeteaseAvatarSnapshot(userID: first.userID, avatarURL: url, data: Data([11, 12, 13]))
        storage.avatarSnapshot = snapshot
        let account = makeAccount(storage, validate: { _ in
            XCTFail("No credential must not start account validation")
            return self.first
        }, avatar: { _ in
            XCTFail("No credential must not refresh an avatar")
            return Data()
        }, startupAvatar: snapshot)
        XCTAssertNotNil(account.avatarData)
        await account.restore()
        XCTAssertNil(account.profile)
        XCTAssertNil(account.avatarData)
        XCTAssertNil(storage.avatarSnapshot)
        XCTAssertEqual(account.validationState, .signedOut)
        XCTAssertEqual(storage.cacheClears, 1)
        XCTAssertTrue(storage.snapshotWrites.isEmpty)
    }

    func testStartupSnapshotIsClearedForDifferentOwnerOrMissingAvatarURL() async throws {
        let originalURL = try XCTUnwrap(URL(string: "https://example.com/startup.png"))
        let snapshot = NeteaseAvatarSnapshot(userID: 1, avatarURL: originalURL, data: Data([11, 12, 13]))
        let profiles = [
            NeteaseProfile(userID: 2, nickname: "Other account", avatarURL: originalURL),
            NeteaseProfile(userID: 1, nickname: "No avatar", avatarURL: nil)
        ]
        for profile in profiles {
            let storage = AccountTestStorage()
            storage.avatarSnapshot = snapshot
            storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
            let validation = AccountTestRequest<NeteaseProfile>()
            let image = AccountTestRequest<Data>()
            let imageReturned = AccountTestSignal()
            let account = makeAccount(storage, validate: { _ in try await validation.value() }, avatar: { _ in
                defer { imageReturned.open() }
                return try await image.value()
            }, startupAvatar: snapshot)
            let restore = Task { await account.restore() }
            await validation.started.wait()
            XCTAssertEqual(account.profile, profile)
            XCTAssertNil(account.avatarData)
            XCTAssertNil(storage.avatarSnapshot)
            XCTAssertEqual(storage.cacheClears, 1)
            if profile.avatarURL != nil {
                await image.started.wait()
                image.finish(.failure(URLError(.notConnectedToInternet)))
                await imageReturned.wait()
            }
            validation.finish(.failure(URLError(.notConnectedToInternet)))
            await restore.value
            XCTAssertNil(account.avatarData)
            XCTAssertEqual(account.validationState, .unverified)
            XCTAssertTrue(storage.snapshotWrites.isEmpty)
        }
    }

    func testSameOwnerStartupSnapshotSurvivesChangedURLUntilRefreshSucceeds() async throws {
        let originalURL = try XCTUnwrap(URL(string: "https://p4.music.126.net/avatar.png"))
        let refreshedURL = try XCTUnwrap(URL(string: "https://p3.music.126.net/avatar.png"))
        let original = Data([11, 12, 13]), refreshed = Data([21, 22, 23])
        let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: refreshedURL)
        let snapshot = NeteaseAvatarSnapshot(userID: profile.userID, avatarURL: originalURL, data: original)
        for succeeds in [false, true] {
            let storage = AccountTestStorage()
            storage.avatarSnapshot = snapshot
            storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
            let validation = AccountTestRequest<NeteaseProfile>()
            let image = AccountTestRequest<Data>()
            let retryImage = AccountTestRequest<Data>()
            let imageReturned = AccountTestSignal()
            let snapshotSaved = AccountTestSignal()
            var requestedURLs: [URL] = []
            var validationCount = 0
            storage.afterSnapshotSave = { _ in snapshotSaved.open() }
            let account = makeAccount(storage, validate: { _ in
                validationCount += 1
                if validationCount == 1 { return try await validation.value() }
                return profile
            }, avatar: { url in
                requestedURLs.append(url)
                defer { imageReturned.open() }
                if requestedURLs.count == 1 { return try await image.value() }
                return try await retryImage.value()
            }, startupAvatar: snapshot)
            let restore = Task { await account.restore() }
            await validation.started.wait()
            await image.started.wait()
            XCTAssertEqual(account.profile, profile)
            XCTAssertEqual(account.avatarData, original)
            XCTAssertEqual(storage.avatarSnapshot?.avatarURL, originalURL)
            XCTAssertEqual(storage.avatarSnapshot?.data, original)
            XCTAssertEqual(storage.cacheClears, 0)
            XCTAssertTrue(storage.snapshotWrites.isEmpty)
            XCTAssertEqual(requestedURLs, [refreshedURL])
            validation.finish(.success(profile))
            await restore.value

            if succeeds {
                image.finish(.success(refreshed))
                await snapshotSaved.wait()
            } else {
                image.finish(.failure(URLError(.notConnectedToInternet)))
                await imageReturned.wait()
            }
            XCTAssertEqual(account.avatarData, succeeds ? refreshed : original)
            XCTAssertEqual(storage.avatarSnapshot?.data, succeeds ? refreshed : original)
            XCTAssertEqual(storage.avatarSnapshot?.avatarURL, succeeds ? refreshedURL : originalURL)
            XCTAssertEqual(storage.snapshotWrites.count, succeeds ? 1 : 0)
            XCTAssertEqual(storage.cacheClears, 0)
            XCTAssertEqual(account.validationState, .valid)

            if !succeeds {
                let retry = Task { await account.revalidate() }
                await retryImage.started.wait()
                XCTAssertEqual(requestedURLs, [refreshedURL, refreshedURL])
                XCTAssertEqual(account.avatarData, original)
                XCTAssertEqual(storage.avatarSnapshot?.avatarURL, originalURL)
                XCTAssertTrue(storage.snapshotWrites.isEmpty)
                XCTAssertEqual(storage.cacheClears, 0)
                retryImage.finish(.success(refreshed))
                await snapshotSaved.wait()
                await retry.value
                XCTAssertEqual(account.avatarData, refreshed)
                XCTAssertEqual(storage.avatarSnapshot?.data, refreshed)
                XCTAssertEqual(storage.avatarSnapshot?.avatarURL, refreshedURL)
                XCTAssertEqual(storage.snapshotWrites.map(\.data), [refreshed])
                XCTAssertEqual(storage.cacheClears, 0)
                XCTAssertEqual(validationCount, 2)
            }
        }
    }

    func testValidationChangingAvatarURLKeepsImageAndRejectsLatePreviousURLResponse() async throws {
        let storage = AccountTestStorage()
        let originalURL = try XCTUnwrap(URL(string: "https://p4.music.126.net/avatar.png"))
        let refreshedURL = try XCTUnwrap(URL(string: "https://p3.music.126.net/avatar.png"))
        let originalProfile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: originalURL)
        let refreshedProfile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: refreshedURL)
        let original = Data([11, 12, 13]), stale = Data([31, 32, 33]), refreshed = Data([21, 22, 23])
        let snapshot = NeteaseAvatarSnapshot(userID: originalProfile.userID, avatarURL: originalURL, data: original)
        storage.avatarSnapshot = snapshot
        storage.saved = NeteaseSavedSession(profile: originalProfile, credential: try credential("saved"))
        let validation = AccountTestRequest<NeteaseProfile>()
        let oldImage = AccountTestRequest<Data>()
        let newImage = AccountTestRequest<Data>()
        let snapshotSaved = AccountTestSignal()
        var requestedURLs: [URL] = []
        storage.afterSnapshotSave = { _ in snapshotSaved.open() }
        let account = makeAccount(storage, validate: { _ in try await validation.value() }, avatar: { url in
            requestedURLs.append(url)
            if url == originalURL { return try await oldImage.value() }
            XCTAssertEqual(url, refreshedURL)
            return try await newImage.value()
        }, startupAvatar: snapshot)
        let restore = Task { await account.restore() }
        await validation.started.wait()
        await oldImage.started.wait()
        XCTAssertEqual(account.avatarData, original)
        validation.finish(.success(refreshedProfile))
        await oldImage.cancelled.wait()
        XCTAssertEqual(account.profile, refreshedProfile)
        XCTAssertEqual(account.avatarData, original)
        XCTAssertEqual(storage.avatarSnapshot?.avatarURL, originalURL)
        XCTAssertEqual(storage.cacheClears, 0)
        XCTAssertEqual(requestedURLs, [originalURL])

        oldImage.finish(.success(stale))
        await newImage.started.wait()
        await restore.value
        XCTAssertEqual(requestedURLs, [originalURL, refreshedURL])
        XCTAssertEqual(account.avatarData, original)
        XCTAssertEqual(storage.avatarSnapshot?.data, original)
        XCTAssertTrue(storage.snapshotWrites.isEmpty)
        XCTAssertEqual(storage.cacheClears, 0)

        newImage.finish(.success(refreshed))
        await snapshotSaved.wait()
        XCTAssertEqual(account.avatarData, refreshed)
        XCTAssertEqual(storage.avatarSnapshot?.avatarURL, refreshedURL)
        XCTAssertEqual(storage.avatarSnapshot?.data, refreshed)
        XCTAssertEqual(storage.snapshotWrites.map(\.data), [refreshed])
        XCTAssertEqual(storage.cacheClears, 0)
        XCTAssertEqual(account.validationState, .valid)
    }

    func testKeychainReadFailureKeepsStartupSnapshotUntilCredentialCanBeRead() async throws {
        let storage = AccountTestStorage()
        let url = try XCTUnwrap(URL(string: "https://example.com/startup.png"))
        let bytes = Data([11, 12, 13])
        let snapshot = NeteaseAvatarSnapshot(userID: first.userID, avatarURL: url, data: bytes)
        storage.avatarSnapshot = snapshot
        storage.readError = NeteaseAccountError.keychain(-1)
        let account = makeAccount(storage, validate: { _ in
            XCTFail("Failed credential read must not start validation")
            return self.first
        }, startupAvatar: snapshot)
        await account.restore()
        XCTAssertNil(account.profile)
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertEqual(storage.avatarSnapshot?.data, bytes)
        XCTAssertEqual(account.validationState, .unverified)
        XCTAssertNotNil(account.error)
        XCTAssertEqual(storage.cacheClears, 0)
        XCTAssertEqual(storage.deletions, 0)
    }

    func testLogoutWaitsForPendingSnapshotWriteThenClearsItsLateCommit() async throws {
        let storage = AccountTestStorage()
        let url = try XCTUnwrap(URL(string: "https://example.com/first.png"))
        let profile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: url)
        let bytes = Data([11, 12, 13])
        storage.saved = NeteaseSavedSession(profile: profile, credential: try credential("saved"))
        let write = AccountTestRequest<Void>()
        storage.beforeSnapshotSave = { _ in _ = try? await write.value() }
        let account = makeAccount(storage, validate: { _ in profile }, avatar: { _ in bytes })
        await account.restore()
        await write.started.wait()
        XCTAssertEqual(account.avatarData, bytes)
        XCTAssertTrue(storage.snapshotWrites.isEmpty)
        let logout = Task { try await account.logout() }
        await write.cancelled.wait()
        XCTAssertTrue(account.isLoggingOut)
        XCTAssertEqual(storage.deletions, 0)
        XCTAssertEqual(storage.cacheClears, 0)
        write.finish(.success(()))
        try await logout.value
        XCTAssertEqual(storage.snapshotWrites.map(\.userID), [profile.userID])
        XCTAssertEqual(storage.avatarEvents, ["saved:1", "cleared"])
        XCTAssertNil(storage.avatarSnapshot)
        XCTAssertNil(account.avatarData)
        XCTAssertNil(account.profile)
        XCTAssertNil(storage.saved)
        XCTAssertEqual(account.validationState, .signedOut)
    }

    func testAccountSwitchWaitsForPendingSnapshotWriteBeforePublishingNewAvatar() async throws {
        let storage = AccountTestStorage()
        let firstURL = try XCTUnwrap(URL(string: "https://example.com/first.png"))
        let secondURL = try XCTUnwrap(URL(string: "https://example.com/second.png"))
        let firstProfile = NeteaseProfile(userID: 1, nickname: "First", avatarURL: firstURL)
        let secondProfile = NeteaseProfile(userID: 2, nickname: "Second", avatarURL: secondURL)
        let firstBytes = Data([11, 12, 13]), secondBytes = Data([21, 22, 23])
        let firstCredential = try credential("first")
        storage.saved = NeteaseSavedSession(profile: firstProfile, credential: firstCredential)
        let write = AccountTestRequest<Void>()
        let secondSaved = AccountTestSignal()
        storage.beforeSnapshotSave = { snapshot in
            if snapshot.userID == firstProfile.userID { _ = try? await write.value() }
        }
        storage.afterSnapshotSave = { snapshot in
            if snapshot.userID == secondProfile.userID { secondSaved.open() }
        }
        let account = makeAccount(storage,
                                  validate: { $0 == firstCredential ? firstProfile : secondProfile },
                                  avatar: { $0 == firstURL ? firstBytes : secondBytes })
        await account.restore()
        await write.started.wait()
        let replacement = Task { try await account.completeLogin(credential: credential("second")) }
        await write.cancelled.wait()
        XCTAssertEqual(account.profile, firstProfile)
        XCTAssertEqual(storage.saved?.profile, firstProfile)
        XCTAssertEqual(storage.cacheClears, 0)
        write.finish(.success(()))
        try await replacement.value
        await secondSaved.wait()
        XCTAssertEqual(account.profile, secondProfile)
        XCTAssertEqual(account.avatarData, secondBytes)
        XCTAssertEqual(storage.avatarSnapshot?.userID, secondProfile.userID)
        XCTAssertEqual(storage.avatarSnapshot?.avatarURL, secondURL)
        XCTAssertEqual(storage.avatarSnapshot?.data, secondBytes)
        XCTAssertEqual(storage.avatarEvents, ["saved:1", "cleared", "saved:2"])
        XCTAssertEqual(storage.snapshotWrites.map(\.userID), [firstProfile.userID, secondProfile.userID])
    }

    private func assertRedCenter(of image: UIImage, file: StaticString = #filePath, line: UInt = #line) {
        guard let image = image.cgImage else {
            XCTFail("The native avatar render must contain image pixels", file: file, line: line)
            return
        }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
            return true
        }
        XCTAssertTrue(rendered, file: file, line: line)
        let center = (image.height / 2 * image.width + image.width / 2) * 4
        XCTAssertGreaterThan(pixels[center], 240, file: file, line: line)
        XCTAssertLessThan(pixels[center + 1], 15, file: file, line: line)
        XCTAssertLessThan(pixels[center + 2], 15, file: file, line: line)
        XCTAssertGreaterThan(pixels[center + 3], 240, file: file, line: line)
    }
}
