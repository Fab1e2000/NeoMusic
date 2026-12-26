import XCTest
@testable import NeoMusic

@MainActor
final class SearchStoreTests: XCTestCase {
    private func makeStore() -> NeteaseSearchStore {
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseAccountURLProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock {
            session.invalidateAndCancel()
            NeteaseAccountURLProtocol.state.withLock { $0 = .init() }
        }
        let client = NeteaseAccountClient(session: session, deviceID: "search-fixture")
        return NeteaseSearchStore(client: .init(transport: client), defaults: autoplayTestDefaults())
    }

    private func respond(_ ids: [Int], more: Bool = true) throws {
        let artists = ids.map { ["id": $0, "name": "Artist \($0)"] as [String: Any] }
        let body = try JSONSerialization.data(withJSONObject: ["code": 200, "result": ["artists": artists, "hasMore": more]])
        NeteaseAccountURLProtocol.state.withLock { $0 = .init(body: body) }
    }

    func testPaginationRetriesSamePageAndStopsOnDuplicateOnlyResults() async throws {
        let store = makeStore()
        try respond([1, 2])
        await store.search("  query ", kind: .artist)
        XCTAssertEqual(store.request?.query, "query")
        XCTAssertEqual(store.page?.nextOffset, 2)
        NeteaseAccountURLProtocol.state.withLock { $0 = .init(error: URLError(.notConnectedToInternet)) }
        await store.loadMore()
        XCTAssertNotNil(store.moreError)
        XCTAssertEqual(store.page?.nextOffset, 2)
        XCTAssertFalse(store.isLoadingMore)
        try respond([2, 3])
        await store.loadMore()
        XCTAssertNil(store.moreError)
        XCTAssertEqual(store.page?.groups.first?.items.map(\.resourceID), [1, 2, 3])
        XCTAssertEqual(store.page?.nextOffset, 4)
        await store.loadMore()
        XCTAssertEqual(store.page?.hasMore, false)
        XCTAssertEqual(store.page?.groups.first?.items.count, 3)
    }

    func testNewQueryCancelsInFlightPagination() async throws {
        let store = makeStore()
        try respond([1])
        await store.search("old", kind: .artist)
        let started = expectation(description: "Page two started")
        let stopped = expectation(description: "Page two cancelled")
        NeteaseAccountURLProtocol.state.withLock { $0 = .init(wait: true, started: started, stopped: stopped) }
        let oldPage = Task { await store.loadMore() }
        await fulfillment(of: [started], timeout: 3)
        try respond([9], more: false)
        await store.search("new", kind: .artist)
        await oldPage.value
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertEqual(store.request?.query, "new")
        XCTAssertEqual(store.page?.groups.first?.items.map(\.resourceID), [9])
        XCTAssertNil(store.moreError)
        XCTAssertFalse(store.isLoadingMore)
    }

    func testAccountChangeClearsResultsAndSeparatesHistoryAndCache() async throws {
        let store = makeStore()
        store.record("guest")
        try respond([1])
        await store.search("same", kind: .artist)
        await store.setSession(owner: 42, credential: try NeteaseCredential(musicU: "search-fixture"))
        XCTAssertNil(store.request)
        XCTAssertNil(store.page)
        XCTAssertTrue(store.history.isEmpty)
        store.record("private")
        try respond([2])
        await store.search("same", kind: .artist)
        XCTAssertEqual(store.page?.groups.first?.items.map(\.resourceID), [2])
        await store.setSession(owner: nil, credential: nil)
        XCTAssertEqual(store.history, ["guest"])
        XCTAssertNil(store.page)
    }
}
