import XCTest
import FrontAMCore
import FrontAMPages
import FrontAMPlayer
import AVFoundation
import MediaPlayer
import UIKit
@testable import NeoMusic

extension PlaybackTests {
    func testRoamingStationsSkipRepeatAllAndNormalizeRepeatMode() async {
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        defer { model.shutdownPlayback() }

        let roamingKinds: [PlaybackQueueContinuation.Kind?] = [nil, .similarArtistRoaming, .similarSongRoaming]
        for kind in roamingKinds {
            model.play([song("finite")], from: "Album", shuffled: false)
            model.repeatMode = .all
            XCTAssertEqual(model.repeatMode, .all)

            let continuation = PlaybackQueueContinuation(ownerID: "42", kind: kind, sourceIDs: kind == nil ? nil : [101])
            var replenishCalls: [(PlaybackQueueContinuation, Bool, Bool)] = []
            model.configureContinuation(StubPlaybackContinuationProvider(
                supportsRecommendations: false,
                replenish: { identity, advance, ended in
                    replenishCalls.append((identity, advance, ended))
                }
            ))

            model.play([song("netease:42:1"), song("netease:42:2")], from: "漫游", shuffled: false, continuation: continuation)
            XCTAssertTrue(model.isRoamingContinuation)
            XCTAssertEqual(model.repeatMode, .off, "Entering roaming must normalize Repeat All to Off")

            model.cycleRepeat()
            XCTAssertEqual(model.repeatMode, .one, "Roaming cycleRepeat must skip Repeat All and enter Repeat One")

            replenishCalls.removeAll()
            model.cycleRepeat()
            XCTAssertEqual(model.repeatMode, .off, "Roaming cycleRepeat must return directly from Repeat One to Off")
            XCTAssertEqual(replenishCalls.count, 1, "Exiting Repeat One in roaming should proactively trigger replenishment")
            XCTAssertEqual(replenishCalls.first?.0, continuation)
            XCTAssertEqual(replenishCalls.first?.1, false)
            XCTAssertEqual(replenishCalls.first?.2, false)

            model.repeatMode = .all
            XCTAssertEqual(model.repeatMode, .off, "Assigning Repeat All directly while roaming must normalize to Off")
        }

        // Heart Mode / automatic recommendations must keep Repeat All stopping continuation.
        model.play([song("seed"), song("original")], from: "Playlist", shuffled: false)
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in [self.song("rec-1")] }
        ))
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertTrue(model.isAutomaticContinuationEnabled)
        XCTAssertFalse(model.isRoamingContinuation)
        XCTAssertEqual(model.continuation?.kind, .recommendations)
        model.cycleRepeat()
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.repeatMode, .all)
    }

    func testAutoplayDisabledInRoamingAndPreservesQueueSource() async {
        let model = NowPlayingModel(queue: [song("seed"), song("original")], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        defer { model.shutdownPlayback() }
        let source = NeoMusicPlaybackSource(model: model)
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in [self.song("rec-1")] }
        ))

        for kind in [nil, PlaybackQueueContinuation.Kind.similarArtistRoaming, .similarSongRoaming] {
            let continuation = PlaybackQueueContinuation(ownerID: "42", kind: kind, sourceIDs: kind == nil ? nil : [101])
            model.play([song("netease:42:1")], from: "漫游", shuffled: false, continuation: continuation)
            XCTAssertFalse(model.canAutomaticallyContinue)
            XCTAssertFalse(source.canAutomaticallyContinue)
            model.toggleAutomaticContinuation()
            XCTAssertFalse(model.isAutomaticContinuationEnabled)
            XCTAssertNil(model.recommendationTask)
        }

        model.play([song("seed"), song("original")], from: "我的歌单", shuffled: false)
        XCTAssertTrue(model.canAutomaticallyContinue)
        XCTAssertTrue(source.canAutomaticallyContinue)
        XCTAssertEqual(source.automaticContinuationDescription, "来自我的歌单")

        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertTrue(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(source.automaticContinuationDescription, "来自我的歌单")
        XCTAssertEqual(source.automaticContinuationStartID, model.entryIDs.last)
        XCTAssertEqual(source.upcomingQueueEntries.map { $0.song.id }, ["original", "rec-1"])

        model.toggleAutomaticContinuation()
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(source.automaticContinuationDescription, "来自我的歌单")
    }

    func testDelayedSimilarStationCannotReplaceNewPlaybackOrConfirmation() async {
        let model = NowPlayingModel(queue: [song("netease:42:1"), song("second")], currentIndex: 0)
        defer { model.shutdownPlayback() }
        let station = PlaybackQueueContinuation(ownerID: "42", kind: .similarSongRoaming, sourceIDs: [1])
        let batch = [song("netease:42:1"), song("netease:42:2")]
        func delayedResponse() -> Task<Void, Never> {
            let token = model.playbackToken
            return Task { @MainActor in
                await Task.yield()
                model.requestSimilarStation(batch, seedID: 1, currentSongID: model.current.onlineSongID,
                                            from: "相似歌曲", continuation: station, requestedAt: token) {
                    XCTFail("Stale station activated")
                }
            }
        }
        let skipped = delayedResponse()
        model.select(1)
        await skipped.value
        XCTAssertEqual(model.current.id, "second")
        let replaced = delayedResponse()
        model.play([song("new")], from: "搜索", shuffled: false)
        await replaced.value
        XCTAssertEqual(model.current.id, "new")
        model.insertNext([song("manual")])
        let pending = delayedResponse()
        model.requestPlay([song("other")], from: "资料库", shuffled: false, givesFeedback: false)
        await pending.value
        XCTAssertEqual(model.pendingPlay?.source, "资料库")
        let cleared = delayedResponse()
        model.clearQueue()
        await cleared.value
        XCTAssertTrue(model.queue.isEmpty)
    }

    func testSimilarStationJumpsImmediatelyToSimilarSongsWhenSeedIsCurrentAndConfirmsManualReplacement() async throws {
        let seed = song("netease:42:1"), similar = song("netease:42:2"), third = song("netease:42:3")
        let station = PlaybackQueueContinuation(ownerID: "42", kind: .similarSongRoaming, sourceIDs: [1])
        let audioURL = URL.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        _ = try PlayerTestFixtures.silentAudio(at: audioURL, seconds: 2)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        for current in [seed, song("Music/download.flac")] {
            let model = NowPlayingModel(queue: [song("past"), current, song("old")], currentIndex: 1, elapsed: 37)
            defer { model.shutdownPlayback() }
            let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            model.configurePlayback(resolveURL: { _ in audioURL }, persistenceURL: url)
            let entry = model.currentEntryID
            model.loadedEntry = entry
            model.isPlayingDownloadedResource = current != seed
            model.repeatMode = .all
            let generation = model.playbackGeneration
            let id = HomeMusicIntegration.currentOnlineSongID(current, owner: "42") { $0 == "Music/download.flac" ? 1 : nil }
            var starts = 0
            func apply(_ batch: [LibrarySongItem]) {
                model.requestSimilarStation(batch, seedID: 1, currentSongID: id, from: "相似歌曲",
                                            continuation: station, requestedAt: model.playbackToken) { starts += 1 }
            }
            apply([seed])
            XCTAssertEqual(model.current, current)
            XCTAssertEqual(model.upcoming, [song("old")])
            XCTAssertEqual(starts, 0)
            if current == seed {
                model.pendingRecommendation = PlaybackQueueContinuation(ownerID: "42", kind: .recommendations)
                model.appendLater([song("manual")])
            }
            apply([seed, similar, third, seed])
            if current == seed {
                XCTAssertEqual(starts, 0)
                XCTAssertTrue(model.hasUserQueuedUpcoming)
                model.confirmPendingPlay()
            }
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(model.queue, [current, similar, third])
            XCTAssertEqual(model.current, similar)
            XCTAssertEqual(model.previous, current)
            XCTAssertEqual(model.upcoming, [third])
            XCTAssertNotEqual(model.currentEntryID, entry)
            XCTAssertGreaterThan(model.playbackGeneration, generation)
            XCTAssertTrue(model.isPlaying)
            XCTAssertTrue(model.isRoamingContinuation)
            XCTAssertFalse(model.isAutomaticContinuationEnabled)
            XCTAssertEqual(model.continuation, station)
            XCTAssertEqual(model.sourceTitle, "相似歌曲")
            XCTAssertEqual(model.repeatMode, .off)
            await model.flushQueuePersistence()
            let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
            XCTAssertEqual(saved.ids, [current.id, similar.id, third.id])
            XCTAssertEqual(saved.index, 1)
            XCTAssertEqual(saved.continuation, station)
            XCTAssertEqual(saved.source, "相似歌曲")
            model.skipBackward()
            XCTAssertEqual(model.current, current)
        }
        let other = NowPlayingModel(queue: [song("other")], currentIndex: 0)
        defer { other.shutdownPlayback() }
        other.requestSimilarStation([seed, similar], seedID: 1, currentSongID: nil, from: "相似歌曲",
                                    continuation: station, requestedAt: other.playbackToken) {}
        XCTAssertEqual(other.current, seed)
        XCTAssertEqual(other.upcoming, [similar])
    }

    func testDownloadedHeartModeCanOnlyBeTurnedOffOffline() async {
        let model = NowPlayingModel(queue: [song("Music/download.flac"), song("original")], currentIndex: 0, defaults: autoplayTestDefaults())
        defer { model.shutdownPlayback() }
        model.sourceTitle = "我的歌单"
        model.isPlayingDownloadedResource = true
        var isOffline = true
        model.configureContinuation(StubPlaybackContinuationProvider(
            offline: { isOffline },
            owner: { _ in "42" },
            fetch: { _ in [self.song("netease:42:2")] }
        ))
        XCTAssertFalse(model.canAutomaticallyContinue)
        model.toggleAutomaticContinuation()
        XCTAssertNil(model.recommendationTask)
        isOffline = false
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        isOffline = true
        XCTAssertTrue(model.isAutomaticContinuationEnabled)
        XCTAssertTrue(model.canAutomaticallyContinue)
        model.toggleAutomaticContinuation()
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.upcoming, [song("original")])
        XCTAssertEqual(NeoMusicPlaybackSource(model: model).automaticContinuationDescription, "来自我的歌单")
    }

    func testDownloadedNeteaseHeartModeQualityBadgeAndSimilarMenuWiring() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let storeDir = root.appending(path: "store", directoryHint: .isDirectory)
        let audioDir = root.appending(path: "Music", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let downloadedRelPath = "Music/downloaded.wav"
        let localRelPath = "Music/user-local.wav"
        _ = try PlayerTestFixtures.silentAudio(at: root.appending(path: downloadedRelPath), seconds: 2)
        _ = try PlayerTestFixtures.silentAudio(at: root.appending(path: localRelPath), seconds: 2)

        let downloadedSong = song(downloadedRelPath)
        let pureLocalSong = song(localRelPath)
        let onlineSong = LibrarySongItem(
            id: "netease:42:9001",
            title: "云端歌曲",
            artist: "歌手",
            album: "专辑",
            albumArtist: "歌手",
            trackNumber: 1,
            artwork: .missing
        )

        // Heart Mode seed resolution for downloaded NetEase track vs pure local file.
        XCTAssertEqual(
            HomeMusicIntegration.currentOnlineSongID(
                downloadedSong,
                owner: "42",
                downloadedOnlineSongID: { $0 == downloadedRelPath ? 9001 : nil }
            ),
            9001
        )
        XCTAssertNil(
            HomeMusicIntegration.currentOnlineSongID(
                pureLocalSong,
                owner: "42",
                downloadedOnlineSongID: { $0 == downloadedRelPath ? 9001 : nil }
            )
        )

        let suite = "PlaybackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let container = AppContainer(albumDefaults: defaults, documents: root, store: storeDir)
        defer { container.player.shutdownPlayback() }
        container.songLibrary.replace([downloadedSong, pureLocalSong])
        container.songLibrary.replaceExternalSongs([onlineSong], source: "test")
        let downloadsStub = StubManagedDownloadQuery(
            fileID: { id in
                if id == onlineSong.id || id == downloadedRelPath { return downloadedRelPath }
                return nil
            },
            onlineSongID: { $0 == downloadedRelPath ? 9001 : nil }
        )
        container.songLibrary.configureServices(downloads: downloadsStub, favorites: nil)

        var playedSimilarIDs: [String] = []
        let bridge = OnlineBridge(
            downloads: downloadsStub,
            similarSongs: StubSimilarSongPlayer(
                play: { playedSimilarIDs.append($0.id) },
                supports: { song in
                    song.onlineSongID != nil || container.downloadedOnlineSongID(for: song.id) != nil
                }
            )
        )
        container.installOnlineBridge(bridge)

        // Unified downloaded localFile badge regardless of online vs local entry point.
        container.player.configurePlayback(
            resolveResource: { id in
                if id == onlineSong.id || id == downloadedRelPath {
                    return PlaybackResource(
                        url: root.appending(path: downloadedRelPath),
                        quality: NeteaseMusicQuality.lossless.rawValue,
                        isDownloaded: true
                    )
                }
                return PlaybackResource(url: root.appending(path: localRelPath))
            },
            persistenceURL: storeDir.appending(path: "queue.json")
        )
        container.player.restoreOnlineIdentity(ownerID: "42")
        container.playbackAccountID = "42"
        let actions = container.playerActions(navigate: { _, _ in }, openAudioQualitySettings: {})

        container.player.play([onlineSong], from: "云端歌单", shuffled: false)
        for _ in 0..<100 where !container.player.isPlayingDownloadedResource {
            try await Task.sleep(for: .milliseconds(20))
        }
        let onlineTrack = PlayerTrack(id: onlineSong.id, title: onlineSong.title, artists: onlineSong.artist, albumTitle: onlineSong.album, coverURL: nil, duration: 2)
        let badge = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(badge.kind, .lossless)
        XCTAssertEqual(badge.title, "无损")
        XCTAssertEqual(badge.detail, "32位/44.1 kHz WAV")
        XCTAssertTrue(badge.allowsSettings)

        container.player.play([pureLocalSong], from: "本地歌曲", shuffled: false)
        await container.player.waitForResourceResolution()
        let pureLocalTrack = PlayerTrack(id: pureLocalSong.id, title: pureLocalSong.title, artists: "", albumTitle: "", coverURL: nil, duration: 2)
        let localBadge = try XCTUnwrap(actions.audioQuality(for: pureLocalTrack))
        XCTAssertEqual(localBadge.kind, .lossless)
        XCTAssertEqual(localBadge.title, "无损")
        XCTAssertEqual(localBadge.detail, "32位/44.1 kHz WAV")
        XCTAssertFalse(localBadge.allowsSettings)

        container.player.play([onlineSong], from: "云端歌单", shuffled: false)
        for _ in 0..<100 where !container.player.isPlayingDownloadedResource {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(container.player.displaysDownloadedQuality())
        XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), "已下载（无损）")

        // The download record still exists while a cached online file is loaded.
        let cachedURL = root.appending(path: "cached.wav")
        _ = try PlayerTestFixtures.silentAudio(at: cachedURL, seconds: 10)
        container.player.configurePlayback(resolveResource: { _ in
            PlaybackResource(url: cachedURL, quality: NeteaseMusicQuality.high.rawValue)
        }, persistenceURL: storeDir.appending(path: "queue.json"))
        container.player.play([onlineSong], from: "云端歌单", shuffled: false)
        await container.player.waitForResourceResolution()
        container.player.offlineSongIDs.insert(onlineSong.id)
        XCTAssertEqual(container.player.loadedAudioFileURL, cachedURL)
        XCTAssertFalse(container.player.displaysDownloadedQuality())
        XCTAssertNil(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), NeteaseMusicQuality.high.title)

        // Player & song menu "播放相似歌曲": enabled for online + downloaded NetEase, hidden for pure local.
        let downloadedTrack = PlayerTrack(id: downloadedSong.id, title: downloadedSong.title, artists: "", albumTitle: "", coverURL: nil, duration: 2)
        let localTrack = PlayerTrack(id: pureLocalSong.id, title: pureLocalSong.title, artists: "", albumTitle: "", coverURL: nil, duration: 2)
        XCTAssertTrue(actions.canPlaySimilar(onlineTrack))
        XCTAssertTrue(actions.canPlaySimilar(downloadedTrack))
        XCTAssertFalse(actions.canPlaySimilar(localTrack))
        actions.playSimilar?(downloadedTrack)
        XCTAssertEqual(playedSimilarIDs, [downloadedSong.id])

        let songMenu = container.songActions(for: .category(.songs))
        let onlineTitles = songMenu.sections(for: onlineSong, goToAlbum: {}).flatMap { $0.map(\.title) }
        let downloadedTitles = songMenu.sections(for: downloadedSong, goToAlbum: {}).flatMap { $0.map(\.title) }
        let localTitles = songMenu.sections(for: pureLocalSong, goToAlbum: {}).flatMap { $0.map(\.title) }
        XCTAssertTrue(onlineTitles.contains("播放相似歌曲"))
        XCTAssertTrue(downloadedTitles.contains("播放相似歌曲"))
        XCTAssertFalse(localTitles.contains("播放相似歌曲"))
    }

    @MainActor func testAudioQualityBadgeHidesBelowLosslessAndUsesHiResLosslessLabel() async throws {
        XCTAssertEqual(NeteaseMusicQuality.hiRes.title, "高解析度无损")

        let root = URL.temporaryDirectory.appending(path: "quality-badge-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storeDir = root.appending(path: "store", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let flacURL = root.appending(path: "sample.flac")
        try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "flac").write(to: flacURL)
        let flacSpec = try XCTUnwrap(AudioFileQualitySpec.inspect(url: flacURL))
        XCTAssertEqual(flacSpec.formatName, "FLAC")
        XCTAssertEqual(flacSpec.sampleRate, 44_100)
        XCTAssertEqual(flacSpec.bitDepth, 16)
        XCTAssertEqual(flacSpec.summary, "16位/44.1 kHz FLAC")
        XCTAssertFalse(flacSpec.isHiRes)

        let mp3URL = root.appending(path: "sample.mp3")
        try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "mp3").write(to: mp3URL)
        XCTAssertNil(AudioFileQualitySpec.inspect(url: mp3URL))
        XCTAssertNil(AudioFileQualitySpec.inspect(url: URL(fileURLWithPath: "/tmp/missing.aac")))
        XCTAssertNil(AudioFileQualitySpec.inspect(url: URL(fileURLWithPath: "/tmp/missing.m4a")))

        let hiResWavURL = root.appending(path: "hires.wav")
        let hiResFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 96_000, channels: 1))
        let hiResBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: hiResFormat, frameCapacity: 96_000))
        hiResBuffer.frameLength = hiResBuffer.frameCapacity
        hiResBuffer.floatChannelData![0].initialize(repeating: 0, count: Int(hiResBuffer.frameLength))
        try AVAudioFile(forWriting: hiResWavURL, settings: hiResFormat.settings).write(from: hiResBuffer)
        let hiResSpec = try XCTUnwrap(AudioFileQualitySpec.inspect(url: hiResWavURL))
        XCTAssertTrue(hiResSpec.isHiRes)
        XCTAssertEqual(hiResSpec.summary, "32位/96 kHz WAV")

        let suite = "PlaybackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appending(path: "track.wav")
        _ = try PlayerTestFixtures.silentAudio(at: audioURL, seconds: 4)
        let container = AppContainer(albumDefaults: defaults, documents: root, store: storeDir)
        defer { container.player.shutdownPlayback() }
        let onlineSong = LibrarySongItem(
            id: "netease:1:888", title: "Online", artist: "Artist", album: "Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .missing, duration: 4
        )
        let onlineTrack = PlayerTrack(
            id: onlineSong.id, title: onlineSong.title, artists: onlineSong.artist,
            albumTitle: onlineSong.album, coverURL: nil, duration: 4
        )
        let actions = container.playerActions(navigate: { _, _ in }, openAudioQualitySettings: {})

        var resolvedURL = audioURL
        var resolvedQuality: String? = NeteaseMusicQuality.standard.rawValue
        var resolvedDownloaded = false
        container.player.configurePlayback(
            resolveResource: { _ in
                PlaybackResource(url: resolvedURL, quality: resolvedQuality, isDownloaded: resolvedDownloaded)
            },
            persistenceURL: storeDir.appending(path: "queue.json")
        )

        for hiddenQuality in [NeteaseMusicQuality.standard, .high] {
            resolvedURL = audioURL
            resolvedQuality = hiddenQuality.rawValue
            resolvedDownloaded = false
            container.player.play([onlineSong], from: "在线", shuffled: false)
            await container.player.waitForResourceResolution()
            XCTAssertNil(actions.audioQuality(for: onlineTrack), "Expected nil badge for online \(hiddenQuality)")
            XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), hiddenQuality.title)
        }

        resolvedURL = flacURL
        resolvedQuality = NeteaseMusicQuality.lossless.rawValue
        resolvedDownloaded = false
        container.player.play([onlineSong], from: "在线", shuffled: false)
        await container.player.waitForResourceResolution()
        let lossless = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(lossless.kind, .lossless)
        XCTAssertEqual(lossless.title, "无损")
        XCTAssertEqual(lossless.detail, "16位/44.1 kHz FLAC")
        XCTAssertTrue(lossless.allowsSettings)

        resolvedURL = hiResWavURL
        resolvedQuality = NeteaseMusicQuality.hiRes.rawValue
        resolvedDownloaded = false
        container.player.play([onlineSong], from: "在线", shuffled: false)
        await container.player.waitForResourceResolution()
        let hiRes = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(hiRes.kind, .hiRes)
        XCTAssertEqual(hiRes.title, "高解析度无损")
        XCTAssertEqual(hiRes.detail, "32位/96 kHz WAV")
        XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), "高解析度无损")

        resolvedURL = audioURL
        resolvedQuality = NeteaseMusicQuality.high.rawValue
        resolvedDownloaded = true
        container.player.play([onlineSong], from: "已下载", shuffled: false)
        await container.player.waitForResourceResolution()
        XCTAssertNil(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), "已下载（高品质）")

        resolvedURL = hiResWavURL
        resolvedQuality = NeteaseMusicQuality.hiRes.rawValue
        resolvedDownloaded = true
        container.player.play([onlineSong], from: "已下载", shuffled: false)
        await container.player.waitForResourceResolution()
        let downloadedHiRes = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(downloadedHiRes.kind, .hiRes)
        XCTAssertEqual(downloadedHiRes.title, "高解析度无损")
        XCTAssertEqual(downloadedHiRes.detail, "32位/96 kHz WAV")
        XCTAssertTrue(downloadedHiRes.allowsSettings)
        XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), "已下载（高解析度无损）")

        let localHiResSong = song("hires.wav")
        let localHiResTrack = PlayerTrack(
            id: localHiResSong.id, title: localHiResSong.title, artists: "", albumTitle: "", coverURL: nil, duration: 1
        )
        resolvedURL = hiResWavURL
        resolvedQuality = nil
        resolvedDownloaded = false
        container.player.play([localHiResSong], from: "本地", shuffled: false)
        await container.player.waitForResourceResolution()
        let localHiRes = try XCTUnwrap(actions.audioQuality(for: localHiResTrack))
        XCTAssertEqual(localHiRes.kind, .hiRes)
        XCTAssertEqual(localHiRes.title, "高解析度无损")
        XCTAssertEqual(localHiRes.detail, "32位/96 kHz WAV")
        XCTAssertFalse(localHiRes.allowsSettings)

        let localMP3Song = song("sample.mp3")
        let localMP3Track = PlayerTrack(
            id: localMP3Song.id, title: localMP3Song.title, artists: "", albumTitle: "", coverURL: nil, duration: 1
        )
        resolvedURL = mp3URL
        resolvedQuality = nil
        resolvedDownloaded = false
        container.player.play([localMP3Song], from: "本地", shuffled: false)
        await container.player.waitForResourceResolution()
        XCTAssertNil(actions.audioQuality(for: localMP3Track))

        // P6: Even if API/record quality claims hiRes/lossless, a confirmed non-lossless file (MP3) must hide the badge.
        resolvedURL = mp3URL
        resolvedQuality = NeteaseMusicQuality.hiRes.rawValue
        resolvedDownloaded = false
        container.player.play([onlineSong], from: "在线", shuffled: false)
        await container.player.waitForResourceResolution()
        XCTAssertNil(actions.audioQuality(for: onlineTrack))

        resolvedURL = mp3URL
        resolvedQuality = NeteaseMusicQuality.hiRes.rawValue
        resolvedDownloaded = true
        container.player.play([onlineSong], from: "已下载", shuffled: false)
        await container.player.waitForResourceResolution()
        XCTAssertNil(actions.audioQuality(for: onlineTrack))

        // M6: Inspected spec takes precedence over mismatched API level so badge title matches popup detail.
        resolvedURL = flacURL
        resolvedQuality = NeteaseMusicQuality.hiRes.rawValue
        resolvedDownloaded = true
        container.player.play([onlineSong], from: "已下载", shuffled: false)
        await container.player.waitForResourceResolution()
        let mismatchedHiRes = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(mismatchedHiRes.kind, .lossless)
        XCTAssertEqual(mismatchedHiRes.title, "无损")
        XCTAssertEqual(mismatchedHiRes.detail, "16位/44.1 kHz FLAC")

        resolvedURL = hiResWavURL
        resolvedQuality = NeteaseMusicQuality.lossless.rawValue
        resolvedDownloaded = false
        container.player.play([onlineSong], from: "在线", shuffled: false)
        await container.player.waitForResourceResolution()
        let mismatchedLossless = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(mismatchedLossless.kind, .hiRes)
        XCTAssertEqual(mismatchedLossless.title, "高解析度无损")
        XCTAssertEqual(mismatchedLossless.detail, "32位/96 kHz WAV")

        // M6: 16-bit/96 kHz & 24-bit/48 kHz are lossless; 24-bit/96 kHz is hi-res.
        XCTAssertFalse(AudioFileQualitySpec(formatName: "FLAC", sampleRate: 48_000, bitDepth: 24).isHiRes)
        XCTAssertFalse(AudioFileQualitySpec(formatName: "FLAC", sampleRate: 96_000, bitDepth: 16).isHiRes)
        XCTAssertTrue(AudioFileQualitySpec(formatName: "FLAC", sampleRate: 96_000, bitDepth: 24).isHiRes)
        XCTAssertTrue(AudioFileQualitySpec(formatName: "FLAC", sampleRate: 96_000, bitDepth: nil).isHiRes)

        // M6: Uncached remote URL without file extension falls back to PlaybackResource.fileExtension.
        container.player.loadedResourceURL = URL(string: "https://cdn.example.com/stream?id=888")
        container.player.loadedAudioFileURL = nil
        container.player.loadedResourceFileExtension = "flac"
        container.player.actualQuality = NeteaseMusicQuality.lossless.rawValue
        container.player.isPlayingDownloadedResource = false
        let extensionFallback = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(extensionFallback.title, "无损")
        XCTAssertEqual(extensionFallback.detail, "FLAC")

        container.player.loadedResourceFileExtension = nil
        let unknownFormat = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(unknownFormat.title, "无损")
        XCTAssertNil(unknownFormat.detail)
    }

    @MainActor func testNeteaseServerLevelResolutionNeverUpgradesLossyStreamsToLossless() async throws {
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel("higher", fileExtension: "mp3", requested: .hiRes), .standard)
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel("none", fileExtension: "mp3", requested: .lossless), .high)
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel(nil, fileExtension: "mp3", requested: .hiRes), .high)
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel("dolby", fileExtension: "m4a", requested: .hiRes), .high)
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel("jymaster", fileExtension: "flac", requested: .hiRes), .hiRes)
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel("sky", fileExtension: "flac", requested: .lossless), .hiRes)
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel("jyeffect", fileExtension: "mp3", requested: .hiRes), .high)
        XCTAssertEqual(NeteaseMusicQuality.resolveServerLevel(nil, fileExtension: "flac", requested: .lossless), .lossless)

        let streamReply = #"{"code":200,"data":[{"id":42,"url":"https://cdn.example.com/42.mp3","expi":1200,"level":"higher","type":"mp3","size":1024}]}"#
        let downloadReply = #"{"code":200,"data":{"id":42,"url":"https://cdn.example.com/42.mp3","level":"higher","type":"mp3","size":1024}}"#
        let session = NeteaseReplySequenceProtocol.session([streamReply, downloadReply])
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
        let credential = try NeteaseCredential(musicU: "token", csrf: "csrf")

        let stream = try await client.stream(id: 42, quality: .hiRes, credential: credential)
        XCTAssertFalse(stream.quality.isLosslessOrHigher)
        XCTAssertEqual(stream.quality, .standard)
        XCTAssertEqual(stream.fileExtension, "mp3")

        let download = try await client.downloadSource(id: 42, quality: .lossless, credential: credential)
        XCTAssertFalse(download.quality.isLosslessOrHigher)
        XCTAssertEqual(download.quality, .standard)
    }

    @MainActor func testAccompanimentProbeInvalidatesOnQualityChangeAndSupportsIndependentCancellation() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "accompany-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let suite = "AccompanimentProbeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        final class MockState: @unchecked Sendable {
            let lock = NSLock()
            var requestCount = 0
            var stopCount = 0
            var shouldHang = false
            var responseJSON = ""
            var onStart: (() -> Void)?
        }
        let state = MockState()
        AccompanimentProbeTestProtocol.handler = { request in
            state.lock.lock()
            state.requestCount += 1
            let hang = state.shouldHang
            let json = state.responseJSON
            let onStart = state.onStart
            state.lock.unlock()
            onStart?()
            return hang ? nil : Data(json.utf8)
        }
        AccompanimentProbeTestProtocol.onStop = {
            state.lock.lock()
            state.stopCount += 1
            state.lock.unlock()
        }
        defer {
            AccompanimentProbeTestProtocol.handler = nil
            AccompanimentProbeTestProtocol.onStop = nil
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccompanimentProbeTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let store = NeteaseMusicStore(
            client: NeteaseMusicClient(transport: transport),
            directory: tempDir,
            defaults: defaults,
            networkTypeDebounce: .zero
        )
        let saved = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
        )
        await store.activate(saved, refresh: false)
        store.wifiQuality = .lossless
        store.cellularQuality = .high
        store.updateNetworkType(isCellular: false)

        // 1. Quality change invalidates accompanimentCache so the new quality triggers a fresh probe.
        state.lock.withLock {
            state.responseJSON = #"{"code":200,"data":[{"id":100,"url":"https://cdn.example.com/100-lossless.flac","expi":1200,"level":"lossless","type":"flac","accompany":true}]}"#
        }
        let first = try await store.probeAccompaniment(songID: 100)
        XCTAssertEqual(first?.url.absoluteString, "https://cdn.example.com/100-lossless.flac")
        let cachedHit = try await store.probeAccompaniment(songID: 100)
        XCTAssertEqual(cachedHit?.url.absoluteString, "https://cdn.example.com/100-lossless.flac")
        XCTAssertEqual(state.lock.withLock { state.requestCount }, 1)

        state.lock.withLock {
            state.responseJSON = #"{"code":200,"data":[{"id":100,"url":"https://cdn.example.com/100-hires.flac","expi":1200,"level":"hires","type":"flac","accompany":true}]}"#
        }
        store.wifiQuality = .hiRes
        let afterQualityChange = try await store.probeAccompaniment(songID: 100)
        XCTAssertEqual(afterQualityChange?.url.absoluteString, "https://cdn.example.com/100-hires.flac")
        XCTAssertEqual(state.lock.withLock { state.requestCount }, 2)

        // 2. Network switch (Wi-Fi -> Cellular) also invalidates accompanimentCache.
        state.lock.withLock {
            state.responseJSON = #"{"code":200,"data":[{"id":100,"url":"https://cdn.example.com/100-exhigh.mp3","expi":1200,"level":"exhigh","type":"mp3","accompany":true}]}"#
        }
        store.updateNetworkType(isCellular: true)
        let afterNetworkSwitch = try await store.probeAccompaniment(songID: 100)
        XCTAssertEqual(afterNetworkSwitch?.url.absoluteString, "https://cdn.example.com/100-exhigh.mp3")
        XCTAssertEqual(state.lock.withLock { state.requestCount }, 3)

        // 3. Cancelling one waiter exits immediately without blocking; cancelling the last waiter cancels the underlying request.
        let started = expectation(description: "hanging accompaniment request started")
        state.lock.withLock {
            state.shouldHang = true
            state.stopCount = 0
            state.onStart = { started.fulfill() }
        }

        let waiter1 = Task { try await store.probeAccompaniment(songID: 200) }
        await fulfillment(of: [started], timeout: 2.0)
        let waiter2 = Task { try await store.probeAccompaniment(songID: 200) }
        let probeKey = NeteaseMusicStore.AccompanimentCacheKey(songID: 200, quality: store.playbackQuality)
        for _ in 0..<20 where (store.accompanimentProbeTasks[probeKey]?.waiters.count ?? 0) < 2 {
            await Task.yield()
        }
        XCTAssertEqual(store.accompanimentProbeTasks[probeKey]?.waiters.count, 2)

        waiter1.cancel()
        do {
            _ = try await waiter1.value
            XCTFail("Expected CancellationError for waiter1")
        } catch is CancellationError {}
        // waiter2 is still active, so the shared underlying request must NOT have been stopped yet.
        XCTAssertEqual(state.lock.withLock { state.stopCount }, 0)

        waiter2.cancel()
        do {
            _ = try await waiter2.value
            XCTFail("Expected CancellationError for waiter2")
        } catch is CancellationError {}

        for _ in 0..<40 where state.lock.withLock({ state.stopCount }) == 0 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertGreaterThan(state.lock.withLock { state.stopCount }, 0)
        XCTAssertNil(store.accompanimentProbeTasks[probeKey])
    }
}

private final class AccompanimentProbeTestProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> Data?)?
    nonisolated(unsafe) static var onStop: (() -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let data = Self.handler?(request) else { return }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.onStop?()
    }
}
