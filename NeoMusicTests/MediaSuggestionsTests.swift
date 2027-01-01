import Foundation
import FrontAMCore
import ImageIO
import Intents
import UIKit
import XCTest
@testable import NeoMusic

@MainActor
private final class RecordingMediaSuggestionSubmitter: MediaSuggestionSystemSubmitting {
    struct UserContextCall: Equatable {
        let libraryItemCount: Int?
        let subscriptionStatus: MediaSuggestionSubscriptionStatus
    }

    struct DonationCall: Equatable {
        let item: MediaSuggestionRenderedItem
        let groupID: String
    }

    var userContexts: [UserContextCall] = []
    var donations: [DonationCall] = []
    var suggestedSubmissions: [[MediaSuggestionRenderedItem]] = []
    var deletedIdentifiers: [[String]] = []
    var deletedGroupIDs: [String] = []

    func applyUserContext(libraryItemCount: Int?, subscriptionStatus: MediaSuggestionSubscriptionStatus) {
        userContexts.append(.init(libraryItemCount: libraryItemCount, subscriptionStatus: subscriptionStatus))
    }

    func donatePlayIntent(_ item: MediaSuggestionRenderedItem, groupID: String) async {
        donations.append(.init(item: item, groupID: groupID))
    }

    func setSuggestedIntents(_ items: [MediaSuggestionRenderedItem]) {
        suggestedSubmissions.append(items)
    }

    func deleteDonations(identifiers: [String]) async {
        deletedIdentifiers.append(identifiers)
    }

    func deleteDonations(groupID: String) async {
        deletedGroupIDs.append(groupID)
    }
}

@MainActor
final class MediaSuggestionsTests: XCTestCase {
    func testContainerIDRoundTripAndEdgeCharacters() {
        let cases: [MediaSuggestionContainerID] = [
            .favorites(ownerID: nil),
            .favorites(ownerID: "123456"),
            .localAlbum(albumID: "folder:Disc 1: Live/2026 🎵"),
            .localAlbum(albumID: "椎名林檎\u{001F}無罪モラトリアム"),
            .localPlaylist(playlistID: "local:playlist/with:colons"),
            .onlineAlbum(ownerID: nil, albumID: 998877),
            .onlineAlbum(ownerID: "42", albumID: 998877),
            .accountPlaylist(ownerID: "42", playlistID: 7654321),
            .homePlaylist(ownerID: nil, playlistID: 3136952023),
            .homePlaylist(ownerID: "42", playlistID: 3136952023),
            .dailyRecommended(ownerID: "42"),
        ]

        for expected in cases {
            let encoded = expected.rawValue
            let decoded = MediaSuggestionContainerID(rawValue: encoded)
            XCTAssertEqual(decoded, expected, "Failed round-trip for \(encoded)")
        }

        // Daily recommended ID must stay identical across calendar dates for Siri habit learning.
        let day1 = MediaSuggestionContainerID(reference: PlaybackCollectionReference(kind: .daily, id: "2027-01-01", ownerID: "42", title: "每日推荐"))
        let day2 = MediaSuggestionContainerID(reference: PlaybackCollectionReference(kind: .daily, id: "2027-01-02", ownerID: "42", title: "每日推荐"))
        XCTAssertEqual(day1, day2)
        XCTAssertEqual(day1?.rawValue, "neomusic-container:v1:daily:42")

        // Cross-matching between home playlist and account playlist with same playlist ID.
        let homeID = MediaSuggestionContainerID.homePlaylist(ownerID: "42", playlistID: 888)
        let accountRef = PlaybackCollectionReference(kind: .onlinePlaylist, id: "netease-playlist:42:888", ownerID: "42", title: "Radar")
        XCTAssertTrue(homeID.matches(reference: accountRef))

        // Invalid & unsupported inputs must fail safely.
        XCTAssertNil(MediaSuggestionContainerID(rawValue: ""))
        XCTAssertNil(MediaSuggestionContainerID(rawValue: "neomusic-container:v2:daily:42"))
        XCTAssertNil(MediaSuggestionContainerID(rawValue: "neomusic-container:v1:daily:"))
        XCTAssertNil(MediaSuggestionContainerID(rawValue: "neomusic-container:v1:local-album:!!!"))
        XCTAssertNil(MediaSuggestionContainerID(rawValue: "neomusic-container:v1:account-playlist:42:notanumber"))
        XCTAssertNil(MediaSuggestionContainerID(rawValue: "neomusic-container:v1:online-album:42:0"))
    }

    func testCandidateRankerOrderingDeduplicationGuestAndOfflineGating() {
        let localA = MediaSuggestionCandidate(
            id: .localAlbum(albumID: "album-a"),
            title: "Album A",
            tier: .recentPlayed,
            orderKey: 10,
            isOnline: false,
            isOfflinePlayable: true
        )
        let localADuplicate = MediaSuggestionCandidate(
            id: .localAlbum(albumID: "album-a"),
            title: "Album A Dup",
            tier: .pinned,
            orderKey: 99,
            isOnline: false,
            isOfflinePlayable: true
        )
        let daily = MediaSuggestionCandidate(
            id: .dailyRecommended(ownerID: "100"),
            title: "每日推荐",
            tier: .dailyOrFavorites,
            orderKey: 2,
            isOnline: true,
            isOfflinePlayable: false
        )
        let downloadedPlaylist = MediaSuggestionCandidate(
            id: .accountPlaylist(ownerID: "100", playlistID: 555),
            title: "离线歌单",
            tier: .pinned,
            orderKey: 5,
            isOnline: true,
            isOfflinePlayable: true
        )
        let otherAccountPlaylist = MediaSuggestionCandidate(
            id: .accountPlaylist(ownerID: "999", playlistID: 777),
            title: "他人歌单",
            tier: .active,
            orderKey: 100,
            isOnline: true,
            isOfflinePlayable: true
        )
        let deletedLocal = MediaSuggestionCandidate(
            id: .localAlbum(albumID: "deleted"),
            title: "已删除专辑",
            tier: .active,
            orderKey: 100,
            isOnline: false,
            isOfflinePlayable: true,
            isDeleted: true
        )
        let emptyLocal = MediaSuggestionCandidate(
            id: .localPlaylist(playlistID: "empty"),
            title: "空歌单",
            tier: .active,
            orderKey: 100,
            isOnline: false,
            isOfflinePlayable: true,
            isEmpty: true
        )

        let all = [deletedLocal, emptyLocal, otherAccountPlaylist, localADuplicate, downloadedPlaylist, daily, localA]

        // Signed in & online: excludes deleted, empty, and other account; preserves tier order and dedupes localA.
        let onlineRanked = MediaSuggestionCandidateRanker.rank(candidates: all, activeOwnerID: "100", isOffline: false)
        XCTAssertEqual(onlineRanked.map(\.id), [localA.id, daily.id, downloadedPlaylist.id])

        // Signed in & offline: drops non-offline-playable daily, keeps localA & downloadedPlaylist.
        let offlineRanked = MediaSuggestionCandidateRanker.rank(candidates: all, activeOwnerID: "100", isOffline: true)
        XCTAssertEqual(offlineRanked.map(\.id), [localA.id, downloadedPlaylist.id])

        // Logged out (guest): drops all account-scoped online items, keeps pure local only.
        let guestRanked = MediaSuggestionCandidateRanker.rank(candidates: all, activeOwnerID: nil, isOffline: false)
        XCTAssertEqual(guestRanked.map(\.id), [localA.id])
    }

    func testArtworkCompressionCapsAt384JPEG() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1200))
        let image = renderer.image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 1200))
        }
        let imageData = try XCTUnwrap(image.pngData())
        let compressed = await MediaSuggestionArtworkResolver.compress(rawData: imageData)
        let jpeg = try XCTUnwrap(compressed)
        XCTAssertLessThan(jpeg.count, 60_000)

        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThanOrEqual(width, 384)
        XCTAssertLessThanOrEqual(height, 384)
    }

    private func makeIsolatedAccount() -> NeteaseAccount {
        NeteaseAccount(
            readSession: { nil },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in throw URLError(.userAuthenticationRequired) },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {}
        )
    }

    private func makeIsolatedContainer(in root: URL) throws -> (container: AppContainer, docs: URL) {
        let docs = root.appending(path: "Documents", directoryHint: .isDirectory)
        let store = root.appending(path: "Store", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        return (AppContainer(albumDefaults: autoplayTestDefaults(), documents: docs, store: store), docs)
    }

    func testCoordinatorDedupesDonationsAndClearsOnDeleteAndLogout() async throws {
        let tempDir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverURL = tempDir.appending(path: "cover.png")
        try XCTUnwrap(PlayerTestFixtures.artwork().pngData()).write(to: coverURL)

        let songA = LibrarySongItem(
            id: "local-a1",
            title: "Track A1",
            artist: "Artist A",
            album: "Album A",
            albumArtist: "Artist A",
            trackNumber: 1,
            artwork: .file(coverURL),
            artworkURL: coverURL
        )
        let songB = LibrarySongItem(
            id: "local-b1",
            title: "Track B1",
            artist: "Artist B",
            album: "Album B",
            albumArtist: "Artist B",
            trackNumber: 1,
            artwork: .file(coverURL),
            artworkURL: coverURL
        )

        let (container, _) = try makeIsolatedContainer(in: tempDir)
        defer { container.player.shutdownPlayback() }
        container.songLibrary.replace([songA, songB])
        let account = makeIsolatedAccount()
        let submitter = RecordingMediaSuggestionSubmitter()
        let coordinator = MediaSuggestionsCoordinator(submitter: submitter, debounceDuration: .milliseconds(10))
        let runtime = AppRuntime(account: account, container: container, mediaSuggestions: coordinator)
        coordinator.attach(runtime: runtime)

        // Unauthenticated user context must never report .notSubscribed.
        coordinator.handleInitialRestoreCompleted()
        await coordinator.waitForPendingPublish()
        XCTAssertEqual(submitter.userContexts.last?.subscriptionStatus, .unknown)
        XCTAssertNotNil(submitter.userContexts.last?.libraryItemCount)
        XCTAssertFalse(submitter.suggestedSubmissions.isEmpty)

        // Consecutive same-container playback starts only donate once.
        let refA = PlaybackCollectionReference(kind: .localAlbum, id: songA.albumID, ownerID: nil, title: "Album A")
        let refB = PlaybackCollectionReference(kind: .localAlbum, id: songB.albumID, ownerID: nil, title: "Album B")
        coordinator.recordCollectionPlaybackStarted(refA)
        coordinator.recordCollectionPlaybackStarted(refA)
        try await Task.sleep(for: .milliseconds(60))
        await coordinator.waitForPendingPublish()
        XCTAssertEqual(submitter.donations.count, 1)
        XCTAssertEqual(submitter.donations.first?.item.id, .localAlbum(albumID: songA.albumID))
        XCTAssertNotNil(submitter.donations.first?.item.artworkJPEGData)

        // Switching to container B donates a second time.
        coordinator.recordCollectionPlaybackStarted(refB)
        try await Task.sleep(for: .milliseconds(60))
        await coordinator.waitForPendingPublish()
        XCTAssertEqual(submitter.donations.count, 2)

        // Deleting container B deletes its specific interaction identifier.
        let idB = MediaSuggestionContainerID.localAlbum(albumID: songB.albumID)
        coordinator.handleContainerDeleted(idB)
        try await Task.sleep(for: .milliseconds(60))
        await coordinator.waitForPendingPublish()
        XCTAssertTrue(submitter.deletedIdentifiers.contains([idB.rawValue]))

        // Logging out account 42 deletes its groupIdentifier donations.
        coordinator.handleAccountLoggedOut(previousOwnerID: "42")
        try await Task.sleep(for: .milliseconds(60))
        await coordinator.waitForPendingPublish()
        XCTAssertTrue(submitter.deletedGroupIDs.contains("account:42"))
    }

    func testPlaySuggestedCollectionBypassesQueueConfirmationAndResumesActiveContainer() async throws {
        let tempDir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (container, _) = try makeIsolatedContainer(in: tempDir)
        defer { container.player.shutdownPlayback() }

        let musicRoot = container.runtime.root
        try PlayerTestFixtures.silentAudio(at: musicRoot.appending(path: "a1.wav"), seconds: 4)
        try PlayerTestFixtures.silentAudio(at: musicRoot.appending(path: "a2.wav"), seconds: 4)
        try PlayerTestFixtures.silentAudio(at: musicRoot.appending(path: "b1.wav"), seconds: 4)

        let songA1 = LibrarySongItem(id: "a1.wav", title: "A1", artist: "Artist A", album: "Album A", albumArtist: "Artist A", trackNumber: 1, artwork: .missing, duration: 4)
        let songA2 = LibrarySongItem(id: "a2.wav", title: "A2", artist: "Artist A", album: "Album A", albumArtist: "Artist A", trackNumber: 2, artwork: .missing, duration: 4)
        let songB1 = LibrarySongItem(id: "b1.wav", title: "B1", artist: "Artist B", album: "Album B", albumArtist: "Artist B", trackNumber: 1, artwork: .missing, duration: 4)

        let account = makeIsolatedAccount()
        let submitter = RecordingMediaSuggestionSubmitter()
        let coordinator = MediaSuggestionsCoordinator(submitter: submitter, debounceDuration: .milliseconds(10))
        let runtime = AppRuntime(account: account, container: container, mediaSuggestions: coordinator)
        runtime.start()
        defer { runtime.startupTask?.cancel() }
        await runtime.waitForLocalPlaybackReadiness()
        container.songLibrary.replace([songA1, songA2, songB1])

        // Start Album A at track 2 and insert a user-queued track (so hasUserQueuedUpcoming == true).
        let refA = PlaybackCollectionReference(kind: .localAlbum, id: songA1.albumID, ownerID: nil, title: "Album A")
        container.player.play([songA1, songA2], startingAt: 1, from: "Album A", collection: refA)
        container.player.insertNext([songB1])
        XCTAssertTrue(container.player.hasUserQueuedUpcoming)

        // Pause Album A, then tap Album A card -> should resume at track 2 instead of restarting at track 1.
        container.player.togglePlayback()
        XCTAssertFalse(container.player.isPlaying)

        let handler = PlayMediaIntentHandler(runtimeProvider: { runtime })
        let resumeCode = await handler.executePlayRequest(
            rawIdentifier: MediaSuggestionContainerID.localAlbum(albumID: songA1.albumID).rawValue
        )
        XCTAssertEqual(resumeCode, INPlayMediaIntentResponseCode.success)
        XCTAssertTrue(container.player.isPlaying)
        XCTAssertEqual(container.player.current.id, songA2.id)

        // Now tap Album B while hasUserQueuedUpcoming is still true -> must bypass pendingPlay popup and start Album B immediately.
        let switchCode = await handler.executePlayRequest(
            rawIdentifier: MediaSuggestionContainerID.localAlbum(albumID: songB1.albumID).rawValue
        )
        XCTAssertEqual(switchCode, INPlayMediaIntentResponseCode.success)
        XCTAssertNil(container.player.pendingPlay)
        XCTAssertTrue(container.player.isPlaying)
        XCTAssertEqual(container.player.current.id, songB1.id)

        // Unknown ID & unauthenticated online daily card return precise error codes.
        let unknownCode = await handler.executePlayRequest(rawIdentifier: "invalid-id")
        XCTAssertEqual(unknownCode, INPlayMediaIntentResponseCode.failureUnknownMediaType)

        let authRequiredCode = await handler.executePlayRequest(
            rawIdentifier: MediaSuggestionContainerID.dailyRecommended(ownerID: "777").rawValue
        )
        XCTAssertEqual(authRequiredCode, INPlayMediaIntentResponseCode.failureRequiringAppLaunch)
    }
}
