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
        XCTAssertEqual((firstPayload["header"] as? [String: String])?["os"], "osx")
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
