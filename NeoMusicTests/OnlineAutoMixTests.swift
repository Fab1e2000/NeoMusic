import AVFoundation
import CryptoKit
import Foundation
import Network
import XCTest
@testable import NeoMusic

final class OnlineAutoMixTests: XCTestCase {
    @PlaybackAudioActor
    func testHandoffWithAllSourcePairsUsesThePlannedPosition() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("song.wav"), seconds: 14)
        let server = try await AutoMixHTTPFixture.start(file: file)
        defer { server.listener.cancel() }
        let cache = await NeteaseAutoMixFiles(directory: directory.appendingPathComponent("cache"))
        let access = await cache.sessionAccess
        let streamURL = server.base.appendingPathComponent("song.wav")
        let asset = try Self.stream(url: streamURL, file: file)
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback)
        let active = try await audioSession.activate()
        XCTAssertTrue(active)

        for (currentOnline, nextOnline) in [(true, true), (false, true), (true, false)] {
            func resource(_ id: Int64, online: Bool) -> PlaybackResource {
                let remote = AutoMixRemoteSource(version: asset.contentVersion) { headroom in
                    try await cache.acquire(owner: 1, songID: id, stream: asset, access: access, hasHeadroom: headroom)
                }
                return PlaybackResource(url: online ? streamURL : file, songID: String(id),
                                        autoMixSource: online ? remote : nil)
            }
            let backend = PlaybackAudioBackend { _, from, _, to, _ in
                XCTAssertTrue(from.isFileURL && to.isFileURL)
                return AutoMixTransitionPlan(kind: .smart, outgoingStartTime: 4, incomingStartTime: 2,
                                             duration: 1, outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1)
            }
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }
            backend.setAutoMixEnabled(true, sequence: 1)
            backend.load(resource: resource(1, online: currentOnline), next: resource(2, online: nextOnline),
                         position: 0, generation: 1, sequence: 2)
            let standby = backend.debugState(prepared: true).deckID
            backend.play(generation: 1, sequence: 3)
            let deadline = ContinuousClock.now + .seconds(9)
            var overlapped = false
            while backend.debugState().deckID != standby, ContinuousClock.now < deadline {
                overlapped = overlapped || backend.isCrossfading
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(overlapped, "Current online = \(currentOnline), next online = \(nextOnline)")
            XCTAssertEqual(backend.debugState().deckID, standby)
            XCTAssertTrue(backend.player.localNode != nil)
            let landed = try XCTUnwrap(backend.debugState().currentPlaybackTime)
            XCTAssertEqual(landed, 3, accuracy: 0.4)
            print("AutoMix fixture: \(currentOnline) → \(nextOnline), landing \(landed)")
        }
    }

    @PlaybackAudioActor
    func testLateOnlineFileDoesNotReplaceOrdinaryStandbyHandoff() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("song.wav"), seconds: 4)
        let server = try await AutoMixHTTPFixture.start(file: file)
        defer { server.listener.cancel() }
        let asset = AutoMixRemoteSource(version: nil) { _ in
            // Simulate a source that only completes after the planned cut.
            try? await Task.sleep(for: .seconds(5))
            return AutoMixFileLease(url: file, version: "late", analysisDirectory: directory,
                                    access: AutoMixFileAccess(), release: {})
        }
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback)
        let active = try await audioSession.activate()
        XCTAssertTrue(active)
        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            AutoMixTransitionPlan(kind: .smart, outgoingStartTime: 2, incomingStartTime: 1,
                                  duration: 1, outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1)
        }
        backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
        defer { backend.shutdown() }
        backend.setAutoMixEnabled(true, sequence: 1)
        let next = PlaybackResource(url: server.base.appendingPathComponent("song.wav"), songID: "online", autoMixSource: asset)
        backend.load(resource: PlaybackResource(url: file, songID: "local"), next: next,
                     position: 0, generation: 1, sequence: 2)
        let standby = backend.debugState(prepared: true).deckID
        backend.play(generation: 1, sequence: 3)
        let deadline = ContinuousClock.now + .seconds(7)
        var overlapped = false
        while backend.debugState().deckID != standby, ContinuousClock.now < deadline {
            overlapped = overlapped || backend.isCrossfading
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(overlapped)
        XCTAssertEqual(backend.debugState().deckID, standby)
        XCTAssertNil(backend.player.localNode)
        XCTAssertLessThan(try XCTUnwrap(backend.debugState().currentPlaybackTime), 0.6)
    }

    @MainActor
    func testTransferWaitsForHeadroomAndReusesVerifiedVersionAcrossURLs() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("song.wav"), seconds: 8)
        let server = try await AutoMixHTTPFixture.start(file: file)
        defer { server.listener.cancel() }
        let cache = NeteaseAutoMixFiles(directory: directory.appendingPathComponent("cache"))
        let access = cache.sessionAccess
        let gate = TransferGate()
        let stream = try Self.stream(url: server.base.appendingPathComponent("limited.wav"), file: file)
        let fetching = Task {
            try await cache.acquire(owner: 1, songID: 5, stream: stream, access: access, hasHeadroom: { await gate.open })
        }
        defer { fetching.cancel() }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(server.requests.count, 0)
        await gate.set(true)
        let lease = try await fetching.value
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(try Data(contentsOf: lease.url), try Data(contentsOf: file))

        let expired = try Self.stream(url: server.base.appendingPathComponent("rotated.wav"), file: file, expiresAt: .distantPast)
        let hit = try await cache.acquire(owner: 1, songID: 5, stream: expired, access: access, hasHeadroom: { false })
        XCTAssertEqual(hit.url, lease.url)
        XCTAssertEqual(server.requests.count, 1)
        do {
            _ = try await cache.acquire(owner: 1, songID: 6, stream: expired, access: access, hasHeadroom: { true })
            XCTFail("An expired link without a matching cache entry must not start a transfer")
        } catch NeteaseAutoMixFileError.expired {}
        XCTAssertEqual(server.requests.count, 1)

        cache.revoke()
        cache.remove(owner: 1)
        XCTAssertFalse(lease.access.isValid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
        do {
            _ = try await cache.acquire(owner: 1, songID: 5, stream: stream, access: access, hasHeadroom: { true })
            XCTFail("Revoked session reopened a file")
        } catch is CancellationError {}
    }

    @MainActor
    func testRevocationDrainsSuspendedTransferAndPartialResponseIsRejected() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("song.wav"), seconds: 5)
        let server = try await AutoMixHTTPFixture.start(file: file)
        defer { server.listener.cancel() }
        let cache = NeteaseAutoMixFiles(directory: directory.appendingPathComponent("cache"))
        let stream = try Self.stream(url: server.base.appendingPathComponent("partial.wav"), file: file)
        do {
            _ = try await cache.acquire(owner: 1, songID: 2, stream: stream, access: cache.sessionAccess, hasHeadroom: { true })
            XCTFail("A partial response must never become an analysis file")
        } catch NeteaseAutoMixFileError.invalidResponse {}
        let access = cache.sessionAccess
        let fetching = Task {
            try await cache.acquire(owner: 1, songID: 3, stream: stream, access: access, hasHeadroom: { false })
        }
        try await Task.sleep(for: .milliseconds(200))
        cache.revoke()
        fetching.cancel()
        _ = await fetching.result
        cache.remove(owner: 1)
        XCTAssertFalse(access.isValid)
        XCTAssertEqual(server.requests.count, 1)
    }

    @MainActor
    func testInterruptedTransferCannotSeedACacheEntry() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("song.wav"), seconds: 5)
        let server = try await AutoMixHTTPFixture.start(file: file)
        defer { server.listener.cancel() }
        let root = directory.appendingPathComponent("cache")
        let cache = NeteaseAutoMixFiles(directory: root)
        let access = cache.sessionAccess
        let broken = try Self.stream(url: server.base.appendingPathComponent("drop.wav"), file: file)
        do {
            _ = try await cache.acquire(owner: 1, songID: 4, stream: broken, access: access, hasHeadroom: { true })
            XCTFail("A disconnected transfer returned a cache lease")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1/Audio").path))
        let retry = try Self.stream(url: server.base.appendingPathComponent("song.wav"), file: file)
        let recovered = try await cache.acquire(owner: 1, songID: 4, stream: retry, access: access, hasHeadroom: { true })
        XCTAssertEqual(try Data(contentsOf: recovered.url), try Data(contentsOf: file))
        XCTAssertGreaterThanOrEqual(server.requests.count, 2)
    }

    private static func stream(url: URL, file: URL, expiresAt: Date = Date().addingTimeInterval(60)) throws -> NeteaseMusicStream {
        let data = try Data(contentsOf: file)
        let digest = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return NeteaseMusicStream(url: url, expiresAt: expiresAt, quality: .lossless,
                                  fileExtension: "wav", byteCount: Int64(data.count), checksum: digest)
    }
}

private actor TransferGate {
    var open = false
    func set(_ open: Bool) { self.open = open }
}

private struct AutoMixHTTPFixture: Sendable {
    final class RequestCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    let listener: NWListener
    let base: URL
    let requests: RequestCount

    static func start(file: URL) async throws -> Self {
        let audio = try Data(contentsOf: file)
        let requests = RequestCount()
        let queue = DispatchQueue(label: "NeoMusicTests.OnlineAutoMix")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self).lowercased()
                requests.increment()
                let partial = request.contains("range: bytes=0-1\r\n") || request.hasPrefix("get /partial.wav ")
                let status = partial ? "206 Partial Content" : "200 OK"
                let body = partial ? Data(audio.prefix(2)) : audio
                let range = partial ? "Content-Range: bytes 0-1/\(audio.count)\r\n" : ""
                let header = "HTTP/1.1 \(status)\r\n\(range)Content-Type: audio/wav\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                let limited = request.hasPrefix("get /limited.wav ")
                let interrupted = request.hasPrefix("get /drop.wav ")
                if limited || interrupted {
                    let chunk = body.count / 4
                    connection.send(content: Data(header.utf8) + body.prefix(chunk), completion: .contentProcessed { _ in
                        if interrupted {
                            connection.cancel()
                        } else {
                            queue.asyncAfter(deadline: .now() + .milliseconds(600)) {
                                connection.send(content: Data(body.dropFirst(chunk)),
                                                completion: .contentProcessed { _ in connection.cancel() })
                            }
                        }
                    })
                } else {
                    connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.start(queue: queue)
        let limit = ContinuousClock.now + .seconds(3)
        while (listener.port?.rawValue ?? 0) == 0, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        guard let port = listener.port, port.rawValue > 0, let base = URL(string: "http://127.0.0.1:\(port.rawValue)") else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        return Self(listener: listener, base: base, requests: requests)
    }
}
