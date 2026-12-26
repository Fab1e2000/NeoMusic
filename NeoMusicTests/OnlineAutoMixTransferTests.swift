import Synchronization
import XCTest
@testable import NeoMusic

@MainActor
final class OnlineAutoMixTransferTests: XCTestCase {
    private func transfer(status: String? = nil, size: Int64? = nil, limit: Int64 = 64,
                          expectedError: NeteaseAutoMixFileError? = nil) async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source")
        let destination = directory.appendingPathComponent("download")
        let bytes = Data(repeating: 42, count: 32)
        try bytes.write(to: source)
        let (server, url) = try await serveAudio(source, statusOverride: status, beforeAudio: { $0() })
        defer { server.cancel() }
        let transfer = NeteaseAutoMixTransfer(destination: destination, expectedBytes: size, limit: limit,
                                              access: AutoMixFileAccess(), expiresAt: Date().addingTimeInterval(5))
        do {
            try await transfer.fetch(url, gate: AutoMixTransferGate(initial: true))
            XCTAssertNil(expectedError)
            XCTAssertEqual(try Data(contentsOf: destination), bytes)
        } catch let error as NeteaseAutoMixFileError {
            XCTAssertEqual(error, expectedError)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testOnlyCompleteResponsesReachDestination() async throws {
        try await transfer(size: 32)
        try await transfer(size: 33, expectedError: .incomplete)
        try await transfer(limit: 16, expectedError: .oversized)
        try await transfer(status: "206 Partial Content", expectedError: .invalidResponse)
        try await transfer(status: "403 Forbidden", expectedError: .expired)
        try await transfer(status: "410 Gone", expectedError: .expired)
    }

    func testCancelAfterRequestStartsDoesNotPublishPartialFile() async throws {
        let source = try PlayerTestFixtures.silentAudio()
        let destination = source.appendingPathExtension("download")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let started = expectation(description: "Server received the request")
        let response = Mutex<(@Sendable () -> Void)?>(nil)
        let (server, url) = try await serveAudio(source) { send in
            response.withLock { $0 = send }
            started.fulfill()
        }
        defer {
            let send = response.withLock { $0 }
            send?()
            server.cancel()
        }
        let transfer = NeteaseAutoMixTransfer(destination: destination, expectedBytes: nil, limit: 1_000_000,
                                              access: AutoMixFileAccess(), expiresAt: Date().addingTimeInterval(5))
        let request = Task { try await transfer.fetch(url, gate: AutoMixTransferGate(initial: true)) }
        await fulfillment(of: [started], timeout: 3)
        request.cancel()
        do {
            try await request.value
            XCTFail("A cancelled transfer must not succeed")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testClosingGateCancelsWaitingTransferWithoutCreatingFile() async throws {
        let destination = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let gate = AutoMixTransferGate()
        let transfer = NeteaseAutoMixTransfer(destination: destination, expectedBytes: nil, limit: 64,
                                              access: AutoMixFileAccess(), expiresAt: Date().addingTimeInterval(5))
        let request = Task { try await transfer.fetch(URL(string: "http://127.0.0.1:1")!, gate: gate) }
        await gate.finish()
        do {
            try await request.value
            XCTFail("A closed gate must cancel the transfer")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}
