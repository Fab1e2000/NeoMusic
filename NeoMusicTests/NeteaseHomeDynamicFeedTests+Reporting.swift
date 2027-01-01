import Foundation
import FrontAMCore
import SwiftUI
import XCTest
@testable import NeoMusic

extension NeteaseHomeDynamicFeedTests {
    func testPlaybackReportingSendsStartPlayAndDurationLogsToClientLog() async throws {
        NeteaseCaptureURLProtocol.captured.withLock { $0 = [] }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseCaptureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let client = NeteaseMusicClient(transport: transport)
        let credential = try NeteaseCredential(musicU: "fixture-session", csrf: "fixture-csrf")

        try await client.reportPlaybackStart(songID: 186016, sourceID: 24381616, credential: credential)
        try await client.reportPlaybackDuration(songID: 186016, sourceID: 24381616, seconds: 215, wifi: true, credential: credential)

        let requests = NeteaseCaptureURLProtocol.captured.withLock { $0 }
        XCTAssertEqual(requests.count, 2)
        guard requests.count == 2 else { return }
        XCTAssertEqual(requests[0].url?.absoluteString, "https://clientlog.music.163.com/eapi/feedback/weblog")
        XCTAssertEqual(requests[1].url?.absoluteString, "https://clientlog.music.163.com/eapi/feedback/weblog")

        let firstPayload = try decodeEAPIPayload(requests[0])
        XCTAssertEqual((firstPayload["header"] as? [String: String])?["os"], "pc")
        let firstLogsString = try XCTUnwrap(firstPayload["logs"] as? String)
        let firstLogs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(firstLogsString.utf8)) as? [[String: Any]])
        XCTAssertEqual(firstLogs.first?["action"] as? String, "startplay")
        let firstJSON = try XCTUnwrap(firstLogs.first?["json"] as? [String: Any])
        XCTAssertEqual(firstJSON["id"] as? String, "186016")
        XCTAssertEqual(firstJSON["content"] as? String, "id=24381616")

        let secondPayload = try decodeEAPIPayload(requests[1])
        let secondLogsString = try XCTUnwrap(secondPayload["logs"] as? String)
        let secondLogs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(secondLogsString.utf8)) as? [[String: Any]])
        XCTAssertEqual(secondLogs.first?["action"] as? String, "play")
        let secondJSON = try XCTUnwrap(secondLogs.first?["json"] as? [String: Any])
        XCTAssertEqual(secondJSON["end"] as? String, "playend")
        XCTAssertEqual(secondJSON["id"] as? String, "186016")
        XCTAssertEqual(secondJSON["sourceId"] as? String, "24381616")
        XCTAssertEqual(secondJSON["time"] as? String, "215")
        XCTAssertEqual(secondJSON["wifi"] as? Int, 1)
        XCTAssertEqual(secondJSON["download"] as? Int, 0)
        XCTAssertEqual(secondJSON["source"] as? String, "list")

        try await client.reportPlaybackDuration(
            songID: 186017,
            sourceID: 9988,
            sourceType: .album,
            seconds: 42,
            endReason: .ui,
            downloaded: true,
            wifi: false,
            credential: credential
        )
        let allRequests = NeteaseCaptureURLProtocol.captured.withLock { $0 }
        XCTAssertEqual(allRequests.count, 3)
        let thirdPayload = try decodeEAPIPayload(allRequests[2])
        let thirdLogsString = try XCTUnwrap(thirdPayload["logs"] as? String)
        let thirdLogs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(thirdLogsString.utf8)) as? [[String: Any]])
        let thirdJSON = try XCTUnwrap(thirdLogs.first?["json"] as? [String: Any])
        XCTAssertEqual(thirdJSON["end"] as? String, "ui")
        XCTAssertEqual(thirdJSON["source"] as? String, "album")
        XCTAssertEqual(thirdJSON["sourceId"] as? String, "9988")
        XCTAssertEqual(thirdJSON["download"] as? Int, 1)
        XCTAssertEqual(thirdJSON["wifi"] as? Int, 0)
    }

    func testPlaybackReportStorePersistsOfflineQueuePromotesDraftAndPrunesExpired() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = NeteasePlaybackReportStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = NeteasePendingPlaybackReport(
            id: UUID(), ownerID: 42, songID: 1, sourceID: 10, sourceType: .list,
            seconds: 60, endReason: .playend, downloaded: true, wifi: false,
            recordedAt: now.addingTimeInterval(-(NeteasePlaybackReportStore.retentionInterval + 60))
        )
        let fresh = NeteasePendingPlaybackReport(
            id: UUID(), ownerID: 42, songID: 2, sourceID: 20, sourceType: .album,
            seconds: 95, endReason: .ui, downloaded: true, wifi: false,
            recordedAt: now.addingTimeInterval(-3600)
        )
        let draft = NeteasePendingPlaybackReport(
            id: UUID(), ownerID: 42, songID: 3, sourceID: 30, sourceType: .list,
            seconds: 48, endReason: .interrupt, downloaded: false, wifi: true,
            recordedAt: now.addingTimeInterval(-120)
        )

        store.append(expired, now: now.addingTimeInterval(-(NeteasePlaybackReportStore.retentionInterval + 60)))
        store.append(fresh, now: now)
        store.saveDraft(draft, ownerID: 42, now: now)

        // Normal flush does not promote an active draft.
        let withoutDraft = store.loadForFlush(ownerID: 42, promoteDraft: false, now: now)
        XCTAssertEqual(withoutDraft.map(\.songID), [2])

        // Startup flush promotes the killed-session draft after pruning expired entries.
        let withDraft = store.loadForFlush(ownerID: 42, promoteDraft: true, now: now)
        XCTAssertEqual(withDraft.map(\.songID), [2, 3])
        XCTAssertEqual(withDraft.last?.endReason, .interrupt)

        store.remove(id: fresh.id, ownerID: 42, now: now)
        XCTAssertEqual(store.loadForFlush(ownerID: 42, promoteDraft: false, now: now).map(\.songID), [3])

        store.removeAll(ownerID: 42)
        XCTAssertTrue(store.loadForFlush(ownerID: 42, promoteDraft: true, now: now).isEmpty)
    }

    func testPlaybackReportFlushDropsClientRejectedEntryWithoutBlockingSubsequentReports() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseReportDrop-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseReplySequenceProtocol.session([
                #"{"code":400}"#,
                #"{"code":200}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            await store.playbackReportChain?.value

            let now = Date()
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 88001, sourceID: nil, sourceType: .list,
                seconds: 60, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 103, sourceID: 900, sourceType: .list,
                seconds: 120, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)
            XCTAssertEqual(store.playbackReports.loadForFlush(ownerID: 1, now: now).map(\.songID), [88001, 103])

            store.flushPendingPlaybackReports(now: now)
            await store.playbackReportChain?.value

            XCTAssertTrue(store.playbackReports.loadForFlush(ownerID: 1, now: now).isEmpty)
            let paths = NeteaseReplySequenceProtocol.state.withLock(\.paths)
            XCTAssertEqual(paths, ["/eapi/feedback/weblog", "/eapi/feedback/weblog"])
        }.value
    }

    func testPlaybackReportFlushRetainsRiskControlledEntryForRetry() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseReportRisk-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/feedback/weblog": #"{"code":-460}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            await store.playbackReportChain?.value

            let now = Date()
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 88001, sourceID: nil, sourceType: .list,
                seconds: 60, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 103, sourceID: 900, sourceType: .list,
                seconds: 120, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)

            store.flushPendingPlaybackReports(now: now)
            await store.playbackReportChain?.value

            XCTAssertEqual(store.playbackReports.loadForFlush(ownerID: 1, now: now).map(\.songID), [88001, 103])
            let paths = NeteaseFavoriteRouteProtocol.state.withLock(\.paths)
            XCTAssertEqual(paths, ["/eapi/feedback/weblog"])
        }.value
    }
}

extension NeteaseHomeDynamicFeedTests {
    func testDesktopLogMatchesIndependentNeriPlayerFixture() throws {
        // cwuom/NeriPlayer #865, NeteaseClientLogCipherTest, small record.
        let data = try NeteaseClientLog.encode(
            meta: Data(#"{"MUSIC_U":"token","os":"pc"}"#.utf8),
            record: Data("1700000000\u{1}_plv\u{1}{\"id\":\"186016\"}".utf8),
            key: Array(0xb0...0xcf), nonce: Array(0x10...0x1f), sequence: 0x1234
        )
        XCTAssertEqual(data.map { String(format: "%02x", $0) }.joined(),
            "4e43424c030000006700101112131415161718191a1b1c1d1e1f8238dfd506a64b25dc872decedbb447490dce212e2ef" +
            "46ebb6c04ee5d3ba1fa634120000341200003100000043431d004368db6703e23931643487b5fb8b956d298eec593ab0" +
            "8242d0de76b3942b00341200006ee8edbc902a0296698d9f4bbc210ac9dcc279070781ad55a42ff615569d34858a5e00" +
            "a91e916173adb484")
    }

    func testDesktopLogNeedsNamedReceiptAndPreservesRealTime() throws {
        let entry = NeteasePendingPlaybackReport(
            id: UUID(), ownerID: 1, songID: 100, sourceID: 9, sourceType: .album,
            seconds: 42, endReason: .ui, downloaded: true, wifi: false,
            recordedAt: Date(timeIntervalSince1970: 1800000000), desktop: true, totalSeconds: 300, quality: "lossless"
        )
        let parts = String(decoding: try NeteaseClientLog.record(entry), as: UTF8.self).components(separatedBy: "\u{1}")
        XCTAssertEqual(parts.prefix(2), ["1800000000", "_pld"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(parts.last).utf8)) as? [String: Any])
        XCTAssertEqual(json["resource_time"] as? Int, 300)
        XCTAssertEqual(json["time"] as? Int, 42)
        XCTAssertEqual(json["realtime"] as? Int, 42)
        XCTAssertEqual(json["end"] as? String, "interrupt")
        XCTAssertEqual(json["sourceId"] as? String, "9")
        XCTAssertEqual(json["bitrate_level"] as? String, "lossless")
        XCTAssertThrowsError(try NeteaseClientLog.validate(Data(#"{"code":200}"#.utf8), file: entry.uploadName))
        let receipt = Data(#"{"code":200,"data":{"successfiles":["other"]}}"#.utf8)
        XCTAssertThrowsError(try NeteaseClientLog.validate(receipt, file: entry.uploadName))
        XCTAssertNoThrow(try NeteaseClientLog.validate(receipt, file: "other"))
    }

    @MainActor
    func testReportUpgradePreservesOldQueueAndLimitsNewOfflineTime() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NeteasePlaybackReportStore(directory: directory)
        let now = Date()
        func report(_ desktop: Bool?) -> NeteasePendingPlaybackReport {
            .init(id: UUID(), ownerID: 42, songID: 2, sourceID: nil, sourceType: .list, seconds: 60,
                  endReason: .playend, downloaded: false, wifi: true, recordedAt: now, desktop: desktop)
        }
        let old = report(nil), new = report(true)
        store.append(old)
        store.append(new)
        store.append(new)
        XCTAssertEqual(store.backOff(new, now: now), 30)
        XCTAssertEqual(store.backOff(new, now: now), 60)
        let reopened = NeteasePlaybackReportStore(directory: directory)
        let entries = reopened.loadForFlush(ownerID: 42, now: now.addingTimeInterval(1800))
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.last?.uploadName, new.uploadName)
        XCTAssertEqual(try XCTUnwrap(entries.last?.retryAt).timeIntervalSince(now), 60, accuracy: 0.001)
        XCTAssertEqual(reopened.loadForFlush(ownerID: 42, now: now.addingTimeInterval(1801)), [old])
        XCTAssertEqual(reopened.receipts(ownerID: 42).first?.status, .expired)
        XCTAssertTrue(reopened.receipts(ownerID: 1).isEmpty)
        XCTAssertTrue(reopened.loadForFlush(ownerID: 42, now: now.addingTimeInterval(604801)).isEmpty)
        reopened.removeAll(ownerID: 42)
        XCTAssertTrue(reopened.receipts(ownerID: 42).isEmpty)
    }

    @MainActor
    func testDesktopStartAndFinishOnlyUseNewRouteAndPersistReceipts() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = NeteaseCapturedHandlerProtocol.session { request in
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let name = body.components(separatedBy: "filename=\"").dropFirst().first?.split(separator: "\"").first ?? ""
            return #"{"code":200,"data":{"successfiles":["\#(name)"]}}"#
        }
        defer { session.invalidateAndCancel() }
        let transport = NeteaseAccountClient(session: session, deviceID: "fixture")
        let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: directory)
        let saved = NeteaseSavedSession(profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                                       credential: try NeteaseCredential(musicU: "fixture-secret", csrf: "csrf"))
        await store.activate(saved, refresh: false)
        store.recordPlaybackStart(ownerID: "1", songID: 33, sourceID: nil, sourceType: .list,
                                  totalSeconds: 180, downloaded: false, quality: nil)
        store.recordPlaybackDuration(ownerID: "2", songID: 33, sourceID: nil, seconds: 100)
        store.recordPlaybackDuration(ownerID: "1", songID: 33, sourceID: nil, seconds: 180, totalSeconds: 180)
        store.flushPendingPlaybackReports()
        await store.flushPendingPlaybackReportsBeforeLogout(whileCurrent: { true })
        let requests = NeteaseCapturedHandlerProtocol.state.withLock { $0.requests }
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.url?.host, "clientlog3.music.163.com")
            XCTAssertNotNil(request.httpBody?.range(of: Data("NCBL".utf8)))
            XCTAssertNil(request.httpBody?.range(of: Data("fixture-secret".utf8)))
        }
        XCTAssertTrue(store.playbackReports.loadForFlush(ownerID: 1).isEmpty)
        XCTAssertEqual(store.playbackReports.receipts(ownerID: 1).map(\.seconds), [0, 180])
        XCTAssertTrue(store.playbackReports.receipts(ownerID: 1).allSatisfy { $0.status == .accepted })
    }
}
