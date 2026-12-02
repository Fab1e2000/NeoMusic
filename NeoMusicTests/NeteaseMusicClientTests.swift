import CommonCrypto
import Foundation
import Observation
import Synchronization
import XCTest
@testable import NeoMusic
@testable import FrontAMPlayer

final class NeteaseMusicClientTests: XCTestCase, @unchecked Sendable {
    @MainActor func testPlaybackUsesMeloXIOSProfileAndKeepsCredentialsScoped() async throws {
        let client = makeClient([#"{"code":200,"data":[{"id":1,"url":"https://example.com/full","expi":600,"level":"lossless"}]}"#])
        _ = try await client.stream(id: 1, quality: .lossless, credential: credential())
        let request = try XCTUnwrap(MusicFixtureProtocol.requests.withLock { $0.last })
        XCTAssertEqual(request.url?.path, "/eapi/song/enhance/player/url/v1")
        XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "MUSIC_U=test-fixture; __remember_me=true; appver=9.0.90; os=ios")
        let body = try XCTUnwrap(MusicFixtureProtocol.bodies.withLock { $0.last })
        let frame = try decrypt(String(decoding: body, as: UTF8.self).replacingOccurrences(of: "params=", with: ""))
        let json = try XCTUnwrap(frame.components(separatedBy: "-36cd479b6b5-").dropFirst().first)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let header = try XCTUnwrap(payload["header"] as? [String: String])
        XCTAssertEqual(header["os"], "ios")
        XCTAssertEqual(header["osver"], "18.0")
        XCTAssertEqual(header["appver"], "9.0.90")
        XCTAssertEqual(header["channel"], "distribution")
        XCTAssertEqual(header["MUSIC_U"], "test-fixture")
        XCTAssertTrue(header["requestId"]?.hasSuffix("_0000") == true)
        XCTAssertNil(header["deviceId"])
        XCTAssertEqual(payload["ids"] as? String, "[1]")
        XCTAssertEqual(payload["level"] as? String, "lossless")
        XCTAssertEqual(payload["encodeType"] as? String, "flac")
        XCTAssertEqual(payload["e_r"] as? Bool, false)
    }

    @MainActor func testPlaybackRejectionIsNotRetriedOrCachedAsASource() async throws {
        let client = makeClient([#"{"code":500}"#,
            #"{"code":200,"data":[{"id":1,"url":"https://example.com/full","expi":600}]}"#])
        do {
            _ = try await client.stream(id: 1, quality: .lossless, credential: credential())
            XCTFail("Expected server rejection")
        } catch { XCTAssertEqual(error as? NeteaseAccountError, .server(500)) }
        XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, 1)
        let resource = try await client.stream(id: 1, quality: .lossless, credential: credential())
        XCTAssertEqual(resource.url.path, "/full")
        XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, 2)
    }

    @MainActor func testPlaybackRecoversOneTransientTLSHandshakeFailure() async throws {
        let client = makeClient(["tls", #"{"code":200,"data":[{"id":1,"url":"https://example.com/full","expi":600,"level":"lossless"}]}"#])
        let resource = try await client.stream(id: 1, quality: .lossless, credential: credential())
        XCTAssertEqual(resource.quality, .lossless)
        XCTAssertEqual(resource.url.path, "/full")
        XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, 2)
    }

    @MainActor func testPlaybackStopsAfterSecondTLSFailureAndNeverRetriesCertificateOrCancellation() async throws {
        for (fixture, code, count) in [("tls", URLError.secureConnectionFailed, 2),
                                       ("certificate", .serverCertificateUntrusted, 1),
                                       ("cancelled", .cancelled, 1)] {
            let client = makeClient([fixture, fixture])
            do {
                _ = try await client.stream(id: 1, quality: .lossless, credential: credential())
                XCTFail("Expected connection failure")
            } catch { XCTAssertEqual((error as? URLError)?.code, code) }
            XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, count)
        }
    }

    @MainActor func testPageReadRecoversOneTLSFailure() async throws {
        let client = makeClient(["tls", #"{"code":200,"album":{"id":2,"name":"Album","picUrl":"https://example.com/cover.jpg"},"songs":[]}"#])
        let detail = try await client.albumDetail(id: 2, credential: credential())
        XCTAssertEqual(detail.album.id, 2)
        XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, 2)
    }

    @MainActor func testPageReadStopsAfterOneRetryAndDoesNotRetryOtherFailures() async throws {
        for (fixture, code, count) in [("tls", URLError.secureConnectionFailed, 2),
                                       ("certificate", .serverCertificateUntrusted, 1),
                                       ("cancelled", .cancelled, 1)] {
            let client = makeClient([fixture, fixture])
            do {
                _ = try await client.albumDetail(id: 2, credential: credential())
                XCTFail("Expected failure")
            } catch { XCTAssertEqual((error as? URLError)?.code, code) }
            XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, count)
        }
    }

    @MainActor func testAccountWriteDoesNotRetryTLSFailure() async throws {
        let client = makeClient(["tls", #"{"code":200}"#])
        do {
            try await client.setLiked(id: 1, liked: true, credential: credential())
            XCTFail("Expected connection failure")
        } catch { XCTAssertEqual((error as? URLError)?.code, .secureConnectionFailed) }
        XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, 1)
    }

    @MainActor func testArtistSubscriptionUsesWebAPI() async throws {
        let client = makeClient([#"{"code":200}"#, #"{"code":200}"#])
        try await client.setArtistSubscribed(id: 7, subscribed: true, credential: credential())
        try await client.setArtistSubscribed(id: 7, subscribed: false, credential: credential())
        let requests = MusicFixtureProtocol.requests.withLock { $0 }
        XCTAssertEqual(requests.map { $0.url?.host }, ["music.163.com", "music.163.com"])
        XCTAssertEqual(requests.map { $0.url?.path }, ["/weapi/artist/sub", "/weapi/artist/unsub"])
        for body in MusicFixtureProtocol.bodies.withLock({ $0 }) {
            let fields = String(decoding: body, as: UTF8.self).split(separator: "&")
            XCTAssertTrue(fields.contains { $0.hasPrefix("params=") })
            XCTAssertEqual(fields.first { $0.hasPrefix("encSecKey=") }?.dropFirst("encSecKey=".count).count, 256)
        }
    }

    @MainActor func testWebRequestUsesWebUserAgentAndScopedCookies() throws {
        let transport = NeteaseAccountClient(deviceID: "test-device")
        let request = try transport.makeWebRequest(path: "/api/album/sub", fields: ["id": 7], credential: .init(musicU: "token+value", csrf: "csrf"))
        let cookie = try XCTUnwrap(request.value(forHTTPHeaderField: "Cookie"))
        for field in ["MUSIC_U=token%2Bvalue", "__csrf=csrf", "deviceId=test-device", "WEVNSM=1.0.0", "__remember_me=true",
                      "os=pc", "appver=3.1.17.204416", "channel=netease", "NMTID=00O"] {
            XCTAssertTrue(cookie.contains(field), field)
        }
        XCTAssertTrue(cookie.contains("osver=Microsoft-Windows-10-Professional-build-19045-64bit"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://music.163.com")
        XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.contains("Chrome/124.0.0.0") == true)
    }
    @MainActor func testWebBusinessRejectionPreservesServerMessage() async throws {
        let client = makeClient([#"{"code":301,"msg":"专辑暂不支持收藏"}"#])
        do {
            try await client.setAlbumSubscribed(id: 12, subscribed: true, credential: credential())
            XCTFail("Expected rejection")
        } catch {
            XCTAssertEqual(error as? NeteaseWebResponseError, .init(code: 301, message: "专辑暂不支持收藏"))
        }
    }
    @MainActor func testWebSubscriptionUsesWebAPIAndRSAEnvelope() async throws {
        let client = makeClient([#"{"code":200}"#])
        try await client.setAlbumSubscribed(id: 12, subscribed: true, credential: credential())
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0.last }, "/weapi/album/sub")
        let body = try XCTUnwrap(MusicFixtureProtocol.bodies.withLock { $0.last })
        let fields = String(decoding: body, as: UTF8.self).split(separator: "&")
        let rsa = try XCTUnwrap(fields.first { $0.hasPrefix("encSecKey=") })
        XCTAssertEqual(rsa.dropFirst("encSecKey=".count).count, 256)
        XCTAssertTrue(fields.contains { $0.hasPrefix("params=") })
    }
    @MainActor func testIncompleteAlbumFails() async throws {
        let client = makeClient([#"{"code":200,"album":{"id":1,"name":"Album","size":2},"songs":[]}"#])
        do {
            _ = try await client.albumDetail(id: 1, credential: nil)
            XCTFail("Incomplete album accepted")
        } catch { XCTAssertEqual(error as? NeteaseAccountError, .invalidResponse) }
    }
    @MainActor func testPlayerForwardsSelectedArtist() {
        var selection: (String, String)?
        let actions = PlayerActions(isFavorite: { _ in false }, toggleFavorite: { _ in }, addToPlaylist: { _ in }, openAlbum: { _ in }, openArtist: { _ in XCTFail("Wrong callback") }, artistNames: { _ in ["First", "Second"] }, openNamedArtist: { selection = ($0, $1) })
        let track = PlayerTrack(id: "netease:1:12", title: "Song", artists: "First / Second", albumTitle: "Album", coverURL: nil, duration: 90)
        XCTAssertEqual(actions.artistNames(for: track), ["First", "Second"])
        actions.openArtist("Second", track: track)
        XCTAssertEqual(selection?.0, track.id)
        XCTAssertEqual(selection?.1, "Second")
    }
    @MainActor func testArtistAlbumsPreservePagesAndRemoveDuplicateIDs() async throws {
        let client = makeClient([
            #"{"code":200,"hotAlbums":[{"id":2,"name":"Second"},{"id":1,"name":"First"}],"more":true}"#,
            #"{"code":200,"hotAlbums":[{"id":1,"name":"First"},{"id":3,"name":"Third"}],"more":false}"#
        ])
        let albums = try await client.artistAlbums(id: 4, credential: nil)
        XCTAssertEqual(albums.map(\.id), [2, 1, 3])
    }
    @MainActor func testPaginationRejectsNonFinalPagesWithoutNewIDs() async throws {
        let token = try credential()
        let requests: [(String, String, @MainActor (NeteaseMusicClient) async throws -> Void)] = [
            ("playlist", "more", { _ = try await $0.playlists(userID: 1, credential: token) }),
            ("hotAlbums", "more", { _ = try await $0.artistAlbums(id: 1, credential: token) }),
            ("data", "hasMore", { _ = try await $0.subscribedArtists(credential: token) }),
            ("data", "hasMore", { _ = try await $0.subscribedAlbums(credential: token) })
        ]
        let item: [String: Any] = ["id": 1, "name": "Item", "creator": ["userId": 1, "nickname": "User"], "trackCount": 0]
        for (itemsKey, moreKey, fetch) in requests {
            for duplicate in [false, true] {
                let pages = duplicate ? [[item], [item]] : [[]]
                let fixtures = try pages.map { items in
                    let data = try JSONSerialization.data(withJSONObject: ["code": 200, itemsKey: items, moreKey: true])
                    return String(decoding: data, as: UTF8.self)
                }
                let client = makeClient(fixtures)
                do {
                    try await fetch(client)
                    XCTFail("Accepted incomplete pagination for \(itemsKey)")
                } catch {
                    XCTAssertEqual(error as? NeteaseAccountError, .invalidResponse)
                }
                XCTAssertEqual(MusicFixtureProtocol.requests.withLock { $0.count }, pages.count)
            }
        }
    }

    @MainActor func testSongDetailsRetainMultipleArtistIdentities() async throws {
        let client = makeClient([#"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"id":1,"name":"Same"},{"id":2,"name":"Same"}],"al":{"id":3,"name":"Album"},"dt":90000}]}"#])
        let song = try await client.songDetail(id: 12, credential: nil)
        XCTAssertEqual(song.artists?.map(\.id), [1, 2])
        XCTAssertEqual(song.albumID, 3)
        XCTAssertEqual(song.trackNumber, 0)
        XCTAssertEqual(song.discNumber, 1)
    }
    @MainActor func testAlbumRetainsTrackAndDiscNumbersThroughCaching() async throws {
        let client = makeClient([#"{"code":200,"album":{"id":3,"name":"Album","size":3},"songs":[{"id":12,"name":"Seventh","ar":[],"al":{"id":3,"name":"Album"},"dt":90000,"no":7,"cd":"01"},{"id":13,"name":"Eighth","ar":[],"al":{"id":3,"name":"Album"},"dt":90000,"no":8,"cd":"01"},{"id":14,"name":"Second disc","ar":[],"al":{"id":3,"name":"Album"},"dt":90000,"no":1,"cd":"02"}]}"#])
        let album = try await client.albumDetail(id: 3, credential: nil)
        XCTAssertEqual(album.songs.map(\.trackNumber), [7, 8, 1])
        XCTAssertEqual(album.songs.map(\.discNumber), [1, 1, 2])
        let restored = try JSONDecoder().decode(NeteaseArtistAlbumDetail.self, from: JSONEncoder().encode(album))
        XCTAssertEqual(restored.songs, album.songs)
    }
    func testLegacySongCacheDecodesWithoutArtistIdentity() throws {
        let data = Data(#"{"id":12,"title":"Song","artist":"Artist","album":"Album","duration":90,"unavailable":false}"#.utf8)
        let song = try JSONDecoder().decode(NeteaseMusicSong.self, from: data)
        XCTAssertNil(song.artists)
        XCTAssertNil(song.albumID)
        XCTAssertNil(song.trackNumber)
        XCTAssertNil(song.discNumber)
    }
    @MainActor func testTrialIsSkippedForCompleteLowerQuality() async throws {
        let client = makeClient([
            #"{"code":200,"data":[{"id":1,"url":"https://example.com/trial","freeTrialInfo":{}}]}"#,
            #"{"code":200,"data":[{"id":1,"url":"https://example.com/full","expi":600,"level":"exhigh"}]}"#
        ])
        let result = try await client.stream(id: 1, quality: .lossless, credential: credential())
        XCTAssertEqual(result.url.path, "/full")
        XCTAssertEqual(result.quality, .high)
        XCTAssertGreaterThan(result.expiresAt.timeIntervalSinceNow, 560)
    }

    @MainActor func testPlaybackFallbackRequiresMatchingSongAndNetworkURL() async throws {
        let client = makeClient([
            #"{"code":200,"data":[{"id":8,"url":"https://example.com/wrong-song"}]}"#,
            #"{"code":200,"data":[{"id":7,"url":"file:///not-a-stream"}]}"#,
            #"{"code":200,"data":[{"id":8,"url":"https://example.com/wrong-song"},{"id":7,"url":"http://example.com/requested-song"}]}"#
        ])

        let stream = try await client.stream(id: 7, quality: .lossless, credential: credential())

        XCTAssertEqual(stream.url.absoluteString, "https://example.com/requested-song")
        XCTAssertEqual(stream.quality, .standard)
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 },
                       Array(repeating: "/eapi/song/enhance/player/url/v1", count: 3))
    }

    @MainActor func testPlaybackExposesContentVersionOnlyForValidChecksum() async throws {
        let client = makeClient([
            #"{"code":200,"data":[{"id":7,"url":"https://example.com/full","size":4096,"md5":"0123456789ABCDEF0123456789ABCDEF"}]}"#,
            #"{"code":200,"data":[{"id":7,"url":"https://example.com/rotated","size":-1,"md5":"Z123456789ABCDEF0123456789ABCDEF"}]}"#
        ])

        let verified = try await client.stream(id: 7, quality: .standard, credential: credential())
        XCTAssertEqual(verified.byteCount, 4096)
        XCTAssertEqual(verified.checksum, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(verified.contentVersion, "standard:0123456789abcdef0123456789abcdef")

        let unverified = try await client.stream(id: 7, quality: .standard, credential: credential())
        XCTAssertEqual(unverified.url.path, "/rotated")
        XCTAssertNil(unverified.byteCount)
        XCTAssertNil(unverified.checksum)
        XCTAssertNil(unverified.contentVersion)
    }

    @MainActor func testMissingSongsAreOmittedInsteadOfMarkedUnavailable() async throws {
        let client = makeClient([
            #"{"code":200,"playlist":{"id":2,"name":"Example","creator":{"userId":3,"nickname":"User"},"trackCount":2,"trackIds":[{"id":11,"at":1000},{"id":12}]}}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"name":"Album"},"dt":90000}]}"#
        ])
        let result = try await client.detail(id: 2, credential: credential())
        XCTAssertEqual(result.songs.map(\.id), [12])
        XCTAssertFalse(result.songs.contains { $0.unavailable })
        XCTAssertEqual(result.songs[0].duration, 90)
        XCTAssertEqual(result.orderedTrackIDs, [11, 12])
        XCTAssertEqual(result.addedTimes[11], Date(timeIntervalSince1970: 1))
        XCTAssertNil(result.addedTimes[12])
    }

    @MainActor func testResponseDecodingRunsOffMainThread() async throws {
        struct Response: Decodable, Sendable {
            let decodedOnMainThread: Bool
            init(from decoder: any Decoder) throws { decodedOnMainThread = Thread.isMainThread }
        }
        let client = makeClient([#"{"code":200}"#])
        let result: Response = try await client.read("/api/test", [:], nil)
        XCTAssertFalse(result.decodedOnMainThread)
    }

    @MainActor func testPlaylistFirstPageUsesEmbeddedTracksAndContinuesWithoutReloadingMetadata() async throws {
        let ids = (1...205).map(Int64.init)
        let client = makeClient([
            try playlistResponse(ids: ids, embedded: Array(ids.prefix(100))),
            try songsResponse(Array(ids[100..<200])),
            try songsResponse(Array(ids[200...]))
        ])
        let first = try await client.detail(id: 2, credential: credential(), trackLimit: 100)
        XCTAssertEqual(first.songs.map(\.id), Array(ids.prefix(100)))
        XCTAssertEqual(first.orderedTrackIDs, ids)
        XCTAssertEqual(first.nextOffset, 100)
        XCTAssertFalse(first.isComplete)
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/v6/playlist/detail"])

        let second = try await client.loadMore(first, credential: credential())
        XCTAssertEqual(second.nextOffset, 200)
        XCTAssertFalse(second.isComplete)
        let complete = try await client.complete(second, credential: credential())
        XCTAssertEqual(complete.songs.map(\.id), ids)
        XCTAssertTrue(complete.isComplete)
        XCTAssertEqual(complete.addedTimes[1], Date(timeIntervalSince1970: 1))
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/v6/playlist/detail", "/eapi/v3/song/detail", "/eapi/v3/song/detail"])
        XCTAssertEqual(try requestedSongIDs(), [Array(ids[100..<200]), Array(ids[200...])])
    }

    @MainActor func testPlaylistReusesKnownSongsAndFetchesOnlyMissingIDsInServerOrder() async throws {
        let known = NeteaseMusicSong(id: 10, title: "Known", artist: "Artist", album: "Album", artworkURL: nil, duration: 60)
        let client = makeClient([try playlistResponse(ids: [30, 20, 10], embedded: [30]), try songsResponse([20])])
        let detail = try await client.detail(id: 2, credential: nil, prefetched: [known])
        XCTAssertEqual(detail.songs.map(\.id), [30, 20, 10])
        XCTAssertEqual(detail.songs.last?.title, "Known")
        XCTAssertEqual(try requestedSongIDs(), [[20]])
        XCTAssertTrue(detail.isComplete)
        let completed = try await client.complete(detail, credential: nil)
        XCTAssertEqual(completed.songs, detail.songs)
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0.count }, 2)
    }

    @MainActor func testPlaylistCompletionUsesHundredSongBatchesAndOmitsMissingSongs() async throws {
        let ids = (1...405).map(Int64.init)
        let response = try songsResponse(Array(ids.dropFirst(2)).filter { $0 != 250 }.reversed())
        let client = makeClient(Array(repeating: response, count: 5))
        let firstSongs = ids.prefix(2).map { NeteaseMusicSong(id: $0, title: "Loaded", artist: "Artist", album: "Album", artworkURL: nil, duration: 60) }
        let partial = NeteasePlaylistDetail(playlist: .init(id: 2, title: "List", creator: "User", creatorID: 1, artworkURL: nil, trackCount: ids.count, isFavorites: false),
                                           songs: firstSongs, addedTimes: [:], trackIDs: ids, loadedTrackCount: 2)
        let result = try await client.complete(partial, credential: nil)
        XCTAssertEqual(result.songs.map(\.id), ids.filter { $0 != 250 })
        XCTAssertFalse(result.songs.contains { $0.unavailable })
        XCTAssertEqual(result.orderedTrackIDs, ids)
        XCTAssertTrue(result.isComplete)
        let requested = try requestedSongIDs()
        XCTAssertEqual(requested.count, 5)
        XCTAssertTrue(requested.allSatisfy { $0.count <= 100 })
        XCTAssertEqual(requested.flatMap { $0 }.sorted(), Array(ids.dropFirst(2)))
    }

    @MainActor func testCancelledPlaylistCompletionDoesNotRequestAnotherPage() async throws {
        let client = makeClient([])
        let partial = NeteasePlaylistDetail(playlist: .init(id: 2, title: "List", creator: "User", creatorID: 1, artworkURL: nil, trackCount: 1, isFavorites: false),
                                           songs: [], addedTimes: [:], trackIDs: [1], loadedTrackCount: 0)
        let request = Task { @MainActor in try await client.complete(partial, credential: nil) }
        request.cancel()
        do { _ = try await request.value; XCTFail("Cancelled page load succeeded") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
    }

    func testLegacyPlaylistCacheRemainsComplete() throws {
        let detail = NeteasePlaylistDetail(playlist: .init(id: 2, title: "List", creator: "User", creatorID: 1, artworkURL: nil, trackCount: 1, isFavorites: false),
                                           songs: [.init(id: 1, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 60)], addedTimes: [:])
        let decoded = try JSONDecoder().decode(NeteasePlaylistDetail.self, from: JSONEncoder().encode(detail))
        XCTAssertNil(decoded.trackIDs)
        XCTAssertNil(decoded.loadedTrackCount)
        XCTAssertEqual(decoded.orderedTrackIDs, [1])
        XCTAssertEqual(decoded.nextOffset, 1)
        XCTAssertTrue(decoded.isComplete)
    }
    @MainActor func testExplicitAuthenticationFailureDoesNotBecomeEmptyContent() async throws {
        let client = makeClient([#"{"code":301}"#])
        do {
            _ = try await client.likedIDs(userID: 1, credential: credential())
            XCTFail("Expected authentication error")
        } catch { XCTAssertEqual(error as? NeteaseAccountError, .authenticationRequired) }
    }
    @MainActor func testAccountSwitchRemovesOldLibraryAndRejectsOldRequest() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = makeClient([
            #"{"code":200,"playlist":[{"id":10,"name":"Old","creator":{"userId":1,"nickname":"First"},"trackCount":0}],"more":false}"#,
            #"{"code":200,"ids":[11]}"#
        ])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "First", avatarURL: nil), credential: credential()))
        XCTAssertEqual(store.playlists.map(\.id), [10])
        let started = expectation(description: "Stream request started")
        MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
        MusicFixtureProtocol.responses.withLock { $0 = ["pending"] }
        let request = Task { try await store.stream(songID: 11) }
        await fulfillment(of: [started], timeout: 2)
        await store.invalidate()
        do { _ = try await request.value; XCTFail("Old stream must be cancelled") } catch {}
        MusicFixtureProtocol.started.withLock { $0 = nil }
        MusicFixtureProtocol.responses.withLock { $0 = [#"{"code":200,"playlist":[],"more":false}"#, #"{"code":200,"ids":[22]}"#] }
        await store.activate(try .init(profile: .init(userID: 2, nickname: "Second", avatarURL: nil), credential: credential()))
        XCTAssertEqual(store.userID, 2)
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertEqual(store.likedIDs, [22])
        XCTAssertFalse(store.isLoading)
        await store.invalidate()
    }

    @MainActor func testFailedDetailKeepsPreviouslyLoadedOrder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = makeClient([
            #"{"code":200,"playlist":[],"more":false}"#, #"{"code":200,"ids":[]}"#,
            #"{"code":200,"playlist":{"id":2,"name":"Example","creator":{"userId":1,"nickname":"User"},"trackIds":[{"id":12}],"trackCount":1}}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[],"al":{"name":"Album"},"dt":1000}]}"#,
            #"{"code":500}"#
        ])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()))
        await store.loadPlaylist(id: 2)
        await store.loadPlaylist(id: 2, force: true)
        XCTAssertEqual(store.playlistTracks[2], [12])
        XCTAssertNotNil(store.playlistErrors[2])
        XCTAssertFalse(store.loadingPlaylists.contains(2))
        await store.invalidate()
    }
    @MainActor func testUserPlaylistsMarkOnlyCollectedListsFromOtherPeople() async throws {
        let client = makeClient([#"{"code":200,"playlist":[{"id":3,"name":"Mine","creator":{"userId":1,"nickname":"User"},"trackCount":0,"subscribed":false},{"id":9,"name":"Collected","creator":{"userId":7,"nickname":"Other"},"trackCount":1,"subscribed":true},{"id":2,"name":"Favorites","creator":{"userId":1,"nickname":"User"},"trackCount":0,"specialType":5,"subscribed":true}],"more":false}"#])
        let lists = try await client.playlists(userID: 1, credential: credential())
        XCTAssertEqual(lists.map(\.isSubscribed), [false, true, false])
        XCTAssertTrue(lists[2].isFavorites)
    }

    @MainActor func testPlaylistSubscriptionUsesWebAPI() async throws {
        let client = makeClient([#"{"code":200}"#, #"{"code":200}"#])
        try await client.setPlaylistSubscribed(id: 9, subscribed: true, credential: credential())
        try await client.setPlaylistSubscribed(id: 9, subscribed: false, credential: credential())
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/weapi/playlist/subscribe", "/weapi/playlist/unsubscribe"])
    }

    @MainActor func testSubscriptionRefreshesTheCollectedListAndRejectsAnUnconfirmedWrite() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let collected = #"{"code":200,"playlist":[{"id":9,"name":"Collected","creator":{"userId":7,"nickname":"Other"},"trackCount":1,"subscribed":true}],"more":false}"#
        let client = makeClient([#"{"code":200}"#, collected, #"{"code":301,"msg":"暂时无法收藏"}"#, collected])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
        try await store.setPlaylistSubscribed(id: 9, subscribed: true)
        XCTAssertEqual(store.playlists.map(\.id), [9])
        XCTAssertEqual(store.playlists.first?.isSubscribed, true)
        do {
            try await store.setPlaylistSubscribed(id: 9, subscribed: false)
            XCTFail("Unconfirmed cancellation accepted")
        } catch { XCTAssertEqual(error as? NeteaseWebResponseError, .init(code: 301, message: "暂时无法收藏")) }
        XCTAssertEqual(store.playlists.map(\.id), [9])
        await store.invalidate()
    }

    @MainActor func testPlaylistPaginationUsesLimitRatherThanExtraSystemRowCount() async throws {
        func item(_ id: Int) -> [String: Any] { ["id": id, "name": "List", "creator": ["userId": 1, "nickname": "User"], "trackCount": 0] }
        let first = try JSONSerialization.data(withJSONObject: ["code": 200, "playlist": (0...200).map(item), "more": true])
        let second = try JSONSerialization.data(withJSONObject: ["code": 200, "playlist": [item(200), item(201)], "more": false])
        let client = makeClient([String(decoding: first, as: UTF8.self), String(decoding: second, as: UTF8.self)])
        let lists = try await client.playlists(userID: 1, credential: credential())
        XCTAssertEqual(lists.map(\.id), Array(0...201).map(Int64.init))
        let requests = MusicFixtureProtocol.bodies.withLock { $0 }
        let offsets = try requests.map { body -> Int in
            let frame = try decrypt(String(String(decoding: body, as: UTF8.self).dropFirst(7)))
            let json = try XCTUnwrap(frame.components(separatedBy: "-36cd479b6b5-").dropFirst().first)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            return try XCTUnwrap(fields["offset"] as? Int)
        }
        XCTAssertEqual(offsets, [0, 200])
    }

    @MainActor func testRejectedLikeReadsBackWithoutReportingSuccessOrRetryingWrite() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = makeClient([#"{"code":200,"playlist":[],"more":false}"#, #"{"code":200,"ids":[]}"#, #"{"code":500}"#, #"{"code":200,"ids":[]}"#])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()))
        do { try await store.setLiked(songID: 8, liked: true); XCTFail("Failed write must not appear successful") } catch {}
        XCTAssertFalse(store.likedIDs.contains(8))
        XCTAssertNil(store.likedAt[8])
        let paths = MusicFixtureProtocol.paths.withLock { $0 }
        XCTAssertEqual(paths.filter { $0 == "/eapi/radio/like" }.count, 1)
        XCTAssertEqual(Array(paths.suffix(2)), ["/eapi/radio/like", "/eapi/song/like/get"])
        await store.invalidate()
    }

    func testOnlyTransportAndCancellationErrorsSkipWriteConfirmation() {
        XCTAssertFalse(NeteaseAccountError.shouldReconcileWrite(after: NeteaseAccountError.network(.cannotConnectToHost)))
        XCTAssertFalse(NeteaseAccountError.shouldReconcileWrite(after: CancellationError()))
        XCTAssertTrue(NeteaseAccountError.shouldReconcileWrite(after: URLError(.cannotParseResponse)))
        XCTAssertTrue(NeteaseAccountError.shouldReconcileWrite(after: NeteaseAccountError.server(500)))
    }

    @MainActor func testTransportFailureRollsBackLikeAndSkipsBothConfirmationReads() async throws {
        for (fixture, code) in [("offline", URLError.Code.notConnectedToInternet),
                                ("timeout", .timedOut), ("lostConnection", .networkConnectionLost)] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = NeteaseMusicStore(client: makeClient([fixture, fixture]), directory: folder)
            await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil),
                                           credential: credential()), refresh: false)
            do {
                try await store.setLiked(songID: 8, liked: true)
                XCTFail("Failed like was accepted")
            } catch { XCTAssertEqual((error as? URLError)?.code, code) }
            XCTAssertFalse(store.likedIDs.contains(8))
            XCTAssertNil(store.likedAt[8])
            do {
                try await store.setPlaylistSubscribed(id: 9, subscribed: true)
                XCTFail("Failed subscription was accepted")
            } catch { XCTAssertEqual((error as? URLError)?.code, code) }
            XCTAssertTrue(store.playlists.isEmpty)
            XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/radio/like", "/weapi/playlist/subscribe"])
            await store.invalidate()
        }
    }

    @MainActor func testFailedOrConfirmedLikeDoesNotReplaceAnotherSongCommittedMeanwhile() async throws {
        for confirmed in [false, true] {
            let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let ids = confirmed ? #"{"code":200,"ids":[8]}"# : #"{"code":200,"ids":[]}"#
            let store = NeteaseMusicStore(client: makeClient(["pending", #"{"code":200}"#, ids]), directory: root)
            await store.activate(try .init(profile: .init(userID: 1, nickname: "One", avatarURL: nil),
                                           credential: credential()), refresh: false)
            let started = expectation(description: "First write started")
            MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
            let first = Task { try await store.setLiked(songID: 8, liked: true) }
            await fulfillment(of: [started], timeout: 3)
            try await store.setLiked(songID: 9, liked: true)
            let committedDate = try XCTUnwrap(store.likedAt[9])
            let finish = try XCTUnwrap(MusicFixtureProtocol.pending.withLock { $0.popLast() })
            finish(#"{"code":500}"#)
            switch await first.result {
            case .success: XCTAssertTrue(confirmed)
            case .failure: XCTAssertFalse(confirmed)
            }
            XCTAssertEqual(store.likedIDs, confirmed ? [8, 9] : [9])
            XCTAssertEqual(store.likedAt[9], committedDate)
            await store.waitForCacheWrites()
            await store.invalidate()
            await store.activate(try .init(profile: .init(userID: 1, nickname: "One", avatarURL: nil),
                                           credential: credential()), refresh: false)
            XCTAssertEqual(store.likedIDs, confirmed ? [8, 9] : [9])
            await store.invalidate()
        }
    }

    @MainActor func testOppositeWritesForOneSongKeepLastIntentAndRecoverLastConfirmedValue() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NeteaseMusicStore(client: makeClient(["pending", "offline"]), directory: root)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "One", avatarURL: nil),
                                       credential: credential()), refresh: false)
        let started = expectation(description: "Like started")
        MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
        let first = Task { try await store.setLiked(songID: 8, liked: true) }
        await fulfillment(of: [started], timeout: 3)
        let firstDate = try XCTUnwrap(store.likedAt[8])
        let removed = expectation(description: "Unlike visible while first write is pending")
        store.onChange = { if !store.likedIDs.contains(8) { removed.fulfill() } }
        let second = Task { try await store.setLiked(songID: 8, liked: false) }
        await fulfillment(of: [removed], timeout: 3)
        store.onChange = nil
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/radio/like"])
        let finish = try XCTUnwrap(MusicFixtureProtocol.pending.withLock { $0.popLast() })
        finish(#"{"code":200}"#)
        _ = await first.result
        do { try await second.value; XCTFail("Failed unlike was accepted") } catch {}
        XCTAssertEqual(store.likedIDs, [8])
        XCTAssertEqual(store.likedAt[8], firstDate)
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/radio/like", "/eapi/radio/like"])
        await store.invalidate()
    }

    @MainActor func testLegacyLibrarySummaryOnlyConfirmsTheFavoriteIDsItContains() async throws {
        struct LegacySummary: Encodable, Sendable {
            let playlists: [NeteaseMusicPlaylist]
            let liked: Set<Int64>
            let times: [Int64: Date]
            let favoritesPreview: NeteasePlaylistDetail?
        }
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 3600)
        let cache = NeteasePageCache(directory: root)
        let owner = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "One", avatarURL: nil), credential: credential())
        for stored: Set<Int64> in [[], [8]] {
            let legacy = LegacySummary(playlists: [], liked: stored, times: stored.isEmpty ? [:] : [8: date], favoritesPreview: nil)
            try await cache.save(legacy, scope: "1", key: "library")
            let store = NeteaseMusicStore(client: makeClient([#"{"code":200,"playlist":[],"more":false}"#,
                                                             #"{"code":200,"ids":[]}"#]), directory: root)
            await store.activate(owner, refresh: false)
            XCTAssertNil(store.knownFavorite(songID: 9))
            XCTAssertEqual(store.knownFavorite(songID: 8), stored.isEmpty ? nil : true)
            XCTAssertEqual(store.likedAt[8], stored.isEmpty ? nil : date)
            await store.refresh(force: true)
            XCTAssertEqual(store.knownFavorite(songID: 8), false)
            XCTAssertEqual(store.knownFavorite(songID: 9), false)
            await store.waitForCacheWrites()
            await store.invalidate()
        }
    }

    @MainActor func testPartialFavoriteKnowledgeSurvivesRestartAndClearsOnAccountChange() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NeteaseMusicStore(client: makeClient([#"{"code":200}"#, "offline"]), directory: root)
        let owner = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "One", avatarURL: nil), credential: credential())
        await store.activate(owner, refresh: false)
        XCTAssertNil(store.knownFavorite(songID: 8))
        try await store.setLiked(songID: 8, liked: false)
        do { try await store.setLiked(songID: 9, liked: true); XCTFail("Failed write accepted") } catch {}
        XCTAssertEqual(store.knownFavorite(songID: 8), false)
        XCTAssertNil(store.knownFavorite(songID: 9))
        await store.waitForCacheWrites()
        await store.invalidate()
        await store.activate(owner, refresh: false)
        XCTAssertEqual(store.knownFavorite(songID: 8), false)
        XCTAssertNil(store.knownFavorite(songID: 9))
        await store.activate(try .init(profile: .init(userID: 2, nickname: "Two", avatarURL: nil), credential: credential()),
                             refresh: false)
        XCTAssertNil(store.knownFavorite(songID: 8))
        await store.invalidate()
    }

    @MainActor func testLogoutDrainsQueuedOppositeFavoriteBeforeTheNextAccount() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NeteaseMusicStore(client: makeClient(["pending"]), directory: root)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "One", avatarURL: nil),
                                       credential: credential()), refresh: false)
        let started = expectation(description: "First write is pending")
        MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
        let like = Task { try await store.setLiked(songID: 8, liked: true) }
        await fulfillment(of: [started], timeout: 3)
        let removed = expectation(description: "Opposite intent is visible")
        store.onChange = {
            if store.knownFavorite(songID: 8) == false { removed.fulfill() }
        }
        let unlike = Task { try await store.setLiked(songID: 8, liked: false) }
        await fulfillment(of: [removed], timeout: 3)
        store.onChange = nil
        await store.invalidate()
        for task in [like, unlike] {
            do { try await task.value; XCTFail("Old write succeeded") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/radio/like"])
        await store.activate(try .init(profile: .init(userID: 2, nickname: "Two", avatarURL: nil),
                                       credential: credential()), refresh: false)
        XCTAssertNil(store.knownFavorite(songID: 8))
        await store.invalidate()
    }

    @MainActor func testRefreshKeepsNewerWriteWhileImportingOtherServerLikes() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NeteaseMusicStore(client: makeClient([#"{"code":200,"playlist":[],"more":false}"#, "pending",
                                                         #"{"code":200}"#]), directory: root)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "One", avatarURL: nil),
                                       credential: credential()), refresh: false)
        let started = expectation(description: "Refresh read is pending")
        MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
        let refresh = Task { await store.refresh(force: true) }
        await fulfillment(of: [started], timeout: 3)
        try await store.setLiked(songID: 8, liked: true)
        let finish = try XCTUnwrap(MusicFixtureProtocol.pending.withLock { $0.popLast() })
        finish(#"{"code":200,"ids":[9]}"#)
        await refresh.value
        XCTAssertEqual(store.likedIDs, [8, 9])
        await store.invalidate()
    }

    @MainActor func testOldLikeWriteCannotPublishToNewSession() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = makeClient([#"{"code":200,"playlist":[],"more":false}"#, #"{"code":200,"ids":[]}"#, "pending"])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "First", avatarURL: nil), credential: credential()))
        let started = expectation(description: "Like write in flight")
        MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
        let write = Task { try await store.setLiked(songID: 8, liked: true) }
        await fulfillment(of: [started], timeout: 2)
        await store.invalidate()
        do { try await write.value; XCTFail("Cancelled write succeeded") } catch {}
        MusicFixtureProtocol.started.withLock { $0 = nil }
        MusicFixtureProtocol.responses.withLock { $0 = [#"{"code":200,"playlist":[],"more":false}"#, #"{"code":200,"ids":[9]}"#] }
        await store.activate(try .init(profile: .init(userID: 2, nickname: "Second", avatarURL: nil), credential: credential()))
        XCTAssertEqual(store.likedIDs, [9])
        XCTAssertNil(store.likedAt[8])
        await store.invalidate()
    }

    @MainActor func testOfflineRestoreRetainsCachedLibraryForItsOwner() async throws {
        struct SummaryFixture: Encodable, Sendable {
            let playlists: [NeteaseMusicPlaylist]
            let liked: Set<Int64>
            let times: [Int64: Date]
            let favoritesPreview: NeteasePlaylistDetail?
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cached = SummaryFixture(playlists: [.init(id: 4, title: "Cached", creator: "User", creatorID: 1, artworkURL: nil, trackCount: 0, isFavorites: false)],
                                    liked: [8], times: [:], favoritesPreview: nil)
        try await NeteasePageCache(directory: folder).save(cached, scope: "1", key: "library")
        let store = NeteaseMusicStore(client: makeClient(["offline"]), directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()))
        XCTAssertEqual(store.playlists.map(\.id), [4])
        XCTAssertEqual(store.likedIDs, [8])
        XCTAssertNotNil(store.error)
        await store.invalidate()
        await store.activate(try .init(profile: .init(userID: 2, nickname: "Other", avatarURL: nil), credential: credential()), refresh: false)
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertTrue(store.likedIDs.isEmpty)
        await store.invalidate()
    }

    @MainActor func testLyricsReadDiskOnDemandAndReuseLoadedValue() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = NeteasePageCache(directory: folder)
        try await cache.save(NeteaseMusicLyrics(original: "Before activation", translation: ""), scope: "1", key: "lyrics:12")
        let store = NeteaseMusicStore(client: makeClient([]), directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()), refresh: false)

        try await cache.save(NeteaseMusicLyrics(original: "Requested lyrics", translation: "Translation"), scope: "1", key: "lyrics:12")
        let loaded = try await store.lyrics(songID: 12)
        XCTAssertEqual(loaded.original, "Requested lyrics")
        XCTAssertEqual(loaded.translation, "Translation")
        try await cache.remove(scope: "1", key: "lyrics:12")
        let repeated = try await store.lyrics(songID: 12)
        XCTAssertEqual(repeated.original, loaded.original)
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await store.invalidate()
    }

    @MainActor func testOlderLibrarySummaryRestoresFavoritesPreviewWithoutOtherPlaylists() async throws {
        struct OlderSummary: Encodable, Sendable {
            let playlists: [NeteaseMusicPlaylist]
            let liked: Set<Int64>
            let times: [Int64: Date]
            let legacyArtwork: [String: String]
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let favorites = NeteaseMusicPlaylist(id: 2, title: "Favorites", creator: "User", creatorID: 1, artworkURL: nil, trackCount: 101, isFavorites: true)
        let other = NeteaseMusicPlaylist(id: 3, title: "Other", creator: "User", creatorID: 1, artworkURL: nil, trackCount: 101, isFavorites: false)
        let songs = (1...101).map { NeteaseMusicSong(id: Int64($0), title: "Song \($0)", artist: "Artist", album: "Album", artworkURL: nil, duration: 60, unavailable: false) }
        let cache = NeteasePageCache(directory: folder)
        try await cache.save(OlderSummary(playlists: [favorites, other], liked: Set(songs.map(\.id)), times: [:], legacyArtwork: [:]), scope: "1", key: "library")
        for playlist in [favorites, other] {
            try await cache.save(NeteasePlaylistDetail(playlist: playlist, songs: songs, addedTimes: [:]), scope: "1", key: "playlist:\(playlist.id)")
        }
        let store = NeteaseMusicStore(client: makeClient([]), directory: folder)
        let saved = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential())
        await store.activate(saved, refresh: false)
        XCTAssertEqual(store.playlistTracks[2]?.count, 100)
        XCTAssertNil(store.playlistTracks[3])
        XCTAssertEqual(store.songs.count, 100)
        await store.waitForCacheWrites()
        await store.invalidate()

        try await cache.remove(scope: "1", key: "playlist:2")
        await store.activate(saved, refresh: false)
        XCTAssertEqual(store.playlistTracks[2]?.count, 100)
        XCTAssertEqual(store.playlistTotalCount(id: 2), 101)
        XCTAssertTrue(store.hasMorePlaylist(id: 2))
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await store.invalidate()
    }

    @MainActor func testCancelledFavoritesPreviewRestorationRemainsRetryableForSameAccount() async throws {
        struct LegacySummary: Encodable, Sendable {
            let playlists: [NeteaseMusicPlaylist]
            let liked: Set<Int64>
            let times: [Int64: Date]
        }
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let favorites = NeteaseMusicPlaylist(id: 2, title: "Favorites", creator: "User", creatorID: 1,
                                             artworkURL: nil, trackCount: 1, isFavorites: true)
        let song = NeteaseMusicSong(id: 8, title: "Song", artist: "Artist", album: "Album",
                                    artworkURL: nil, duration: 60)
        let cache = NeteasePageCache(directory: folder)
        try await cache.save(LegacySummary(playlists: [favorites], liked: [song.id], times: [:]),
                             scope: "1", key: "library")
        try await cache.save(NeteasePlaylistDetail(playlist: favorites, songs: [song], addedTimes: [:]),
                             scope: "1", key: "playlist:2")
        let store = NeteaseMusicStore(client: makeClient([]), directory: folder)
        let saved = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "User", avatarURL: nil),
                                            credential: credential())

        withObservationTracking { _ = store.playlists } onChange: {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let activation = Task { await store.activate(saved, refresh: false) }
        await activation.value
        XCTAssertTrue(activation.isCancelled)
        XCTAssertEqual(store.playlists.map(\.id), [favorites.id])
        XCTAssertNil(store.playlistTracks[favorites.id])

        await store.activate(saved, refresh: false)
        XCTAssertEqual(store.playlistTracks[favorites.id], [song.id])
        XCTAssertEqual(store.songs[song.id], song)
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await store.invalidate()
    }

    @MainActor func testLazyLyricsCacheIsAccountScopedAndPersistsNetworkMiss() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = NeteasePageCache(directory: folder)
        try await cache.save(NeteaseMusicLyrics(original: "First owner", translation: ""), scope: "1", key: "lyrics:12")
        try await cache.save(NeteaseMusicLyrics(original: "Second owner", translation: ""), scope: "2", key: "lyrics:12")
        let store = NeteaseMusicStore(client: makeClient([#"{"code":200,"lrc":{"lyric":"Network lyrics"},"tlyric":{"lyric":"Network translation"}}"#]), directory: folder)
        for owner in 1...2 {
            await store.activate(try .init(profile: .init(userID: Int64(owner), nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
            let lyrics = try await store.lyrics(songID: 12)
            XCTAssertEqual(lyrics.original, owner == 1 ? "First owner" : "Second owner")
        }
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await store.activate(try .init(profile: .init(userID: 3, nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
        let lyrics = try await store.lyrics(songID: 12)
        XCTAssertEqual(lyrics.original, "Network lyrics")
        await store.waitForCacheWrites()
        let persisted = try await cache.load(NeteaseMusicLyrics.self, scope: "3", key: "lyrics:12")
        XCTAssertEqual(persisted?.translation, "Network translation")
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0.count }, 1)
        await store.invalidate()
    }

    @MainActor func testAdoptedPlaylistCacheRequiresCurrentOwnerAndSession() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NeteaseMusicStore(client: makeClient([]), directory: folder)
        let initial = store.sessionRevision
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
        let revision = store.sessionRevision
        let playlist = NeteaseMusicPlaylist(id: 2, title: "Retained home playlist", creator: "Creator", creatorID: 7, artworkURL: nil, trackCount: 1, isFavorites: false)
        let song = NeteaseMusicSong(id: 12, title: "Cached", artist: "Artist", album: "Album", artworkURL: nil, duration: 60, unavailable: false)
        let detail = NeteasePlaylistDetail(playlist: playlist, songs: [song], addedTimes: [:])
        store.adoptCachedPlaylist(detail, ownerID: 2, revision: revision)
        store.adoptCachedPlaylist(detail, ownerID: 1, revision: initial)
        XCTAssertNil(store.playlistTracks[2])
        store.adoptCachedPlaylist(detail, ownerID: 1, revision: revision)
        let complete = await store.completePlaylist(id: 2)
        XCTAssertTrue(complete)
        XCTAssertEqual(store.playlistTracks[2], [12])
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await store.activate(try .init(profile: .init(userID: 2, nickname: "Other", avatarURL: nil), credential: credential()), refresh: false)
        store.adoptCachedPlaylist(detail, ownerID: 1, revision: revision)
        XCTAssertNil(store.playlistTracks[2])
        await store.invalidate()
    }

    @MainActor func testRestoringReferencedSongsReadsOnlyCurrentOwnerWithoutHydratingPlaylists() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = NeteasePageCache(directory: folder)
        let playlist = NeteaseMusicPlaylist(id: 2, title: "Cached", creator: "Creator", creatorID: 7, artworkURL: nil, trackCount: 2, isFavorites: false)
        for owner in 1...2 {
            let songs = [12, 13].map { NeteaseMusicSong(id: Int64($0), title: "Owner \(owner)", artist: "Artist", album: "Album", artworkURL: nil, duration: 60, unavailable: false) }
            try await cache.save(NeteasePlaylistDetail(playlist: playlist, songs: songs, addedTimes: [:]), scope: String(owner), key: "playlist:2")
        }
        let store = NeteaseMusicStore(client: makeClient([]), directory: folder)
        for owner in 1...2 {
            await store.activate(try .init(profile: .init(userID: Int64(owner), nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
            let songs = await store.restoreCachedSongs(ids: [12, 99])
            XCTAssertEqual(songs.map(\.id), [12])
            XCTAssertEqual(songs.first?.title, "Owner \(owner)")
            XCTAssertTrue(store.songs.isEmpty)
            XCTAssertTrue(store.playlistTracks.isEmpty)
        }
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await store.invalidate()
        let signedOut = await store.restoreCachedSongs(ids: [12])
        XCTAssertTrue(signedOut.isEmpty)
    }

    @MainActor func testReferencedMetadataRestoresOldQueueAndMixedPlaylistWithoutPublishingCatalog() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let local = LibrarySongItem(id: "local.wav", title: "Local", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        LocalLibrary.songLibrary.replace([local])
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: folder)
        }
        let cache = NeteasePageCache(directory: folder)
        let playlist = NeteaseMusicPlaylist(id: 2, title: "Cached", creator: "Creator", creatorID: 7, artworkURL: nil, trackCount: 1, isFavorites: false)
        let remote = URL(string: "https://fixture.test/referenced-artwork.jpg")!
        let (images, cover, artworkSession) = try await cachedArtworkFixture(directory: folder.appendingPathComponent("Artwork"), remote: remote)
        defer { artworkSession.invalidateAndCancel() }
        let cached = NeteaseMusicSong(id: 12, title: "Recovered title", artist: "Artist", album: "Album", artworkURL: remote, duration: 60, unavailable: false)
        try await cache.save(NeteasePlaylistDetail(playlist: playlist, songs: [cached], addedTimes: [:]), scope: "1", key: "playlist:2")
        let store = NeteaseMusicStore(client: makeClient([]), directory: folder, artworkCache: images)
        let saved = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential())
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in XCTFail("Cache restoration must not use network"); return saved.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, music: store)
        await account.restoreCachedContent()
        let queue = NowPlayingModel.SavedQueue(ids: ["netease:1:12", local.id], index: 0, elapsed: 4, repeatMode: .all, shuffled: false)
        player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: folder.appendingPathComponent("playback.json"))
        XCTAssertTrue(player.restoreQueue(songs: [local], restoredState: .success(queue)))
        XCTAssertEqual(player.queue.map(\.id), queue.ids)
        XCTAssertEqual(player.elapsed, 4)
        player.restoreOnlineIdentity(ownerID: "1")
        let library = PlaylistLibrary(playlists: [])
        library.configurePersistence(url: folder.appendingPathComponent("playlists.json"), songs: [local])
        let id = try XCTUnwrap(library.createPlaylist(named: "Mixed", artwork: .playlist, in: nil)).id
        await library.flushPersistence()
        XCTAssertEqual(library.addSongs([.unavailable("netease:1:12"), local], to: id), 2)
        await library.flushPersistence()
        library.restoreOnlineIdentity(ownerID: "1")

        await OnlineMusicIntegration(account: account).restoreReferencedMetadata(player: player, playlistLibrary: library)
        XCTAssertEqual(player.current.title, "Recovered title")
        XCTAssertEqual(player.current.artworkURL, cover)
        XCTAssertEqual(player.elapsed, 4)
        XCTAssertTrue(player.unavailableIDs.isEmpty)
        XCTAssertEqual(library.songs(in: id).map(\.title), ["Recovered title", "Local"])
        XCTAssertTrue(store.songs.isEmpty)
        XCTAssertTrue(store.playlistTracks.isEmpty)
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await player.flushQueuePersistence()
        await store.invalidate()
    }

    @MainActor func testReferencedMetadataReplacesMissingArtworkFileInKnownQueueAndLocalPlaylist() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let remote = URL(string: "https://fixture.test/known-artwork.jpg")!
        let (images, cover, artworkSession) = try await cachedArtworkFixture(directory: folder.appendingPathComponent("Artwork"), remote: remote)
        defer { artworkSession.invalidateAndCancel() }
        let cached = NeteaseMusicSong(id: 12, title: "Known song", artist: "Artist", album: "Album", artworkURL: remote, duration: 60, unavailable: false)
        let playlist = NeteaseMusicPlaylist(id: 2, title: "Cached", creator: "Creator", creatorID: 1, artworkURL: nil, trackCount: 1, isFavorites: false)
        try await NeteasePageCache(directory: folder).save(NeteasePlaylistDetail(playlist: playlist, songs: [cached], addedTimes: [:]), scope: "1", key: "playlist:2")
        let store = NeteaseMusicStore(client: makeClient([]), directory: folder, artworkCache: images)
        let saved = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential())
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in XCTFail("Cached artwork restoration must keep the network idle"); return saved.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, music: store)
        await account.restoreCachedContent()
        let missing = folder.appendingPathComponent("removed.image")
        let snapshot = LibrarySongItem(id: "netease:1:12", title: "Known song", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 0, artwork: .file(missing), artworkURL: missing, duration: 60)
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: folder.appendingPathComponent("playback.json"))
        let entries = [UUID(), UUID()]
        let queue = NowPlayingModel.SavedQueue(ids: [snapshot.id, snapshot.id], index: 1, elapsed: 14, repeatMode: .all,
            shuffled: false, entryIDs: entries, songs: [PlaybackSongSnapshot(snapshot)])
        XCTAssertTrue(player.restoreQueue(songs: [], restoredState: .success(queue)))
        player.restoreOnlineIdentity(ownerID: "1")
        let library = PlaylistLibrary(playlists: [])
        library.restoreOnlineIdentity(ownerID: "1")
        let retained = try XCTUnwrap(library.createPlaylist(named: "Retained", artwork: .playlist, in: nil))
        XCTAssertEqual(library.addSongs([snapshot], to: retained.id), 1)

        await OnlineMusicIntegration(account: account).restoreReferencedMetadata(player: player, playlistLibrary: library)

        XCTAssertEqual(player.queue.map(\.artworkURL), [cover, cover])
        XCTAssertEqual(library.songs(in: retained.id).first?.artworkURL, cover)
        XCTAssertEqual(player.entryIDs, entries)
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.elapsed, 14)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(store.songs.isEmpty)
        XCTAssertTrue(MusicFixtureProtocol.paths.withLock { $0.isEmpty })
        await player.flushQueuePersistence()
        await store.invalidate()
    }

    @MainActor func testCancelledCandidateSaveRestoresCredentialAndMusicOwner() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let music = NeteaseMusicStore(client: makeClient([#"{"code":200,"playlist":[],"more":false}"#, #"{"code":200,"ids":[11]}"#]), directory: folder)
        let first = NeteaseProfile(userID: 1, nickname: "First", avatarURL: nil)
        let second = NeteaseProfile(userID: 2, nickname: "Second", avatarURL: nil)
        let firstCredential = try credential()
        var saved: NeteaseSavedSession? = .init(profile: first, credential: firstCredential)
        var login: Task<Void, Error>?
        let account = NeteaseAccount(readSession: { saved }, saveSession: { candidate in
            saved = candidate
            if candidate.profile.userID == 2 { login?.cancel() }
        }, deleteSession: { saved = nil }, validateCredential: { $0 == firstCredential ? first : second },
           cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, music: music)
        await account.restore()
        XCTAssertEqual(music.userID, 1)
        let candidate = try NeteaseCredential(musicU: "candidate")
        login = Task { try await account.completeLogin(credential: candidate) }
        do { try await login?.value; XCTFail("Cancelled candidate published") } catch {}
        XCTAssertEqual(saved?.profile.userID, 1)
        XCTAssertEqual(account.profile?.userID, 1)
        XCTAssertEqual(music.userID, 1)
        await music.invalidate()
    }

    @MainActor func testConcurrentDetailConsumersWaitForOneRequest() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = makeClient([#"{"code":200,"playlist":[],"more":false}"#, #"{"code":200,"ids":[]}"#, "pending"])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()))
        let started = expectation(description: "Detail started")
        MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
        let first = Task { await store.loadPlaylist(id: 2) }
        await fulfillment(of: [started], timeout: 2)
        let joined = expectation(description: "Second consumer joined")
        var secondReturned = false
        let second = Task { joined.fulfill(); await store.loadPlaylist(id: 2); secondReturned = true }
        await fulfillment(of: [joined], timeout: 2)
        XCTAssertFalse(secondReturned)
        first.cancel()
        let requests = MusicFixtureProtocol.pending.withLock { values in let result = values; values = []; return result }
        XCTAssertEqual(requests.count, 1)
        for request in requests {
            request(#"{"code":200,"playlist":{"id":2,"name":"Loaded","creator":{"userId":1,"nickname":"User"},"trackCount":0,"trackIds":[]}}"#)
        }
        await first.value; await second.value
        XCTAssertEqual(store.playlistTracks[2], [])
        XCTAssertTrue(secondReturned)
        XCTAssertNil(store.playlistErrors[2])
        MusicFixtureProtocol.started.withLock { $0 = nil }
        await store.invalidate()
    }

    @MainActor func testCancelledCompletionConsumerDoesNotCancelReplacementConsumer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ids = (1...101).map(Int64.init)
        let client = makeClient([try playlistResponse(ids: ids, embedded: Array(ids.prefix(100))), "pending"])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
        await store.loadPlaylist(id: 2)
        let started = expectation(description: "Complete queue request started")
        MusicFixtureProtocol.started.withLock { $0 = { started.fulfill() } }
        let first = Task { await store.completePlaylist(id: 2) }
        await fulfillment(of: [started], timeout: 2)
        first.cancel()
        let joined = expectation(description: "Replacement query joined completion")
        let replacement = Task { joined.fulfill(); return await store.completePlaylist(id: 2) }
        await fulfillment(of: [joined], timeout: 2)
        let pending = MusicFixtureProtocol.pending.withLock { values in let result = values; values = []; return result }
        XCTAssertEqual(pending.count, 1)
        let response = try songsResponse([101])
        for request in pending { request(response) }
        let cancelledResult = await first.value
        let replacementResult = await replacement.value
        XCTAssertFalse(cancelledResult)
        XCTAssertTrue(replacementResult)
        XCTAssertEqual(store.playlistTracks[2], ids)
        XCTAssertFalse(store.hasMorePlaylist(id: 2))
        XCTAssertNil(store.playlistErrors[2])
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0.filter { $0 == "/eapi/v3/song/detail" }.count }, 1)
        MusicFixtureProtocol.started.withLock { $0 = nil }
        await store.invalidate()
    }

    @MainActor func testPlaylistRetryResumesFailedCompletionDespiteFreshFirstPage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ids = (1...101).map(Int64.init)
        let client = makeClient([try playlistResponse(ids: ids, embedded: Array(ids.prefix(100))), #"{"code":500}"#, try songsResponse([101])])
        let store = NeteaseMusicStore(client: client, directory: folder)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
        await store.loadPlaylist(id: 2)
        let completed = await store.completePlaylist(id: 2)
        XCTAssertFalse(completed)
        XCTAssertEqual(store.playlistTracks[2]?.count, 100)
        XCTAssertNotNil(store.playlistErrors[2])
        await store.loadPlaylist(id: 2)
        XCTAssertEqual(store.playlistTracks[2], ids)
        XCTAssertFalse(store.hasMorePlaylist(id: 2))
        XCTAssertNil(store.playlistErrors[2])
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/v6/playlist/detail", "/eapi/v3/song/detail", "/eapi/v3/song/detail"])
        await store.invalidate()
    }

    @MainActor func testGatewayTimeoutReadsBackCreatedPlaylistWithoutResendingCreate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let readback = #"{"code":200,"playlist":[{"id":42,"name":"Mix","creator":{"userId":1,"nickname":"User"},"trackCount":0}],"more":false}"#
        let store = NeteaseMusicStore(client: makeClient(["gateway-timeout", readback]), directory: directory)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil),
                                       credential: credential()), refresh: false)
        do {
            _ = try await store.createAccountPlaylist(name: "Mix", isPublic: false, creatorName: "User")
            XCTFail("The list alone cannot identify the result of this request")
        } catch PlaylistWriteFailure.creationUnconfirmed {}
        XCTAssertEqual(store.playlists.map(\.id), [42])
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/weapi/playlist/create", "/eapi/user/playlist"])
        await store.invalidate()
    }

    @MainActor func testExplicitCreationRejectionAllowsCorrectedRetryWithoutReadback() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NeteaseMusicStore(client: makeClient([#"{"code":400,"msg":"名称不可用"}"#, #"{"code":200,"id":42}"#]),
                                     directory: directory)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil),
                                       credential: credential()), refresh: false)
        do {
            _ = try await store.createAccountPlaylist(name: "Mix", isPublic: false, creatorName: "User")
            XCTFail("An explicit rejection should reach the form")
        } catch let error as NeteaseWebResponseError { XCTAssertEqual(error.code, 400) }
        let id = try await store.createAccountPlaylist(name: "Edited", isPublic: false, creatorName: "User")
        XCTAssertEqual(id, 42)
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, Array(repeating: "/weapi/playlist/create", count: 2))
        await store.invalidate()
    }

    @MainActor func testAccountPlaylistPartialSaveRetriesWithoutCreatingAnotherPlaylist() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let detail = #"{"code":200,"playlist":{"id":2,"name":"Mix","creator":{"userId":1,"nickname":"User"},"trackCount":0,"trackIds":[],"specialType":0,"privacy":10}}"#
        let store = NeteaseMusicStore(client: makeClient([#"{"code":200,"id":2}"#, detail,
            #"{"code":500}"#, detail, detail, #"{"code":200}"#,
            detail.replacingOccurrences(of: "\"privacy\":10", with: "\"privacy\":0")]), directory: root)
        await store.activate(try .init(profile: .init(userID: 1, nickname: "User", avatarURL: nil), credential: credential()), refresh: false)
        let id = try await store.createAccountPlaylist(name: "Mix", isPublic: false, creatorName: "User")
        XCTAssertEqual(id, 2)
        do { try await store.changeAccountPlaylist(id, change: .publish); XCTFail("Rejected write succeeded") }
        catch { XCTAssertEqual(store.playlists.first?.privacy, 10) }
        try await store.changeAccountPlaylist(id, change: .publish)
        XCTAssertEqual(store.playlists.first?.privacy, 0)
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0.filter { $0.hasSuffix("/playlist/create") }.count }, 1)
        await store.invalidate()
    }

    @MainActor func testAccountTrackEditRejectsStaleOrForeignOrdersBeforeWriting() async throws {
        let ids = (1...250).map(Int64.init)
        let fixture = try playlistResponse(ids: ids, embedded: []).replacingOccurrences(of: "\"trackCount\":", with: "\"specialType\":0,\"trackCount\":")
        for (owner, original) in [(Int64(1), Array(ids.prefix(100))), (Int64(2), ids)] {
            let client = makeClient([fixture])
            do {
                _ = try await client.write(.tracks(.edit(original: original, desired: Array(original.reversed()))),
                    id: 2, owner: owner, credential: credential())
                XCTFail("Unexpected remote write")
            } catch { XCTAssertTrue(error is PlaylistWriteFailure) }
            XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/eapi/v6/playlist/detail"])
        }
        let desired = try NeteaseTrackChange.prepend([3, 300, 301, 300]).order(from: ids)
        XCTAssertEqual(desired, [300, 301] + ids)
    }

    @MainActor func testCoverWritesUseUploadTokenAndVerifyServerImageID() async throws {
        let detail = #"{"code":200,"playlist":{"id":2,"name":"Mix","creator":{"userId":1,"nickname":"User"},"trackCount":0,"trackIds":[],"specialType":0,"coverImgId":72}}"#
        for number in [#""72""#, "72"] {
            let token = #"{"code":200,"result":{"objectKey":"fixture.jpg","token":"test-upload-token","docId":\#(number)}}"#
            let client = makeClient([detail, token, #"{"code":200}"#, #"{"code":200}"#, detail])
            let verified = try await client.write(.cover(Data([0xff, 0xd8])), id: 2, owner: 1, credential: credential())
            XCTAssertEqual(verified?.playlist.coverID, 72)
            let upload = try XCTUnwrap(MusicFixtureProtocol.requests.withLock { $0.first { $0.url?.host == "nosup-hz1.127.net" } })
            XCTAssertNil(upload.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(upload.value(forHTTPHeaderField: "x-nos-token"), "test-upload-token")
        }
    }

    @MainActor func testMixedPlaylistAdditionRetriesOnlyLocalPositionsAfterWriteFailure() async throws {
        try await exercisePartialMixedEdit(reordering: false)
    }

    @MainActor func testMixedPlaylistReorderRetriesOnlyLocalPositionsAfterWriteFailure() async throws {
        try await exercisePartialMixedEdit(reordering: true)
    }

    @MainActor func testConflictedAdditionStaysBlockedUntilOpenedAsNewDraft() async throws {
        try await exercisePartialMixedEdit(reordering: false, retry: .remoteConflict)
    }

    @MainActor func testPartialMixedEditRejectsConcurrentRemoteChange() async throws {
        try await exercisePartialMixedEdit(reordering: true, retry: .remoteConflict)
    }

    @MainActor func testPartialMixedEditCannotResumeAfterAccountChange() async throws {
        try await exercisePartialMixedEdit(reordering: false, retry: .accountSwitch)
    }

    @MainActor func testPartialMixedEditPreservesNewLocalPositions() async throws {
        try await exercisePartialMixedEdit(reordering: true, retry: .localConflict)
    }

    private enum MixedEditRetry { case unchanged, remoteConflict, localConflict, accountSwitch }

    @MainActor private func exercisePartialMixedEdit(reordering: Bool, retry: MixedEditRetry = .unchanged) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "Test", avatarURL: nil), credential: credential())
        let initial: [Int64] = reordering ? [11, 22] : [11]
        func detail(_ ids: [Int64]) throws -> String {
            try playlistResponse(ids: ids, embedded: ids)
                .replacingOccurrences(of: "\"trackCount\":", with: "\"specialType\":0,\"trackCount\":")
        }
        let before = try detail(initial), after = try detail([22, 11])
        var responses = [#"{"code":200,"id":2}"#, before, before, #"{"code":200}"#]
        if !reordering { responses.append(after) }
        responses.append(after)
        responses.append(retry == .remoteConflict ? try detail([33, 22, 11]) : after)
        let store = NeteaseMusicStore(client: makeClient(responses), directory: root)
        let account = NeteaseAccount(readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
            clearAvatarCache: {}, music: store)
        await account.restoreCachedContent()
        let container = AppContainer()
        let library = container.playlistLibrary
        let writer = OnlineLibraryIntegration(account: account, container: container)
        writer.connect()
        XCTAssertTrue(library.configurePersistence(url: root.appendingPathComponent("playlists.json"), songs: []))
        let route = try await writer.createAccountPlaylist(title: "Test", isPublic: false, folderID: nil)
        await store.loadPlaylist(id: 2, force: true)
        XCTAssertEqual(store.fullTrackIDs(2), initial)
        var item = LibraryPlaylistItem(id: route, title: "Test", artwork: .playlist, sourceOwnerID: "1")
        item.isAccountEditable = true
        let a = LibrarySongItem.unavailable("netease:1:11"), b = LibrarySongItem.unavailable("netease:1:22")
        let local = LibrarySongItem.unavailable("L.m4a")
        container.songLibrary.replace([local])
        library.replaceOnlinePlaylists(items: [item], songs: [route: reordering ? [a, b] : [a]], ownerID: "1")
        let baseline = reordering ? [PlaylistLocalTrack(id: local.id, before: nil)] : []
        try await library.saveLocalTracks(baseline, in: route)
        let prefs = try XCTUnwrap(library.onlinePreferencesURL)
        try FileManager.default.removeItem(at: prefs)
        try FileManager.default.createDirectory(at: prefs, withIntermediateDirectories: false)

        let draft = AccountPlaylistDraft()
        let change: AccountPlaylistEdit = reordering
            ? .order(original: [a.id, b.id, local.id], tracks: [b, local, a]) : .add([b, local])
        do {
            try await writer.apply(change, to: route, draft: draft)
            XCTFail("The local positions could not be written")
        } catch { XCTAssertNotNil(library.persistenceFailures[prefs]) }
        XCTAssertEqual(store.fullTrackIDs(2), [22, 11])
        XCTAssertEqual(library.onlinePreferences[route]?.localTracks ?? [], baseline)
        try FileManager.default.removeItem(at: prefs)
        var positionsAfterConflict = baseline
        if retry == .localConflict {
            positionsAfterConflict = [PlaylistLocalTrack(id: local.id, before: b.id)]
            try await library.saveLocalTracks(positionsAfterConflict, in: route)
        }
        if retry == .accountSwitch {
            positionsAfterConflict = []
            await store.activate(try .init(profile: .init(userID: 2, nickname: "Other", avatarURL: nil),
                                           credential: credential()), refresh: false)
        }
        if retry != .unchanged {
            do { try await writer.apply(change, to: route, draft: draft); XCTFail("Conflicting retry succeeded") }
            catch { XCTAssertTrue(error is PlaylistWriteFailure || error is CancellationError) }
            XCTAssertEqual(library.onlinePreferences[route]?.localTracks ?? [], positionsAfterConflict)
            if retry == .remoteConflict && !reordering {
                do { try await writer.apply(change, to: route, draft: draft); XCTFail("Stale draft bypassed the conflict") }
                catch { XCTAssertTrue(error is PlaylistWriteFailure) }
                XCTAssertEqual(library.onlinePreferences[route]?.localTracks ?? [], positionsAfterConflict)
                let added = try await writer.apply(change, to: route, draft: AccountPlaylistDraft())
                XCTAssertEqual(added, 1)
                let reopened = try await writer.editingTracks(in: route)
                XCTAssertEqual(reopened.map(\.id), [local.id, "netease:1:33", b.id, a.id])
                do { try await writer.apply(change, to: route, draft: draft); XCTFail("Another edit revived the stale draft") }
                catch { XCTAssertTrue(error is PlaylistWriteFailure) }
            }
        } else {
            let count = try await writer.apply(change, to: route, draft: draft)
            XCTAssertEqual(count, reordering ? 0 : 2)
            let saved = try await writer.editingTracks(in: route)
            XCTAssertEqual(saved.map(\.id), [b.id, local.id, a.id])
        }
        let requests = MusicFixtureProtocol.paths.withLock { $0 }
        XCTAssertEqual(requests.filter { $0.hasSuffix("/playlist/manipulate/tracks") }.count, 1)
        XCTAssertEqual(requests.filter { $0.hasSuffix("/v6/playlist/detail") }.count,
                       (reordering ? 3 : 4) + (retry == .accountSwitch ? 0 : 1))
        await store.invalidate()
        await library.flushPersistence()
    }

    @MainActor func testDeviceOnlyPlaylistEditsNeedNoNetworkAndRejectEndedSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "Test", avatarURL: nil), credential: credential())
        let store = NeteaseMusicStore(client: makeClient([#"{"code":200,"playlist":{"id":42}}"#]), directory: root)
        let account = NeteaseAccount(readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
            clearAvatarCache: {}, music: store)
        await account.restoreCachedContent()
        let container = AppContainer()
        let writer = OnlineLibraryIntegration(account: account, container: container)
        writer.connect()
        let library = container.playlistLibrary
        XCTAssertTrue(library.configurePersistence(url: root.appendingPathComponent("playlists.json"), songs: []))
        let route = try await writer.createAccountPlaylist(title: "Test", isPublic: false, folderID: nil)
        var item = LibraryPlaylistItem(id: route, title: "Test", artwork: .playlist, sourceOwnerID: "1")
        item.isAccountEditable = true
        library.replaceOnlinePlaylists(items: [item], songs: [route: []], ownerID: "1")
        let files = ["one.m4a", "two.m4a"].map(LibrarySongItem.unavailable)
        container.songLibrary.replace(files)
        let added = try await writer.apply(.add(files), to: route)
        XCTAssertEqual(added, 2)
        let reversed = Array(files.reversed())
        try await writer.apply(.order(original: files.map(\.id), tracks: reversed), to: route)
        XCTAssertEqual(library.songs(in: route).map(\.id), reversed.map(\.id))
        try await writer.apply(.remove(files[0].id), to: route)
        XCTAssertEqual(library.songs(in: route).map(\.id), [files[1].id])
        XCTAssertEqual(MusicFixtureProtocol.paths.withLock { $0 }, ["/weapi/playlist/create"])
        await store.invalidate()
        do { try await writer.apply(.add(files), to: route); XCTFail("Old session edited a playlist") }
        catch { XCTAssertTrue(library.songs(in: route).isEmpty) }
        await library.flushPersistence()
    }

    @MainActor private func cachedArtworkFixture(directory: URL, remote: URL) async throws -> (NeteaseArtworkCache, URL, URLSession) {
        MusicFixtureProtocol.responses.withLock { $0 = ["cached artwork"] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MusicFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        let cache = NeteaseArtworkCache(directory: directory, session: session)
        do { return (cache, try await cache.imageURL(for: remote, scope: "1"), session) }
        catch { session.invalidateAndCancel(); throw error }
    }

    @MainActor private func makeClient(_ responses: [String]) -> NeteaseMusicClient {
        MusicFixtureProtocol.responses.withLock { $0 = responses }
        MusicFixtureProtocol.pending.withLock { $0 = [] }
        MusicFixtureProtocol.bodies.withLock { $0 = [] }
        MusicFixtureProtocol.requests.withLock { $0 = [] }
        MusicFixtureProtocol.paths.withLock { $0 = [] }
        MusicFixtureProtocol.started.withLock { $0 = nil }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [MusicFixtureProtocol.self]
        return NeteaseMusicClient(transport: NeteaseAccountClient(session: URLSession(configuration: configuration)))
    }
    private func playlistResponse(ids: [Int64], embedded: [Int64]) throws -> String {
        let playlist: [String: Any] = ["id": 2, "name": "List", "creator": ["userId": 1, "nickname": "User"],
                                      "trackCount": ids.count, "trackIds": ids.map { ["id": $0, "at": $0 * 1000] },
                                      "tracks": embedded.map(songJSON)]
        return String(decoding: try JSONSerialization.data(withJSONObject: ["code": 200, "playlist": playlist]), as: UTF8.self)
    }

    private func songsResponse(_ ids: some Sequence<Int64>) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["code": 200, "songs": ids.map(songJSON)]), as: UTF8.self)
    }

    private func songJSON(_ id: Int64) -> [String: Any] {
        ["id": id, "name": "Song \(id)", "ar": [["id": 1, "name": "Artist"]], "al": ["name": "Album"], "dt": 60000]
    }

    private func requestedSongIDs() throws -> [[Int64]] {
        let paths = MusicFixtureProtocol.paths.withLock { $0 }
        let bodies = MusicFixtureProtocol.bodies.withLock { $0 }
        return try zip(paths, bodies).compactMap { path, body in
            guard path == "/eapi/v3/song/detail" else { return nil }
            let frame = try decrypt(String(String(decoding: body, as: UTF8.self).dropFirst(7)))
            let json = try XCTUnwrap(frame.components(separatedBy: "-36cd479b6b5-").dropFirst().first)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            let encoded = try XCTUnwrap(fields["c"] as? String)
            let ids = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [[String: Int64]])
            return try ids.map { try XCTUnwrap($0["id"]) }
        }
    }

    private func decrypt(_ hex: String) throws -> String {
        let bytes = Array(hex.utf8)
        let data = Data(stride(from: 0, to: bytes.count, by: 2).map {
            UInt8(String(bytes: bytes[$0..<$0 + 2], encoding: .utf8)!, radix: 16)!
        })
        let key = "e82ckenh8dichen8"
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = output.count
        var length = 0
        let status = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                key.withCString { key in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode), key, kCCKeySizeAES128, nil,
                            source.baseAddress, data.count, destination.baseAddress, capacity, &length)
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        output.count = length
        return try XCTUnwrap(String(data: output, encoding: .utf8))
    }
    private func credential() throws -> NeteaseCredential { try .init(musicU: "test-fixture") }
}
private final class MusicFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[URLRequest]>([])
    static let pending = Mutex<[@Sendable (String) -> Void]>([])
    static let bodies = Mutex<[Data]>([])
    static let paths = Mutex<[String]>([])
    static let responses = Mutex<[String]>([])
    static let started = Mutex<(@Sendable () -> Void)?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                body.append(contentsOf: bytes.prefix(count))
            }
        }
        Self.bodies.withLock { $0.append(body) }
        Self.paths.withLock { $0.append(request.url?.path ?? "") }
        let response = Self.responses.withLock { responses in
            guard let first = responses.first else { return #"{"code":500}"# }
            let path = request.url?.path ?? ""
            if ["/eapi/user/playlist", "/eapi/song/like/get"].contains(path),
               let firstPath = Self.refreshPath(for: first), firstPath != path,
               let index = responses.firstIndex(where: { Self.refreshPath(for: $0).map { $0 == path } ?? true }) {
                return responses.remove(at: index)
            }
            return responses.removeFirst()
        }
        if response == "offline" { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        if let code: URLError.Code = ["tls": .secureConnectionFailed, "certificate": .serverCertificateUntrusted,
                                      "timeout": .timedOut, "lostConnection": .networkConnectionLost, "cancelled": .cancelled][response] {
            client?.urlProtocol(self, didFailWithError: URLError(code)); return
        }
        if response == "pending" {
            let complete: @Sendable (String) -> Void = { [weak self] body in self?.finish(body) }
            Self.pending.withLock { $0.append(complete) }
            Self.started.withLock { $0 }?()
            return
        }
        if response == "gateway-timeout" { finish("", status: 504); return }
        finish(response)
    }
    func finish(_ response: String, status: Int = 200) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response == "cached artwork" ? NeteaseArtworkTestFixture.png : Data(response.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    private static func refreshPath(for response: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any] else { return nil }
        if root["playlist"] is [Any] { return "/eapi/user/playlist" }
        if root["ids"] is [Any] { return "/eapi/song/like/get" }
        return nil
    }
}
