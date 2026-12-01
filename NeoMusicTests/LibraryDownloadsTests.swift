import XCTest
import Observation
@testable import NeoMusic

@MainActor final class LibraryDownloadsTests: XCTestCase {
    private func song(_ id: String) -> LibrarySongItem {
        .init(id: id, title: "歌曲", artist: "艺人", album: "专辑", albumArtist: "艺人", trackNumber: 1, artwork: .missing)
    }

    func testOfflineRetryReportsErrorAndActiveDownloadCanStillStop() {
        var events: [String] = []
        let downloads = LibraryDownloads()
        let track = song("online")
        downloads.isDownloadable = { _ in true }
        downloads.downloadAction = { _ in events.append("start") }
        downloads.stopAction = { _ in events.append("stop") }
        let offline = LibraryNetworkAccess(isOffline: { true }, reportOffline: { events.append("offline") })
        LibraryHaptics.$output.withValue(.init { events.append(String(describing: $0)) }) {
            LibraryNetworkAccess.$override.withValue(offline) {
                downloads.update(states: [track.id: .failed("连接中断")], collections: [:])
                downloads.download([track])
                XCTAssertEqual(downloads.state(of: track.id), .failed("连接中断"))
                downloads.update(states: [track.id: .waiting], collections: [:])
                downloads.stop([track])
            }
        }
        XCTAssertEqual(events, ["offline", "impact", "stop"])
    }

    func testDownloadSignalsImpactBeforeSubmittingTransfer() {
        var events: [String] = []
        let downloads = LibraryDownloads()
        downloads.isDownloadable = { _ in true }
        downloads.downloadAction = { _ in events.append("start") }
        let online = LibraryNetworkAccess(isOffline: { false }, reportOffline: { XCTFail("Unexpected offline feedback") })
        LibraryHaptics.$output.withValue(.init { events.append(String(describing: $0)) }) {
            LibraryNetworkAccess.$override.withValue(online) { downloads.download([song("online")]) }
        }
        XCTAssertEqual(events, ["impact", "start"])
    }

    func testImportedSongsRemainPlayableButCannotBeRemovedAsDownloads() {
        let downloads = LibraryDownloads(), imported = song("Imported/song.flac")
        var removals: [[String]] = []
        downloads.isRemovable = { _ in true }
        downloads.removeAction = { removals.append($0.map(\.id)) }
        downloads.setLocalSongs([imported])
        XCTAssertEqual(downloads.state(of: imported.id), .downloaded)
        XCTAssertFalse(downloads.canRemove(imported))
        downloads.requestRemoval([imported])
        XCTAssertTrue(downloads.pendingRemoval.isEmpty)
        downloads.remove([imported])
        XCTAssertTrue(removals.isEmpty)
    }

    func testRemovingManagedFileCannotBeUndoneByStaleLocalScanCache() {
        let downloads = LibraryDownloads(), managed = song("网易云/Album/1.flac")
        downloads.setLocalSongs([managed])
        downloads.publish(states: [managed.id: .downloaded], managedSongIDs: [managed.id])
        downloads.publish(states: [:], managedSongIDs: [managed.id])
        XCTAssertNil(downloads.state(of: managed.id))
        downloads.setLocalSongs([])
        downloads.setLocalSongs([managed])
        XCTAssertNil(downloads.state(of: managed.id))
        XCTAssertFalse(downloads.isDownloaded([managed]))
    }

    func testFullCollectionRemainsIncompleteWhenLoadedPageIsDownloaded() {
        let downloads = LibraryDownloads(), route = LibraryRoute.playlist("list")
        let firstPage = [song("1"), song("2")]
        downloads.publish(states: ["1": .downloaded, "2": .downloaded], managedSongIDs: ["1", "2"])
        downloads.publishCollections([route: .init(totalCount: 20, completedCount: 2, activeCount: 0, failedCount: 1, progress: 0.1)])
        XCTAssertTrue(downloads.isDownloaded(firstPage))
        XCTAssertEqual(downloads.collectionState(of: route)?.isComplete, false)
        XCTAssertNotNil(downloads.collectionState(of: route)?.failureSummary)
        downloads.publishCollections([route: .init(totalCount: 20, completedCount: 20, activeCount: 0, failedCount: 0, progress: 1)])
        XCTAssertEqual(downloads.collectionState(of: route)?.isComplete, true)
    }

    func testCollectionFeedbackMatchesProgressAndFailureActions() {
        var state = LibraryDownloads.CollectionState(totalCount: 20, completedCount: 2,
            activeCount: 3, failedCount: 1, progress: 0.25)
        XCTAssertEqual(state.failureSummary, "2 / 20 首已完成 · 1 首失败")
        XCTAssertEqual(state.accessibilityValue, "2 / 20 首已完成，进度 25%，1 首失败")
        state.isResolving = true
        XCTAssertEqual(state.accessibilityValue, "正在读取完整曲目列表")
        state = .init(totalCount: 20, completedCount: 20, activeCount: 0, failedCount: 0, progress: 1)
        XCTAssertNil(state.failureSummary)
        XCTAssertEqual(state.accessibilityValue, "20 首已下载")
    }

    func testTransferProgressInvalidatesOnlyTheAffectedSongStatus() {
        let downloads = LibraryDownloads()
        downloads.publish(states: ["1": .downloading(0.2), "2": .downloaded], managedSongIDs: ["1", "2"])
        let firstChanges = DownloadObservationCounter(), secondChanges = DownloadObservationCounter()
        withObservationTracking { _ = downloads.state(of: "1") } onChange: { firstChanges.increment() }
        withObservationTracking { _ = downloads.state(of: "2") } onChange: { secondChanges.increment() }
        downloads.update(states: ["1": .downloading(0.5)], collections: [:])
        XCTAssertEqual(firstChanges.value, 1)
        XCTAssertEqual(secondChanges.value, 0)
        XCTAssertEqual(downloads.state(of: "1"), .downloading(0.5))
        XCTAssertEqual(downloads.state(of: "2"), .downloaded)
    }

    func testIncrementalProgressPreservesUnrelatedCollectionAndManagedIdentity() {
        let downloads = LibraryDownloads()
        let first = LibraryRoute.playlist("first"), other = LibraryRoute.playlist("other")
        let initial = LibraryDownloads.CollectionState(totalCount: 1, completedCount: 0, activeCount: 1, failedCount: 0, progress: 0.2)
        downloads.publish(states: ["song": .downloading(0.2)], managedSongIDs: ["song"])
        downloads.publishCollections([first: initial, other: initial])
        var changed = initial
        changed.progress = 0.5
        downloads.update(states: ["song": .downloading(0.5)], collections: [first: changed])
        XCTAssertEqual(downloads.collectionState(of: other), initial)
        XCTAssertEqual(downloads.collectionState(of: first), changed)
        downloads.publish(states: [:], managedSongIDs: ["song"])
        downloads.setLocalSongs([song("song")])
        XCTAssertNil(downloads.state(of: "song"))
    }

    func testValueQueriesObserveAVisibleMissingKeyAndReleaseRemovedValues() {
        let downloads = LibraryDownloads(), route = LibraryRoute.playlist("visible")
        for id in 0..<300 {
            XCTAssertNil(downloads.state(of: "unused-\(id)"))
            XCTAssertNil(downloads.collectionState(of: .playlist("unused-\(id)")))
        }
        XCTAssertTrue(downloads.states.isEmpty)

        let songChanges = DownloadObservationCounter(), collectionChanges = DownloadObservationCounter()
        withObservationTracking { _ = downloads.state(of: "visible") } onChange: { songChanges.increment() }
        withObservationTracking { _ = downloads.collectionState(of: route) } onChange: { collectionChanges.increment() }
        let state = LibraryDownloads.CollectionState(totalCount: 1, completedCount: 1, activeCount: 0, failedCount: 0, progress: 1)
        downloads.update(states: ["other": .downloaded], collections: [.playlist("other"): state])
        XCTAssertEqual(songChanges.value, 0)
        XCTAssertEqual(collectionChanges.value, 0)

        downloads.update(states: ["visible": .downloaded], collections: [route: state])
        XCTAssertEqual(songChanges.value, 1)
        XCTAssertEqual(collectionChanges.value, 1)
        let removal = DownloadObservationCounter()
        withObservationTracking { _ = downloads.collectionState(of: route) } onChange: { removal.increment() }
        downloads.publish(states: [:], managedSongIDs: [])
        downloads.publishCollections([:])
        XCTAssertTrue(downloads.states.isEmpty)
        XCTAssertNil(downloads.collectionState(of: route))
        XCTAssertEqual(removal.value, 1)
    }

    func testCancelledRemovalDoesNotSubmitAFileOperation() {
        let downloads = LibraryDownloads(), managed = song("managed")
        var removals = 0
        downloads.publish(states: [managed.id: .downloaded], managedSongIDs: [managed.id])
        downloads.isRemovable = { _ in true }
        downloads.removeAction = { _ in removals += 1 }
        downloads.requestRemoval([managed])
        XCTAssertEqual(downloads.pendingRemoval.map(\.id), [managed.id])
        XCTAssertEqual(removals, 0)
        downloads.cancelRemoval()
        downloads.confirmRemoval()
        XCTAssertEqual(removals, 0)
        XCTAssertEqual(downloads.state(of: managed.id), .downloaded)
    }

    func testPartiallyDownloadedCollectionOffersRemovalAndRetry() {
        let downloads = LibraryDownloads(), route = LibraryRoute.playlist("list")
        downloads.publishCollections([route: .init(totalCount: 2, completedCount: 1, activeCount: 0, failedCount: 1, progress: 0.5)])
        let actions = CollectionMenuActions(isDownloaded: { _ in false }, canDownload: { _ in true },
                                            canRemoveDownload: { _ in true }, downloads: downloads)
        let item = LibraryShelfItem(id: "list", title: "歌单", artwork: .playlist, route: route)
        let titles = actions.sections(for: item, route: route).flatMap { $0.map(\.title) }
        XCTAssertTrue(titles.contains("移除下载"))
        XCTAssertTrue(titles.contains("重试下载"))
    }
}

private final class DownloadObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
