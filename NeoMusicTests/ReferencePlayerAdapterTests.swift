import XCTest
import UIKit
import SwiftUI
import Nuke
import AVFoundation
@testable import NeoMusic
@testable import FrontAMPlayer
@testable import FrontAMPopup

@MainActor final class NowPlayingProgressScrubTests: XCTestCase {
    func testNativeProgressUpdatesDoNotSeekAndControlEditsUseTheSamePlayer() async throws {
        let song = PlayerTrack(id: "native-progress", title: "Song", artists: "Artist", albumTitle: "Album", coverURL: nil, duration: 300)
        let owner = PlayerTestFixtures.owner(tracks: [song])
        owner.elapsed = 10
        let player = PlayerState(model: owner)
        let content = NowPlayingProgressControl(song: song)
            .frame(width: 338, height: 70)
            .environment(player).environment(PlayerTestFixtures.actions())
        let window = UIWindow(windowScene: try await applicationWindowScene())
        window.rootViewController = UIHostingController(rootView: content)
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(100))
        func slider(in view: UIView) -> NowPlayingScrubbingSlider? {
            if let slider = view as? NowPlayingScrubbingSlider, slider.accessibilityLabel == "播放进度" { return slider }
            return view.subviews.lazy.compactMap { slider(in: $0) }.first
        }
        let control = try XCTUnwrap(slider(in: window))
        control.value = 90
        XCTAssertEqual(player.progress, 10)
        control.sendActions(for: .touchDown)
        control.sendActions(for: .valueChanged)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(player.progress, 90)
        owner.elapsed = 42
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(control.value, 42)
        control.value = 85
        control.sendActions(for: .valueChanged)
        XCTAssertEqual(player.progress, 85, "Accessibility control edits also use UIKit's valueChanged event")
    }

    func testPlaybackTicksDoNotRebuildAudioQualityControl() async throws {
        let songs = (0..<2_000).map { id in
            LibrarySongItem(id: "song:\(id)", title: "Song", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 0, artwork: .missing, duration: 300)
        }
        let model = NowPlayingModel(queue: songs, currentIndex: 0, isPlaying: true)
        let player = PlayerState(model: model)
        var qualityReads = 0
        let actions = PlayerActions(isFavorite: { _ in false }, toggleFavorite: { _ in },
            addToPlaylist: { _ in }, openAlbum: { _ in }, openArtist: { _ in },
            audioQuality: { _ in qualityReads += 1; return PlayerAudioQuality(title: "Lossless", kind: .lossless) })
        let window = UIWindow(windowScene: try await applicationWindowScene())
        window.rootViewController = UIHostingController(rootView:
            NowPlayingProgressControl(song: try XCTUnwrap(player.currentTrack))
                .frame(width: 390, height: 70)
                .environment(player).environment(actions))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(150))
        let initialReads = qualityReads
        XCTAssertGreaterThan(initialReads, 0)
        for tick in 1...10 {
            model.elapsed = Double(tick) * 0.2
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(qualityReads, initialReads, "Playback time must stay inside the slider and time readout")
        XCTAssertEqual(player.progress, 2)
    }

    func testCoveredSongStopsSpectrumAndResumesWhenRevealed() async throws {
        let song = LibrarySongItem(id: "song", title: "Song", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: true)
        func content(_ visible: Bool) -> some View {
            AlbumSongPosition(song: song)
                .environment(\.songRowPlayback, model)
                .environment(\.songPlaybackIndicatorsActive, visible)
                .environment(\.scenePhase, .active)
        }
        func indicator(in view: UIView) -> SpectrumBarsView? {
            if let result = view as? SpectrumBarsView { return result }
            return view.subviews.lazy.compactMap { indicator(in: $0) }.first
        }
        let window = UIWindow(windowScene: try await applicationWindowScene())
        let host = UIHostingController(rootView: content(true))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try XCTUnwrap(indicator(in: host.view)).hasActiveDisplayLink)
        host.rootView = content(false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(try XCTUnwrap(indicator(in: host.view)).hasActiveDisplayLink)
        XCTAssertTrue(model.isPlaying)
        host.rootView = content(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try XCTUnwrap(indicator(in: host.view)).hasActiveDisplayLink)
    }

    func testScrubSeeksOnlyWhileTheFingerIsDown() {
        let scrub = NowPlayingProgressScrub()
        var sought: [Double] = []
        scrub.propose(90) { sought.append($0) }
        scrub.propose(.nan) { sought.append($0) }
        scrub.setEditing(true)
        scrub.propose(64) { sought.append($0) }
        scrub.setEditing(false)
        scrub.propose(96) { sought.append($0) }
        XCTAssertEqual(sought, [64])
    }

    func testPressVisualFeedbackSynchronizesTrackAndTimeLabelsWithoutRebuildingQualityControl() async throws {
        let song = PlayerTrack(id: "press-feedback", title: "Song", artists: "Artist", albumTitle: "Album", coverURL: nil, duration: 291)
        let owner = PlayerTestFixtures.owner(tracks: [song])
        owner.elapsed = 13
        let player = PlayerState(model: owner)
        var qualityReads = 0
        let actions = PlayerActions(
            isFavorite: { _ in false },
            toggleFavorite: { _ in },
            addToPlaylist: { _ in },
            openAlbum: { _ in },
            openArtist: { _ in },
            audioQuality: { _ in
                qualityReads += 1
                return PlayerAudioQuality(title: "无损", kind: .lossless)
            }
        )
        let window = UIWindow(windowScene: try await applicationWindowScene())
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.backgroundColor = .black
        let host = UIHostingController(
            rootView: ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()
                NowPlayingProgressControl(song: song)
                    .padding(.horizontal, 32)
                    .padding(.top, 545)
            }
            .ignoresSafeArea()
            .frame(width: 402, height: 874)
            .environment(player)
            .environment(actions)
        )
        host.view.backgroundColor = .black
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(150))

        func findSlider(in view: UIView) -> NowPlayingScrubbingSlider? {
            if let slider = view as? NowPlayingScrubbingSlider { return slider }
            return view.subviews.lazy.compactMap { findSlider(in: $0) }.first
        }

        let slider = try XCTUnwrap(findSlider(in: window))
        slider.layoutIfNeeded()
        XCTAssertEqual(slider.backgroundColor, .clear)

        let initialQualityReads = qualityReads
        XCTAssertFalse(slider.isTrackHighlighted)

        slider.setTrackHighlightedForTesting(true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(slider.isTrackHighlighted)
        XCTAssertEqual(qualityReads, initialQualityReads)

        slider.setTrackHighlightedForTesting(false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(slider.isTrackHighlighted)
        XCTAssertEqual(qualityReads, initialQualityReads)
    }
}

@MainActor final class LyricsControlSurfaceHitShieldTests: XCTestCase {
    func testMissedButtonTapDoesNotReachTheLyricBehindTheControls() async throws {
        try await assertProbe(shielded: false, besideHitsLyric: true)
        try await assertProbe(shielded: true, besideHitsLyric: false)
    }

    private func assertProbe(shielded: Bool, besideHitsLyric: Bool) async throws {
        let scene = try await applicationWindowScene()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
        let host = UIHostingController(rootView: LyricsControlHitProbe(shielded: shielded))
        host.view.frame = window.bounds
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        defer { window.isHidden = true }

        let lyric = try XCTUnwrap(view(identifier: "lyric", in: window))
        let page = try XCTUnwrap(view(identifier: "page", in: window))
        let pageFrame = page.convert(page.bounds, to: window)
        let lyricFrame = lyric.convert(lyric.bounds, to: window)
        let onButton = CGPoint(x: pageFrame.midX, y: min(pageFrame.maxY, window.bounds.maxY) - 4)
        let beside = CGPoint(x: lyricFrame.minX + 12, y: pageFrame.minY - 16)
        let besideHit = window.hitTest(beside, with: nil)
        XCTAssertTrue(window.bounds.contains(beside))
        XCTAssertTrue(window.bounds.contains(onButton))
        XCTAssertGreaterThan(pageFrame.width, 30)
        XCTAssertFalse(pageFrame.contains(beside))
        XCTAssertEqual(isDescendant(besideHit, of: lyric), besideHitsLyric,
                       "shielded=\(shielded) beside=\(String(describing: besideHit)) page=\(pageFrame) lyric=\(lyricFrame)")
        XCTAssertTrue(isDescendant(window.hitTest(onButton, with: nil), of: page))
    }

    private func view(identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for child in root.subviews {
            if let found = view(identifier: identifier, in: child) { return found }
        }
        return nil
    }

    private func isDescendant(_ view: UIView?, of ancestor: UIView) -> Bool {
        var current = view
        while let candidate = current {
            if candidate === ancestor { return true }
            current = candidate.superview
        }
        return false
    }
}

private struct LyricsControlHitProbe: View {
    var shielded: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            HitTarget(identifier: "lyric")
                .frame(width: 300, height: 400)
            HitTarget(identifier: "page")
                .frame(width: 44, height: 44)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .frame(height: 120)
                .modifier(LyricsControlSurfaceHitShield(isActive: shielded))
        }
        .frame(width: 300, height: 400)
    }
}

private struct HitTarget: UIViewRepresentable {
    var identifier: String

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.accessibilityIdentifier = identifier
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        view.accessibilityIdentifier = identifier
    }
}

@MainActor final class ReferencePlayerAdapterTests: XCTestCase {
    func testHistoryArtworkBatchLooksUpEachEventOnceAndSkipsForeignOwner() {
        let history = NowPlayingHistory()
        let song = LibrarySongItem(id: "netease:42:1", title: "Artist", artist: "Artist", album: "",
                                   albumArtist: "", trackNumber: 0, artwork: .missing)
        let count = 10_000
        for index in 0..<count {
            history.record(song, generation: UInt64(index), entry: UUID(), owner: "42")
        }
        var lookups = 0
        let missing = Dictionary(uniqueKeysWithValues: (0..<100).map { ("other-\($0)", song) })
        XCTAssertFalse(history.updateArtwork(hasResolvedIdentity: true, owner: "42") { id in
            lookups += 1
            return missing[id].map { ($0, false) }
        })
        XCTAssertEqual(lookups, count)
        var replacement = song
        replacement.artworkURL = URL(fileURLWithPath: "/new-cover")
        XCTAssertFalse(history.updateArtwork(hasResolvedIdentity: true, owner: "43") { _ in (replacement, false) })
        XCTAssertTrue(history.updateArtwork(hasResolvedIdentity: true, owner: "42") { _ in (replacement, false) })
        XCTAssertEqual(history.visible(owner: "42", generation: UInt64(count), entry: nil).first?.song.artworkURL, replacement.artworkURL)
    }

    func testHistoricalEnqueueUsesVisibleEventAfterQueueReplacement() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("song.wav"), seconds: 10)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let owner = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { owner.shutdownPlayback() }
        owner.configurePlayback(resolveURL: { _ in audio }, persistenceURL: directory.appendingPathComponent("queue.json"))
        owner.restoreOnlineIdentity(ownerID: "42")
        func song(_ id: String) -> LibrarySongItem {
            .init(id: id, title: id, artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        }
        let old = song("netease:42:8")
        owner.play([old], from: "old", shuffled: false)
        let deadline = ContinuousClock.now + .seconds(5)
        while !engine.isPlaybackConfirmed, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(engine.isPlaybackConfirmed)
        owner.play([song("local"), song("tail")], from: "new", shuffled: false)
        let player = PlayerState(model: owner)
        let rows = player.playbackHistory
        let event = try XCTUnwrap(rows.first(where: { $0.song.id == old.id }))
        var updated = old
        updated.artworkURL = directory.appendingPathComponent("history-cover.png")
        owner.updateArtwork([old.id: updated])
        let refreshedRows = player.playbackHistory
        rows.withUnsafeBufferPointer { before in
            refreshedRows.withUnsafeBufferPointer { after in
                XCTAssertEqual(before.baseAddress, after.baseAddress, "Artwork retains the same projected history array")
            }
        }
        XCTAssertEqual(event.song.coverURL, updated.artworkURL)
        XCTAssertTrue(player.enqueueHistoryEvent(event.id, next: true))
        XCTAssertTrue(player.enqueueHistoryEvent(event.id, next: false))
        XCTAssertEqual(owner.queue.map(\.id), ["local", old.id, "tail", old.id])
        owner.invalidateOnlinePlayback(ownerID: nil)
        let afterLogout = owner.entryIDs
        XCTAssertFalse(player.enqueueHistoryEvent(event.id, next: true))
        XCTAssertEqual(owner.entryIDs, afterLogout)
        await owner.flushQueuePersistence()
    }

    private func track(_ id: String) -> PlayerTrack {
        PlayerTrack(id: id, title: id, artists: "Artist", albumTitle: "Album", coverURL: nil, duration: 210)
    }
    func testLocalFormatLabelsPreserveFormatWithoutInventingQuality() {
        for ext in ["mp3", "wav", "flac", "aac", "alac", "aiff", "m4a"] {
            let value = PlayerAudioQuality.localFile(URL(fileURLWithPath: "/music/track.\(ext.uppercased())"))
            XCTAssertEqual(value?.title, ext.uppercased())
            XCTAssertEqual(value?.isLocalFormat, true)
            XCTAssertEqual(value?.kind, .localFile)
        }
        XCTAssertEqual(PlayerAudioQuality.localFile(URL(fileURLWithPath: "/music/track.aif"))?.title, "AIFF")
        XCTAssertNil(PlayerAudioQuality.localFile(URL(fileURLWithPath: "/music/track.txt")))
    }

    func testAudioQualityLookupUsesCurrentTrackAndInjectedSettingsAction() {
        var resourceTrackID = "a"
        var resolvedQuality = PlayerAudioQuality(title: "无损", detail: "24 位 / 48 kHz", kind: .lossless)
        var settingsRequests = 0
        let actions = PlayerActions(isFavorite: { _ in false }, toggleFavorite: { _ in },
            addToPlaylist: { _ in }, openAlbum: { _ in }, openArtist: { _ in },
            audioQuality: { $0 == resourceTrackID ? resolvedQuality : nil },
            openAudioQualitySettings: { settingsRequests += 1 })
        XCTAssertEqual(actions.audioQuality(for: track("a")), resolvedQuality)
        XCTAssertNil(actions.audioQuality(for: track("b")))
        resourceTrackID = "b"
        resolvedQuality = PlayerAudioQuality(title: "高品质", kind: .high)
        XCTAssertNil(actions.audioQuality(for: track("a")))
        XCTAssertEqual(actions.audioQuality(for: track("b")), resolvedQuality)
        XCTAssertTrue(actions.canOpenAudioQualitySettings)
        actions.openAudioQualitySettings()
        XCTAssertEqual(settingsRequests, 1)
    }

    func testExistingPlayerActionsDoNotInventQualityOrSettingsCapability() {
        let actions = PlayerTestFixtures.actions()
        XCTAssertNil(actions.audioQuality(for: track("a")))
        XCTAssertFalse(actions.canOpenAudioQualitySettings)
    }

    func testFiniteForwardAdapterUsesOwnerCapabilityAndAcceptsConsecutiveActions() {
        let owner = PlayerTestFixtures.owner(tracks: [track("a"), track("b"), track("a")])
        let player = PlayerState(model: owner)
        owner.repeatMode = .off
        player.next()
        XCTAssertEqual(owner.currentIndex, 1)
        player.next()
        XCTAssertEqual(owner.currentIndex, 2)
        XCTAssertFalse(player.canPlayNext)
        player.next()
        XCTAssertEqual(owner.currentIndex, 2)
        owner.repeatMode = .all
        XCTAssertTrue(player.canPlayNext)
        player.next()
        XCTAssertEqual(owner.currentIndex, 0)
        XCTAssertFalse(owner.isPlaying)
    }

    func testContinuingForwardAdapterRequestsNextBatchAndDoesNotWrapProjection() {
        let owner = PlayerTestFixtures.owner(tracks: [track("a"), track("b")])
        let player = PlayerState(model: owner)
        owner.play(owner.queue, startingAt: 1, from: "Radio",
                   continuation: PlaybackQueueContinuation(ownerID: "42"))
        var advanceRequests = 0
        owner.replenishQueue = { _, advance, _ in if advance { advanceRequests += 1 } }
        XCTAssertTrue(player.canPlayNext)
        XCTAssertNil(player.nextInOrder)
        XCTAssertTrue(player.upcomingQueueEntries.isEmpty)
        let continuingVersion = player.upcomingQueueVersion
        player.next()
        player.next()
        XCTAssertEqual(advanceRequests, 2)
        XCTAssertEqual(owner.currentIndex, 1)
        owner.repeatMode = .off
        XCTAssertTrue(player.canPlayNext)
        player.next()
        XCTAssertEqual(advanceRequests, 3)

        owner.repeatMode = .all
        owner.invalidateOnlinePlayback(ownerID: nil)
        XCTAssertNotEqual(player.upcomingQueueVersion, continuingVersion)
        XCTAssertEqual(player.nextInOrder?.index, 0)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.queueIndex), [0])
    }

    func testLyricsContentHidesPayloadDuringTrackMismatchAndLoading() async {
        let model = NowPlayingLyricsModel()
        await model.load(trackID: "old") { LyricsDocument.parse("[00:01]old").playerLyrics }
        let content = NowPlayingLyricsContent(availability: model.availability(for: "new"),
                                             lyrics: model.lyrics, error: .init(read: "Old track error", failedImport: nil))
        XCTAssertNil(content.lyrics)
        XCTAssertNil(content.error)
        let loaded = NowPlayingLyricsContent(availability: model.availability(for: "old"),
                                            lyrics: model.lyrics, error: model.error)
        XCTAssertEqual(loaded.lyrics?.lines.first?.text, "old")
    }

    func testLyricsContentDistinguishesEmptyResultsFromReadFailures() async {
        let model = NowPlayingLyricsModel()
        await model.load(trackID: "empty") { LyricsDocument.parse("").playerLyrics }
        let emptyAvailability = model.availability(for: "empty")
        XCTAssertEqual(emptyAvailability, .empty)
        let empty = NowPlayingLyricsContent(availability: emptyAvailability, lyrics: model.lyrics, error: model.error)
        XCTAssertNil(empty.lyrics)
        XCTAssertNil(empty.error)
        await model.load(trackID: "credits-only") { LyricsDocument.parse("[00:00]作曲：示例").playerLyrics }
        XCTAssertEqual(model.availability(for: "credits-only"), .empty)
        await model.load(trackID: "failed") { throw URLError(.notConnectedToInternet) }
        let failedAvailability = model.availability(for: "failed")
        XCTAssertEqual(failedAvailability, .failed)
        let failed = NowPlayingLyricsContent(availability: failedAvailability, lyrics: model.lyrics, error: model.error)
        XCTAssertNil(failed.lyrics)
        XCTAssertNotNil(failed.error)
    }

    func testCancelledLyricsResultDoesNotPublishPayloadOrError() async {
        let model = NowPlayingLyricsModel()
        var continuation: CheckedContinuation<PlayerLyrics, Never>?
        let loading = Task {
            await model.load(trackID: "cancelled") {
                await withCheckedContinuation { continuation = $0 }
            }
        }
        while continuation == nil { await Task.yield() }
        loading.cancel()
        continuation?.resume(returning: LyricsDocument.parse("[00:01]cancelled").playerLyrics)
        await loading.value
        XCTAssertNil(model.lyrics)
        XCTAssertNil(model.error)
    }

    func testAudioOutputUsesPortNamesWithoutAssumingBluetoothDeviceModel() {
        for port in [AVAudioSession.Port.bluetoothA2DP, .bluetoothLE, .bluetoothHFP] {
            let output = ReferenceAudioOutput(outputs: [(port, "Living Room Speaker")])
            XCTAssertEqual(output.name, "Living Room Speaker")
            XCTAssertFalse(output.isAirPlay)
        }
        let airPlay = ReferenceAudioOutput(outputs: [(.airPlay, "Kitchen"), (.airPlay, "Bedroom")])
        XCTAssertEqual(airPlay.name, "Kitchen，Bedroom")
        XCTAssertTrue(airPlay.isAirPlay)
        XCTAssertEqual(ReferenceAudioOutput(outputs: []).name, "")
    }

    func testDuplicateQueueOccurrencesSelectAndEnqueueIndependently() {
        let a = track("a"), b = track("b")
        let owner = PlayerTestFixtures.owner(tracks: [a, b, a])
        let player = PlayerState(model: owner)
        player.skip(toQueueIndex: 2)
        XCTAssertEqual(player.currentQueueIndex, 2)
        XCTAssertEqual(player.upcoming.map(\.index), [0, 1])
        player.enqueue(b, next: true)
        XCTAssertEqual(player.upcoming.first?.index, 3)
        XCTAssertEqual(player.upcoming.first?.track.id, "b")
        player.enqueue(a, next: false)
        XCTAssertEqual(player.upcoming.map(\.track.id), ["b", "a", "a", "b"])
        player.playFromQueue(at: 3)
        XCTAssertEqual(player.currentTrack?.id, "b")
        XCTAssertEqual(player.progress, 0)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(owner.currentIndex, 3)
        XCTAssertTrue(owner.isPlaying)
    }

    func testTrackTransitionKeyChangesOnReturnToSameTrackAndStaysStableOnPause() {
        let a = track("a"), b = track("b")
        let owner = PlayerTestFixtures.owner(tracks: [a, b])
        let player = PlayerState(model: owner)
        let initialKey = player.currentTrackTransitionKey
        let initialGeneration = player.playbackGeneration

        player.togglePlayback()
        player.togglePlayback()
        owner.reconcileAvailability(songs: owner.queue)
        XCTAssertEqual(player.playbackGeneration, initialGeneration)
        XCTAssertEqual(player.currentTrackTransitionKey, initialKey)

        player.skip(toQueueIndex: 1)
        let keyB = player.currentTrackTransitionKey
        XCTAssertNotEqual(keyB, initialKey)
        player.skip(toQueueIndex: 0)
        let returnedKeyA = player.currentTrackTransitionKey
        XCTAssertNotEqual(returnedKeyA, initialKey)
        XCTAssertNotEqual(returnedKeyA, keyB)
    }
    func testUpcomingReorderPreservesCurrentSongAndPosition() {
        let player = PlayerTestFixtures.state(tracks: [track("a"), track("b"), track("c"), track("d")])
        player.skip(toQueueIndex: 1)
        player.seek(to: 24)
        player.moveUpcomingQueueItems(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(player.currentQueueIndex, 1)
        XCTAssertEqual(player.currentTrack?.id, "b")
        XCTAssertEqual(player.progress, 24)
        XCTAssertEqual(player.upcoming.map(\.track.id), ["a", "c", "d"])
    }
    func testLongQueueProjectionReusesStorageAcrossPlaybackProgress() {
        let owner = PlayerTestFixtures.owner(tracks: (0..<2_000).map { track("song-\($0)") })
        let player = PlayerState(model: owner)
        let initial = player.upcomingQueueEntries
        let version = player.upcomingQueueVersion
        XCTAssertEqual(initial.count, 20)
        XCTAssertEqual(initial.first?.queueIndex, 1)
        XCTAssertEqual(initial.last?.queueIndex, 20)
        XCTAssertEqual(owner.queue.count, 2_000)

        for second in 1...5 {
            player.seek(to: Double(second))
            let current = player.upcomingQueueEntries
            XCTAssertEqual(player.upcomingQueueVersion, version)
            initial.withUnsafeBufferPointer { originalBuffer in
                current.withUnsafeBufferPointer { currentBuffer in
                    XCTAssertEqual(originalBuffer.baseAddress, currentBuffer.baseAddress,
                                   "Playback progress must reuse the visible queue's presentation storage")
                }
            }
        }
    }
    func testQueueDisplayLimitAdvancesRefillsAndWrapsWithoutTruncatingPlayback() {
        for count in [0, 1, 20, 21, 22, 2_000] {
            let owner = PlayerTestFixtures.owner(tracks: (0..<count).map { track("song-\($0)") })
            let player = PlayerState(model: owner)
            let originalIDs = owner.entryIDs
            for mode in [NowPlayingModel.RepeatMode.off, .one, .all] {
                owner.repeatMode = mode
                for index in Set([0, max(0, count - 3), max(0, count - 1)]) {
                    player.skip(toQueueIndex: index)
                    let expectedOrder = (0..<count).filter { $0 > index }
                        + (mode == .all ? Array(0..<index) : [])
                    let expectedIndices = Array(expectedOrder.prefix(20))
                    let entries = player.upcomingQueueEntries
                    XCTAssertEqual(entries.map(\.queueIndex), expectedIndices)
                    XCTAssertEqual(entries.map(\.id), expectedIndices.map { originalIDs[$0] })
                    XCTAssertEqual(owner.entryIDs, originalIDs)
                }
            }
        }

        let owner = PlayerTestFixtures.owner(tracks: (0..<30).map { track("song-\($0)") })
        let player = PlayerState(model: owner)
        owner.repeatMode = .off
        player.next()
        XCTAssertEqual(player.currentQueueIndex, 1)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), (2...21).map { "song-\($0)" })
        player.removeFromQueue(at: 2)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), (3...22).map { "song-\($0)" })
        XCTAssertEqual(owner.queue.count, 29)
        player.skip(toQueueIndex: 28)
        XCTAssertEqual(player.currentTrack?.id, "song-29", "Hidden songs remain available for playback")
        XCTAssertTrue(player.upcomingQueueEntries.isEmpty)
    }
    func testLongQueueReorderPublishesOnceAndPreservesDuplicateOccurrences() {
        let owner = PlayerTestFixtures.owner(tracks: (0..<2_000).map { track("song-\($0 % 5)") })
        let player = PlayerState(model: owner)
        player.skip(toQueueIndex: 1_990)
        let current = owner.entryIDs[owner.currentIndex]
        let original = player.upcomingQueueEntries
        let songsByEntry = Dictionary(uniqueKeysWithValues: original.map { ($0.id, $0.song) })
        var expected = original.map(\.id)
        expected.insert(expected.remove(at: 19), at: 0)
        var expectedQueue = owner.entryIDs
        for (slot, entry) in zip(original.map(\.queueIndex), expected) { expectedQueue[slot] = entry }
        let revision = owner.queueRevision

        player.moveUpcomingQueueItems(fromOffsets: IndexSet(integer: 19), toOffset: 0)

        XCTAssertEqual(owner.queueRevision, revision + 1, "A native reorder publishes one completed queue")
        XCTAssertEqual(player.upcomingQueueEntries.map(\.id), expected)
        XCTAssertEqual(owner.entryIDs[owner.currentIndex], current)
        XCTAssertEqual(owner.currentIndex, 1_990)
        XCTAssertEqual(owner.entryIDs, expectedQueue, "Reordering visible songs preserves every hidden occurrence")
        XCTAssertEqual(Set(player.upcomingQueueEntries.map(\.id)).count, 20)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song), expected.map { songsByEntry[$0]! })

        player.moveUpcomingQueueItems(fromOffsets: IndexSet(integer: 0), toOffset: 20)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.id), original.map(\.id))
    }
    func testQueueProjectionRefreshesForSelectionReorderAndArtwork() {
        let owner = PlayerTestFixtures.owner(tracks: [track("a"), track("b"), track("c"), track("d")])
        let player = PlayerState(model: owner)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), ["b", "c", "d"])
        player.skip(toQueueIndex: 1)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), ["c", "d", "a"])
        owner.repeatMode = .off
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), ["c", "d"])
        owner.repeatMode = .all
        player.moveUpcomingQueueItems(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), ["a", "c", "d"])
        XCTAssertEqual(player.upcomingQueueEntries.map(\.queueIndex), [2, 3, 0])

        let visible = player.upcomingQueueEntries
        let version = player.upcomingQueueVersion
        var ready = owner.queue[3]
        let file = URL(fileURLWithPath: "/tmp/queue-cover.image")
        ready.artwork = .file(file)
        ready.artworkURL = file
        owner.updateArtwork([ready.id: ready])
        XCTAssertEqual(player.upcomingQueueVersion, version)
        XCTAssertEqual(visible.first { $0.song.id == "c" }?.song.coverURL, file)

        player.enqueue(track("b"), next: true)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), ["b", "a", "c", "d"])
        player.removeFromQueue(at: 2)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.song.id), ["a", "c", "d"])
    }
    func testFavoriteAndNativeMenuGrouping() {
        var favorites: Set<String> = []
        var openedArtistID: String?
        var notes: [String] = []
        let actions = PlayerActions(isFavorite: { favorites.contains($0) },
            toggleFavorite: { if favorites.contains($0) { favorites.remove($0) } else { favorites.insert($0) } },
            addToPlaylist: { _ in }, openAlbum: { _ in }, openArtist: { openedArtistID = $0 },
            notify: { notes.append(LibraryToast($0).title) })
        let song = track("a")
        actions.toggleFavorite(song)
        XCTAssertTrue(actions.isFavorite(song))
        XCTAssertTrue(favorites.contains(song.id))
        actions.toggleFavorite(song)
        XCTAssertFalse(actions.isFavorite(song))
        XCTAssertFalse(favorites.contains(song.id))
        XCTAssertEqual(notes, [LibraryToast.favorited.title, LibraryToast.unfavorited.title])
        let configuration = SongMenuConfiguration(
            primary: [.init(id: "favorite", title: "喜欢", systemImage: "star.fill") {}],
            secondary: [.init(id: "album", title: "查看专辑", systemImage: "music.note.square.stack") {}],
            artistTitle: "查看艺人", artists: [.init(id: "artist", title: "Artist", systemImage: "music.microphone") {}],
            extras: [.init(id: "lyrics", title: "导入本地歌词", systemImage: "square.and.arrow.down") {}])
        let groups = configuration.nativeItems.compactMap { $0 as? UIMenu }
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].children.map(\.title), ["喜欢"])
        XCTAssertEqual(groups[1].children.map(\.title), ["查看专辑", "查看艺人"])
        XCTAssertEqual(groups[2].children.map(\.title), ["导入本地歌词"])
        actions.openArtist("Artist", track: song)
        XCTAssertEqual(openedArtistID, song.id)
    }
    func testArtistButtonMenuShowsAvailableDestinationsWithSubtitles() {
        let actions = PlayerTestFixtures.actions()
        let controller = PlayerArtistMenuController()
        let song = track("a")
        controller.bind(track: song, actions: actions)
        let items = controller.menu()?.children.compactMap { $0 as? UIAction }
        XCTAssertEqual(items?.map(\.title), ["前往专辑", "前往艺人"])
        XCTAssertEqual(items?.compactMap(\.subtitle), ["Album", "Artist"])

        let updated = PlayerTrack(id: "a", title: "a", artists: "New Artist", albumTitle: "", coverURL: nil, duration: 210)
        XCTAssertTrue(controller.bind(track: updated, actions: actions))
        XCTAssertEqual(controller.menu()?.children.map(\.title), ["前往艺人"])
        XCTAssertEqual(controller.menu()?.children.first?.subtitle, "New Artist")
    }

    func testArtistMenusMeetMinimumHitRegionAtDefaultAndAccessibilitySizes() async throws {
        let scene = try await applicationWindowScene()
        let song = track("artist-hit-region")
        let player = PlayerTestFixtures.state(tracks: [song])
        let actions = PlayerTestFixtures.actions()
        let sizes: [(DynamicTypeSize, UIContentSizeCategory)] = [
            (.large, .large),
            (.accessibility5, .accessibilityExtraExtraExtraLarge)
        ]

        for (size, category) in sizes {
            for surface in ArtistHitRegionSurface.allCases {
                let context = "\(surface.rawValue), \(category.rawValue)"
                let laidOut = expectation(description: "Artist control laid out: \(context)")
                var reportedLayout = false
                let content = ArtistHitRegionContent(song: song, surface: surface)
                    .environment(player)
                    .environment(actions)
                    .environment(\.playerVisualsActive, false)
                    .dynamicTypeSize(size)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { measured in
                        guard !reportedLayout, measured.width > 0, measured.height > 0 else { return }
                        reportedLayout = true
                        laidOut.fulfill()
                    }
                let host = UIHostingController(rootView: content)
                host.traitOverrides.preferredContentSizeCategory = category
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
                window.rootViewController = host
                window.isHidden = false
                defer { window.isHidden = true }
                host.view.layoutIfNeeded()
                await fulfillment(of: [laidOut], timeout: 2)
                host.view.layoutIfNeeded()

                let button = try XCTUnwrap(artistMenuButtons(in: host.view).first {
                    $0.accessibilityLabel == song.artists && $0.showsMenuAsPrimaryAction
                }, context)
                let hierarchy = artistHitHierarchy(button, in: window)
                let measurement = XCTAttachment(string: "\(context)\n\(hierarchy)")
                measurement.name = "Artist hit region: \(context)"
                measurement.lifetime = .keepAlways
                add(measurement)

                XCTAssertGreaterThanOrEqual(button.bounds.width, 28, "\(context)\n\(hierarchy)")
                XCTAssertGreaterThanOrEqual(button.bounds.height, 28, "\(context)\n\(hierarchy)")
                let bounds = button.bounds
                let points = [
                    CGPoint(x: bounds.midX, y: bounds.midY),
                    CGPoint(x: bounds.midX, y: bounds.minY + 0.5),
                    CGPoint(x: bounds.midX, y: bounds.maxY - 0.5),
                    CGPoint(x: bounds.minX + 0.5, y: bounds.midY),
                    CGPoint(x: bounds.maxX - 0.5, y: bounds.midY)
                ]
                for point in points {
                    let windowPoint = button.convert(point, to: window)
                    let hit = window.hitTest(windowPoint, with: nil)
                    XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true,
                                  "\(context), point=\(windowPoint), hit=\(String(describing: hit))\n\(hierarchy)")
                }
            }
        }
    }

    private func artistMenuButtons(in view: UIView) -> [UIButton] {
        let matches = (view as? UIButton).map { [$0] } ?? []
        return matches + view.subviews.flatMap { artistMenuButtons(in: $0) }
    }

    private func artistHitHierarchy(_ button: UIButton, in window: UIWindow) -> String {
        var lines: [String] = []
        var ancestor: UIView? = button
        while let view = ancestor {
            lines.append("\(type(of: view)): frame=\(view.frame), bounds=\(view.bounds), window=\(view.convert(view.bounds, to: window)), clips=\(view.clipsToBounds), hidden=\(view.isHidden), alpha=\(view.alpha)")
            ancestor = view.superview
        }
        return lines.joined(separator: "\n")
    }

    func testImportedLyricsLateResponseDoesNotReplaceNewSong() async {
        let model = NowPlayingLyricsModel()
        var continuation: CheckedContinuation<PlayerLyrics, Never>?
        let old = Task {
            await model.load(trackID: "old") { await withCheckedContinuation { continuation = $0 } }
        }
        while continuation == nil { await Task.yield() }
        await model.load(trackID: "new") { LyricsDocument.parse("[00:01]new").playerLyrics }
        continuation?.resume(returning: LyricsDocument.parse("[00:01]old").playerLyrics)
        await old.value
        XCTAssertEqual(model.lyrics?.lines.first?.text, "new")
        XCTAssertEqual(model.availability(for: "new"), .available)
        XCTAssertEqual(model.availability(for: "old"), .loading)
    }

    func testLyricsAdapterUsesStoreAndDoesNotInventMissingLyrics() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("imports")
        let audio = root.appendingPathComponent("song.wav")
        let reader = ReferenceLyricsReader(storageDirectory: store, root: root,
            resolveAudioURL: { $0 == "song" ? audio : nil })
        let missing = try await reader.load(trackID: "missing")
        XCTAssertTrue(missing.isEmpty)
        let input = root.appendingPathComponent("lyrics.lrc")
        try Data("[00:01]Imported line".utf8).write(to: input)
        try await reader.importFile(input, trackID: "song")
        let reopened = ReferenceLyricsReader(storageDirectory: store, root: root,
            resolveAudioURL: { $0 == "song" ? audio : nil })
        let saved = try await reopened.load(trackID: "song")
        XCTAssertEqual(saved.lines.first?.text, "Imported line")
    }
}

private enum ArtistHitRegionSurface: String, CaseIterable {
    case songHeader
    case artwork
}

private struct ArtistHitRegionContent: View {
    let song: PlayerTrack
    let surface: ArtistHitRegionSurface
    @Namespace private var artworkNamespace

    var body: some View {
        Group {
            switch surface {
            case .songHeader:
                NowPlayingSongHeader(song: song, artworkNamespace: artworkNamespace,
                                     usesReferenceLayout: true, usesArtworkTransition: false, showsArtwork: false)
            case .artwork:
                NowPlayingArtworkPage(song: song, artworkNamespace: artworkNamespace,
                                      usesArtworkTransition: false, showsArtwork: false)
                    .frame(height: 650)
            }
        }
        .frame(width: 338)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor final class ReferenceTrackPagingTests: XCTestCase {
    func testPlayerPrefetchWarmsLocalVariantsWithoutPopulatingNuke() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 480, height: 240)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try XCTUnwrap(image.pngData()).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let thumbnails = [160, 240].map { PlayerArtworkRequest(url: url, pixelWidth: $0, pixelHeight: $0) }
        let fit = PlayerArtworkRequest(url: url, pixelWidth: 160, pixelHeight: 160, fits: true)
        let full = PlayerArtworkRequest(url: url, pixelWidth: 384, pixelHeight: 384)
        await ArtworkImagePipeline.prefetch(thumbnails, usesTargetBounds: true)
        let first = try XCTUnwrap(ArtworkImagePipeline.cached(thumbnails[0], usesTargetBounds: true))
        XCTAssertEqual(first.size, CGSize(width: 320, height: 160))
        XCTAssertTrue(PlayerPopupArtwork.cached(for: url, using: NeoMusicPlayerServices.artwork(usesTargetBounds: true)) === first)
        let provider = NeoMusicPlayerServices.artwork()
        await provider.prefetch([full, fit])
        XCTAssertEqual(provider.cached(fit)?.size, CGSize(width: 160, height: 80))
        XCTAssertNotNil(provider.cached(full))
        for value in thumbnails + [full, fit] {
            var request = ImageRequest(url: url)
            request.thumbnail = .init(size: CGSize(width: value.pixelWidth, height: value.pixelHeight),
                                      unit: .pixels, contentMode: value.fits ? .aspectFit : .aspectFill)
            XCTAssertNil(ImagePipeline.shared.cache.cachedImage(for: request))
        }
    }
}

extension ReferencePlayerAdapterTests {
    func testDeferredArtworkIdentityReachesCurrentAdjacentAndQueueTracksUntilFileArrives() {
        let songs = (0..<3).map { index in
            LibrarySongItem(id: "song-\(index)", title: "Song \(index)", artist: "Artist", album: "Album",
                albumArtist: "Artist", trackNumber: index + 1,
                artwork: .deferred(id: "cover-\(index)", placeholder: .missing), duration: 90)
        }
        let owner = NowPlayingModel(queue: songs, currentIndex: 1, isPlaying: false, elapsed: 12)
        let player = PlayerState(model: owner)
        XCTAssertEqual(player.currentTrack?.artworkLoadID, "cover-1")
        XCTAssertEqual(player.previousInOrder?.track.artworkLoadID, "cover-0")
        XCTAssertEqual(player.nextInOrder?.track.artworkLoadID, "cover-2")
        XCTAssertEqual(player.upcoming.map(\.track.artworkLoadID), ["cover-2", "cover-0"])

        var ready = songs[1]
        let file = URL(fileURLWithPath: "/tmp/player-cover.image")
        ready.artwork = .file(file)
        ready.artworkURL = file
        owner.updateArtwork([ready.id: ready])
        XCTAssertNil(player.currentTrack?.artworkLoadID)
        XCTAssertEqual(player.currentTrack?.coverURL, file)
        XCTAssertEqual(player.currentQueueIndex, 1)
        XCTAssertEqual(player.progress, 12)
        XCTAssertEqual(player.nextInOrder?.track.artworkLoadID, "cover-2")
    }

    func testProductionFacadeReadsLiveQueueAndWritesSameOwner() {
        let a = LibrarySongItem(id: "local/a", title: "A", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing, duration: 90)
        let b = LibrarySongItem(id: "local/b", title: "B", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 2, artwork: .missing, duration: 100)
        let owner = NowPlayingModel(queue: [a, b], currentIndex: 0, isPlaying: false, elapsed: 12)
        let facade = PlayerState(model: owner)
        XCTAssertEqual(facade.currentTrack?.id, a.id)
        XCTAssertEqual(facade.progress, 12)
        facade.enqueue(facade.currentTrack!, next: false)
        XCTAssertEqual(owner.queue.map(\.id), [a.id, b.id, a.id])
        owner.select(1)
        XCTAssertEqual(facade.currentTrack?.title, "B")
        facade.seek(to: 30)
        XCTAssertEqual(owner.elapsed, 30)
        facade.cycleRepeatMode()
        XCTAssertEqual(facade.repeatMode, .one)
    }
}

@MainActor final class AutoMixPlayerPresentationTests: XCTestCase {
    func testFullPlayerStartsHandoffAtGainCrossoverAndKeepsWindowThroughTakeover() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("out.wav"), seconds: 30)
        let nextAudio = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("in.wav"), seconds: 60)
        func song(_ name: String, _ seconds: Int, _ color: UIColor) throws -> LibrarySongItem {
            let url = root.appendingPathComponent(name + ".png")
            let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            }
            try XCTUnwrap(image.pngData()).write(to: url)
            var item = LibrarySongItem(id: name, title: name, artist: "Artist", album: name, albumArtist: "Artist",
                                       trackNumber: 1, artwork: .file(url), duration: seconds)
            item.artworkURL = url
            return item
        }
        let a = try song("First", 30, .red), b = try song("Second", 60, .blue)
        _ = try await AutoMixAnalysisCache.shared.song(id: a.id, url: audio)
        _ = try await AutoMixAnalysisCache.shared.song(id: b.id, url: nextAudio)
        let model = NowPlayingModel(queue: [a, b], currentIndex: 0, isPlaying: true)
        let previous = UserDefaults.standard.object(forKey: AppDefaultsKey.autoMixEnabled)
        defer {
            model.shutdownPlayback()
            UserDefaults.standard.set(previous, forKey: AppDefaultsKey.autoMixEnabled)
        }
        model.isAutoMixEnabled = true
        model.configurePlayback(resolveURL: { $0 == a.id ? audio : nextAudio }, persistenceURL: root.appendingPathComponent("queue.json"))
        let player = PlayerState(model: model)
        let services = NeoMusicPlayerServices.make(actions: PlayerTestFixtures.actions(), library: PlayerTestFixtures.library())
        let host = UIHostingController(rootView: FullScreenPlayerView(player: player, services: services).environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: try await applicationWindowScene())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func capture(_ name: String) {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        model.startCurrent(at: 12)
        try await Task.sleep(for: .milliseconds(500))
        capture("Outgoing")
        XCTAssertEqual(model.current.id, a.id)
        XCTAssertNil(model.presentedAutoMix)
        let deadline = ContinuousClock.now + .seconds(24)
        while model.presentedAutoMix == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let (outgoing, handoff) = try XCTUnwrap(model.presentedAutoMix)
        XCTAssertEqual(outgoing.id, a.id)
        XCTAssertEqual(model.current.id, a.id)
        let active = try XCTUnwrap(model.activeAutoMixDestination)
        XCTAssertEqual(model.queue[active.index].id, b.id)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - handoff.startedAt, 0.2)
        let landing = active.timing.incomingTimeline.elapsed()
        XCTAssertGreaterThan(landing, 1)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(model.current.id, a.id)
        XCTAssertGreaterThan(try XCTUnwrap(model.activeAutoMixDestination).timing.incomingTimeline.elapsed(), landing)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(model.current.id, a.id)
        capture("IncomingBeforeTakeover")
        while model.current.id == a.id && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(model.current.id, b.id)
        XCTAssertNil(model.activeAutoMixDestination)
        XCTAssertEqual(model.presentedAutoMix?.1.startedAt, handoff.startedAt)
        XCTAssertGreaterThan(model.liveElapsed, landing)
        capture("Incoming")
    }
}
