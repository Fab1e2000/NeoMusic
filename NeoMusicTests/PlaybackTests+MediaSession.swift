import XCTest
import FrontAMCore
import FrontAMPages
import FrontAMPlayer
import AVFoundation
import MediaPlayer
import UIKit
@testable import NeoMusic

extension PlaybackTests {
    func testSystemArtworkFollowsCurrentSongAndClearsMissingCover() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        }
        var covered = song("covered")
        covered.artworkData = try XCTUnwrap(image.pngData())
        var corrupt = song("corrupt-cover")
        corrupt.artworkData = Data("not an image".utf8)
        let model = NowPlayingModel(queue: [covered, song("no-cover"), corrupt], currentIndex: 0, isPlaying: false)
        let stateURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: stateURL)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: stateURL) }
        model.elapsed = 1
        for _ in 0..<50 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let first = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        XCTAssertEqual(first.bounds.size, CGSize(width: 12, height: 12))
        let shared = ArtworkRequestBox(first)
        let backgroundSize = await Task.detached { shared.artwork.image(at: CGSize(width: 12, height: 12))?.size }.value
        XCTAssertEqual(backgroundSize, CGSize(width: 12, height: 12))
        XCTAssertNotNil(first.image(at: CGSize(width: 12, height: 12)))
        model.elapsed = 2
        XCTAssertTrue(first === (MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork))
        model.select(1)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        model.select(2)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        model.select(0)
        for _ in 0..<50 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        await model.flushQueuePersistence()
    }

    func testImmersiveLockScreen3x4StaticArtworkPublishesAndClears() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let pngData = try XCTUnwrap(image.pngData())
        let session = PlaybackMediaSession(play: {}, pause: {}, next: {}, previous: {}, seek: { _ in })
        defer { session.shutdown() }

        // Let the test-host app finish its initial launch/restoration before asserting on the shared
        // MPNowPlayingInfoCenter singleton so startup queue restoration does not overwrite this test.
        try await Task.sleep(for: .milliseconds(350))

        let base = PlaybackMediaSession.Metadata(
            id: "immersive-track",
            title: "Track",
            artist: "Artist",
            album: "Album",
            artwork: pngData,
            immersiveLockScreenArtwork: true
        )
        session.update(base, elapsed: 1, duration: 120, playing: true)
        // Must attach 3:4 animated artwork synchronously on track change to prevent Lock Screen
        // from falling back to the traditional rounded-square placeholder card while loading.
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )
        for _ in 0..<100 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String,
            "immersive-track"
        )
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )

        var noCover = base
        noCover.id = "no-cover-track"
        noCover.artwork = nil
        session.update(noCover, elapsed: 0, duration: 120, playing: true)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork])

        session.update(base, elapsed: 1, duration: 120, playing: true)
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )

        var disabled = base
        disabled.immersiveLockScreenArtwork = false
        session.update(disabled, elapsed: 2, duration: 120, playing: true)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork])

        // Verify adjacent artwork preloading makes the next track's artwork + 3:4 immediately synchronous.
        let nextImage = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let nextPNG = try XCTUnwrap(nextImage.pngData())
        session.preloadAdjacentArtwork([.init(artwork: nextPNG, artworkURL: nil)], immersiveLockScreenArtwork: true)
        await session.waitForArtworkPreloadForTesting()
        let nextTrack = PlaybackMediaSession.Metadata(
            id: "preloaded-next",
            title: "Next",
            artist: "Artist",
            album: "Album",
            artwork: nextPNG,
            immersiveLockScreenArtwork: true
        )
        session.update(nextTrack, elapsed: 0, duration: 120, playing: true)
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )

        // Verify 3:4 renderer produces exact 1200x1600 aspect-filled center-cropped artwork.
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: format).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 25, height: 200))
            UIColor(red: 0.25, green: 0.65, blue: 0.55, alpha: 1).setFill()
            ctx.fill(CGRect(x: 25, y: 0, width: 150, height: 200))
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 175, y: 0, width: 25, height: 200))
        }
        let rendered = await PlaybackMediaSession.renderExtended3x4Artwork(from: sample)
        let extended = try XCTUnwrap(rendered)
        XCTAssertEqual(extended.size, CGSize(width: 1200, height: 1600))
        let cgExtended = try XCTUnwrap(extended.cgImage)
        XCTAssertEqual(cgExtended.width, 1200)
        XCTAssertEqual(cgExtended.height, 1600)
        var rgba = [UInt8](repeating: 0, count: 1200 * 1600 * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: 1200, height: 1600, bitsPerComponent: 8, bytesPerRow: 1200 * 4,
            space: colorSpace, bitmapInfo: bitmapInfo
        ))
        ctx.draw(cgExtended, in: CGRect(x: 0, y: 0, width: 1200, height: 1600))
        for y in [10, 800, 1590] {
            let off = (y * 1200 + 600) * 4
            XCTAssertGreaterThan(Int(rgba[off + 1]), 140, "Center-cropped 3:4 artwork should fill full height from top to bottom")
            XCTAssertLessThan(Int(rgba[off]), 100, "Center column should stay within the center teal region")
        }
    }

    func testNowPlayingPublishesQueueProgressPlaybackStateAndFavoriteCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstURL = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("first.wav"), seconds: 4)
        let secondURL = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("second.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        var favorites: Set<String> = ["first"]
        let model = NowPlayingModel(queue: [song("first"), song("second")], currentIndex: 0, isPlaying: false)
        model.configureFavorites(StubPlaybackFavoriteService(
            resolve: { song in favorites.contains(song.id) },
            toggle: { song in
                if favorites.contains(song.id) { favorites.remove(song.id) } else { favorites.insert(song.id) }
            }
        ))
        model.configurePlayback(resolveURL: { $0 == "first" ? firstURL : secondURL },
                                persistenceURL: root.appendingPathComponent("queue.json"))
        defer { model.shutdownPlayback() }

        let center = MPNowPlayingInfoCenter.default()
        let likeCommand = MPRemoteCommandCenter.shared().likeCommand
        XCTAssertTrue(likeCommand.isEnabled)
        XCTAssertTrue(likeCommand.isActive)

        model.togglePlayback()
        for _ in 0..<100 where !(model.isPlaying && center.playbackState == .playing) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(center.playbackState, .playing)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 0)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueCount] as? Int, 2)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Double, 1.0)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyMediaType] as? UInt, MPNowPlayingInfoMediaType.audio.rawValue)

        model.togglePlayback()
        XCTAssertEqual(center.playbackState, .paused)

        favorites.remove("first")
        model.refreshRemoteFavoriteState()
        XCTAssertFalse(likeCommand.isActive)

        model.select(1)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 1)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueCount] as? Int, 2)
        XCTAssertFalse(likeCommand.isActive)

        favorites.insert("second")
        model.refreshRemoteFavoriteState()
        XCTAssertTrue(likeCommand.isActive)

        model.shutdownPlayback()
        XCTAssertEqual(center.playbackState, .stopped)
        XCTAssertFalse(likeCommand.isEnabled)
        XCTAssertFalse(likeCommand.isActive)
        await model.flushQueuePersistence()
    }

    func testMediaSessionDeduplicatesUnchangedPublishesAndSetsContentIdentifier() {
        let session = PlaybackMediaSession(play: {}, pause: {}, next: {}, previous: {}, seek: { _ in })
        defer { session.shutdown() }
        let meta = PlaybackMediaSession.Metadata(
            id: "track-1", title: "Song A", artist: "Artist A", album: "Album A",
            queueIndex: 0, queueCount: 2
        )

        session.update(meta, elapsed: 10, duration: 180, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 1)
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String,
            "track-1"
        )

        // Same track, rate, and elapsed within drift tolerance must not republish.
        session.update(meta, elapsed: 10.1, duration: 180, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 1)

        // Significant elapsed jump (seek) must republish.
        session.update(meta, elapsed: 45, duration: 180, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 2)

        // Rate change (pause) must republish, and repeated paused calls at same position must not.
        session.update(meta, elapsed: 45, duration: 180, playbackRate: 0)
        XCTAssertEqual(session.publishCount, 3)
        session.update(meta, elapsed: 45.01, duration: 180, playbackRate: 0)
        XCTAssertEqual(session.publishCount, 3)

        // Track change must republish and update content identifier.
        let nextMeta = PlaybackMediaSession.Metadata(
            id: "track-2", title: "Song B", artist: "Artist B", album: "Album B",
            queueIndex: 1, queueCount: 2
        )
        session.update(nextMeta, elapsed: 0, duration: 200, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 4)
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String,
            "track-2"
        )
    }

    func testReconcileAvailabilitySkipsNowPlayingRepublishForUnrelatedQueueSong() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstURL = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("first.wav"), seconds: 6)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("first"), song("second")], currentIndex: 0, isPlaying: false)
        model.configurePlayback(resolveURL: { _ in firstURL }, persistenceURL: root.appendingPathComponent("queue.json"))
        defer { model.shutdownPlayback() }

        model.togglePlayback()
        for _ in 0..<100 where !(model.isPlaying && MPNowPlayingInfoCenter.default().playbackState == .playing) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let publishesBefore = model.mediaSessionPublishCountForTesting

        let updatedOther = LibrarySongItem(id: "second", title: "Updated Second", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        model.reconcileAvailability(songs: [song("first"), updatedOther])
        XCTAssertEqual(model.mediaSessionPublishCountForTesting, publishesBefore,
                       "Updating a non-current queue item must not republish MPNowPlayingInfoCenter")

        let updatedCurrent = LibrarySongItem(id: "first", title: "Updated First", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        model.reconcileAvailability(songs: [updatedCurrent, updatedOther])
        XCTAssertEqual(model.mediaSessionPublishCountForTesting, publishesBefore + 1,
                       "Updating the active track metadata must republish MPNowPlayingInfoCenter")
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Updated First")
        await model.flushQueuePersistence()
    }
}

private final class ArtworkRequestBox: @unchecked Sendable {
    let artwork: MPMediaItemArtwork
    init(_ artwork: MPMediaItemArtwork) { self.artwork = artwork }
}
