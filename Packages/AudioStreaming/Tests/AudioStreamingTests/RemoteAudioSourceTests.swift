import Foundation
import XCTest
@testable import AudioStreaming

final class RemoteAudioSourceTests: XCTestCase {
    func testConsecutiveFailuresBackOffAndExhaustTheirBudgetUntilReset() {
        let retrier = Retrier(queue: .main)
        for delay in 1...5 {
            XCTAssertEqual(retrier.nextDelay, delay)
            XCTAssertTrue(retrier.schedule { XCTFail("Cancelled retry fired") })
            XCTAssertTrue(retrier.schedule { XCTFail("Duplicate retry fired") })
            retrier.cancelPending()
        }
        XCTAssertNil(retrier.nextDelay)
        XCTAssertFalse(retrier.schedule { XCTFail("Exhausted retry fired") })
        retrier.reset()
        XCTAssertEqual(retrier.nextDelay, 1)
    }

    func testProbeConnectionFailureIsReported() {
        let failed = expectation(description: "report transport error before headers")
        let (source, networking) = makeSource { request in
            XCTAssertEqual(request.request.value(forHTTPHeaderField: "Range"), "bytes=0-1")
            request.client?.urlProtocol(request, didFailWithError: URLError(.cannotConnectToHost))
        }
        defer { source.close(); networking.session.invalidateAndCancel() }

        let delegate = SourceDelegate(onError: { error in
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
            failed.fulfill()
        })
        source.delegate = delegate
        source.seek(at: 0)
        wait(for: [failed], timeout: 3)
        withExtendedLifetime(delegate) {}
    }

    func testNewSeekDiscardsProbeErrorQueuedByOldRequest() throws {
        let started = expectation(description: "first header probe started")
        let completed = expectation(description: "replacement stream completed")
        let audio = Data([1, 2, 3, 4])
        let probes = Atomic(0)
        let (source, networking) = makeSource { request in
            if request.request.value(forHTTPHeaderField: "Range") != nil {
                let attempt = probes.write { count in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    started.fulfill()
                } else {
                    request.respond(length: audio.count)
                }
                return
            }
            request.respond(length: audio.count)
            request.client?.urlProtocol(request, didLoad: audio)
            request.client?.urlProtocolDidFinishLoading(request)
        }
        defer { source.close(); networking.session.invalidateAndCancel() }

        var delivered = Data()
        let delegate = SourceDelegate(onData: { delivered.append($0) }, onError: { error in
            XCTFail("Replacement seek received obsolete probe error: \(error)")
        }, onEOF: {
            XCTAssertEqual(delivered, audio)
            completed.fulfill()
        })
        source.delegate = delegate
        source.seek(at: 0)
        wait(for: [started], timeout: 3)

        let fetched = expectation(description: "in-flight probe task fetched")
        let taskSlot = Atomic<URLSessionTask?>(nil)
        networking.session.getAllTasks { tasks in
            taskSlot.write { $0 = tasks.first }
            fetched.fulfill()
        }
        wait(for: [fetched], timeout: 3)
        let task = try XCTUnwrap(taskSlot.value)
        let networkDelegate = try XCTUnwrap(networking.delegate)

        source.underlyingQueue.sync {
            // Deliver the old transport completion before the new seek yields its source queue.
            networking.networkQueue.sync {
                networkDelegate.urlSession(networking.session, task: task,
                                           didCompleteWithError: URLError(.cannotConnectToHost))
            }
            source.seek(at: 0)
        }

        wait(for: [completed], timeout: 3)
        XCTAssertEqual(probes.value, 2)
        withExtendedLifetime(delegate) {}
    }

    func testCloseCancelsInFlightProbe() {
        let started = expectation(description: "probe started")
        let stopped = expectation(description: "probe cancelled by close")
        let (source, networking) = makeSource(onStart: { _ in
            started.fulfill()
        }, onStop: { _ in
            stopped.fulfill()
        })
        defer { networking.session.invalidateAndCancel() }

        let delegate = SourceDelegate()
        source.delegate = delegate
        source.seek(at: 0)
        wait(for: [started], timeout: 3)
        source.close()
        wait(for: [stopped], timeout: 3)
        withExtendedLifetime(delegate) {}
    }

    func testNetworkPathRecoveryRetriesDisconnectedTransfer() {
        assertNetworkPathRecoveryRetriesDisconnectedTransfer(recoversDuringFirstOfflineRead: false)
    }

    func testNetworkPathRecoveryWhileRegisteringFailureStillRetries() {
        assertNetworkPathRecoveryRetriesDisconnectedTransfer(recoversDuringFirstOfflineRead: true)
    }

    private func assertNetworkPathRecoveryRetriesDisconnectedTransfer(recoversDuringFirstOfflineRead: Bool) {
        let checkedOfflinePath = expectation(description: "stream failure checks the offline path")
        let complete = expectation(description: "recovered stream completes")
        let network = RecoveringNetwork(checkedOfflinePath: checkedOfflinePath,
                                        recoversDuringFirstOfflineRead: recoversDuringFirstOfflineRead)
        let transfers = Atomic(0)
        let audio = Data([1, 2, 3, 4])
        let (source, networking) = makeSource(onStart: { request in
            if request.request.value(forHTTPHeaderField: "Range") != nil {
                request.respond(length: audio.count)
                return
            }
            let attempt = transfers.write { count in
                count += 1
                return count
            }
            if attempt == 1 {
                request.client?.urlProtocol(request, didFailWithError: URLError(.notConnectedToInternet))
            } else {
                request.respond(length: audio.count)
                request.client?.urlProtocol(request, didLoad: audio)
                request.client?.urlProtocolDidFinishLoading(request)
            }
        }, netStatus: network)
        defer { source.close(); networking.session.invalidateAndCancel() }

        var delivered = Data()
        let delegate = SourceDelegate(onData: { delivered.append($0) }, onEOF: {
            XCTAssertEqual(delivered, audio)
            complete.fulfill()
        })
        source.delegate = delegate
        source.seek(at: 0)
        wait(for: [checkedOfflinePath], timeout: 3)
        if !recoversDuringFirstOfflineRead {
            networking.networkQueue.sync {} // Wait for the failure handler to record the pending retry.
            network.recover()
        }
        wait(for: [complete], timeout: 3)
        XCTAssertEqual(transfers.value, 2)
        withExtendedLifetime(delegate) {}
    }

    func testIncompleteNonRangePrefixRestartsWithoutDuplicateBytes() {
        let complete = expectation(description: "reopened stream completed")
        let receivedPrefix = expectation(description: "received the original prefix")
        let prefix = Data([1, 2, 3, 4])
        let suffix = Data([5, 6, 7, 8])
        let transferCount = Atomic(0)
        let (source, networking) = makeSource { request in
            request.respond(length: 8)
            guard request.request.value(forHTTPHeaderField: "Range") == nil else { return }
            let transfer = transferCount.write { count in
                count += 1
                return count
            }
            request.client?.urlProtocol(request, didLoad: prefix)
            if transfer == 2 {
                request.client?.urlProtocol(request, didLoad: suffix)
                request.client?.urlProtocolDidFinishLoading(request)
            }
        }
        defer { source.close(); networking.session.invalidateAndCancel() }

        var didSeek = false
        var afterSeek = Data()
        let delegate = SourceDelegate(onData: { data in
            if didSeek {
                afterSeek.append(data)
            } else {
                XCTAssertEqual(data, prefix)
                didSeek = true
                receivedPrefix.fulfill()
            }
        }, onEOF: {
            XCTAssertEqual(afterSeek, prefix + suffix)
            XCTAssertFalse(source.canSeek)
            complete.fulfill()
        })
        source.delegate = delegate
        source.seek(at: 0)
        wait(for: [receivedPrefix], timeout: 3)
        source.underlyingQueue.sync { source.seek(at: 0) }
        wait(for: [complete], timeout: 3)
        withExtendedLifetime(delegate) {}
    }

    func testNoRangeReconnectSkipsVerifiedDeliveredPrefix() {
        assertNoRangeReconnect(replayedPrefix: Data([1, 2, 3, 4]), changedETag: false, shouldResume: true)
    }

    func testNoRangeReconnectRejectsDifferentPrefixWithoutValidator() {
        assertNoRangeReconnect(replayedPrefix: Data([1, 2, 9, 4]), changedETag: false, shouldResume: false)
    }

    func testNoRangeReconnectRejectsChangedValidatorBeforeDeliveringData() {
        assertNoRangeReconnect(replayedPrefix: Data([1, 2, 3, 4]), changedETag: true, shouldResume: false)
    }

    private func assertNoRangeReconnect(replayedPrefix: Data, changedETag: Bool, shouldResume: Bool) {
        let completed = expectation(description: "reconnect verified or rejected")
        let prefix = Data([1, 2, 3, 4])
        let suffix = Data([5, 6, 7, 8])
        let receivedPrefix = DispatchSemaphore(value: 0)
        let transferCount = Atomic(0)
        let (source, networking) = makeSource(onStart: { request in
            let range = request.request.value(forHTTPHeaderField: "Range")
            let initialETag = changedETag ? "\"initial\"" : nil
            guard range == nil else {
                XCTAssertEqual(range, "bytes=0-1")
                request.respond(length: 8, eTag: initialETag)
                return
            }
            let transfer = transferCount.write { count in
                count += 1
                return count
            }
            if transfer == 1 {
                request.respond(length: 8, eTag: initialETag)
                request.client?.urlProtocol(request, didLoad: prefix)
                XCTAssertEqual(receivedPrefix.wait(timeout: .now() + 3), .success)
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
            } else {
                XCTAssertEqual(transfer, 2)
                request.respond(length: 8, eTag: changedETag ? "\"new\"" : nil)
                request.client?.urlProtocol(request, didLoad: replayedPrefix.prefix(2))
                request.client?.urlProtocol(request, didLoad: replayedPrefix.dropFirst(2) + suffix)
                request.client?.urlProtocolDidFinishLoading(request)
            }
        }, netStatus: ConnectedNetwork())
        defer { source.close(); networking.session.invalidateAndCancel() }

        var delivered = Data()
        let delegate = SourceDelegate(onData: { data in
            let firstChunk = delivered.isEmpty
            delivered.append(data)
            if firstChunk { receivedPrefix.signal() }
        }, onError: { error in
            XCTAssertFalse(shouldResume)
            guard case RemoteAudioSourceError.changedContent = error else {
                XCTFail("Unexpected error: \(error)")
                completed.fulfill()
                return
            }
            XCTAssertEqual(delivered, prefix)
            completed.fulfill()
        }, onEOF: {
            XCTAssertTrue(shouldResume)
            XCTAssertEqual(delivered, prefix + suffix)
            XCTAssertEqual(source.position, 8)
            completed.fulfill()
        })
        source.delegate = delegate
        source.seek(at: 0)
        wait(for: [completed], timeout: 5)
        XCTAssertEqual(transferCount.value, 2)
        withExtendedLifetime(delegate) {}
    }

    func testSourcePauseSuspendsUnderlyingTransferAndResumeRestartsIt() {
        let receiving = expectation(description: "stream is reading")
        let paused = expectation(description: "URLSession stream suspended")
        let resumed = expectation(description: "URLSession stream resumed")
        let firstBytes = Data([1, 2, 3, 4])
        let didSendFirstBytes = Atomic(false)
        let (source, networking) = makeSource { request in
            request.respond(length: 16)
            guard request.request.value(forHTTPHeaderField: "Range") == nil else { return }
            let shouldSend = didSendFirstBytes.write { sent in
                defer { sent = true }
                return !sent
            }
            guard shouldSend else { return }
            request.client?.urlProtocol(request, didLoad: firstBytes)
        }
        defer { source.close(); networking.session.invalidateAndCancel() }

        let delegate = SourceDelegate(onData: { data in
            XCTAssertEqual(data, firstBytes)
            receiving.fulfill()
        })
        source.delegate = delegate
        source.seek(at: 0)
        wait(for: [receiving], timeout: 3)

        source.suspend()
        networking.session.getAllTasks { tasks in
            let stream = tasks.first { $0.originalRequest?.value(forHTTPHeaderField: "Range") == nil }
            XCTAssertEqual(stream?.state, .suspended)
            paused.fulfill()
        }
        wait(for: [paused], timeout: 3)

        source.resume()
        networking.session.getAllTasks { tasks in
            let stream = tasks.first { $0.originalRequest?.value(forHTTPHeaderField: "Range") == nil }
            XCTAssertEqual(stream?.state, .running)
            resumed.fulfill()
        }
        wait(for: [resumed], timeout: 3)
        withExtendedLifetime(delegate) {}
    }

    func testSlowDecoderSuspendsTransferUntilPendingBytesDrain() async {
        let enteredDecoder = expectation(description: "first chunk reached the decoder")
        let drained = expectation(description: "queued chunks reached the decoder")
        let releaseDecoder = DispatchSemaphore(value: 0)
        let data = Data(repeating: 0x42, count: 768 * 1024)
        let sent = Atomic(false)
        let (source, networking) = makeSource { request in
            request.respond(length: data.count * 2)
            guard request.request.value(forHTTPHeaderField: "Range") == nil else { return }
            let shouldSend = sent.write { sent in
                defer { sent = true }
                return !sent
            }
            guard shouldSend else { return }
            request.client?.urlProtocol(request, didLoad: data)
        }
        defer { source.close(); networking.session.invalidateAndCancel() }

        var receivedBytes = 0
        let delegate = SourceDelegate(onData: { chunk in
            if receivedBytes == 0 {
                enteredDecoder.fulfill()
                XCTAssertEqual(releaseDecoder.wait(timeout: .now() + 5), .success)
            }
            receivedBytes += chunk.count
            if receivedBytes == data.count { drained.fulfill() }
        })
        source.delegate = delegate
        source.seek(at: 0)
        await fulfillment(of: [enteredDecoder], timeout: 3)

        let suspended = await transfer(in: networking.session, reaches: .suspended)
        XCTAssertTrue(suspended)
        releaseDecoder.signal()

        await fulfillment(of: [drained], timeout: 3)
        let resumed = await transfer(in: networking.session, reaches: .running)
        XCTAssertTrue(resumed)
        withExtendedLifetime(delegate) {}
    }

    private func transfer(in session: URLSession, reaches state: URLSessionTask.State) async -> Bool {
        for _ in 0..<100 {
            let tasks = await session.allTasks
            if tasks.contains(where: { $0.originalRequest?.value(forHTTPHeaderField: "Range") == nil && $0.state == state }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func makeSource(onStart: @escaping AudioURLProtocol.Callback,
                            onStop: @escaping AudioURLProtocol.Callback = { _ in },
                            netStatus: NetStatusProvider? = nil) -> (RemoteAudioSource, NetworkingClient) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AudioURLProtocol.self]
        let url = URL(string: "https://audiosource.invalid/\(UUID().uuidString)/song.mp3")!
        AudioURLProtocol.callbacks.write { $0[url] = .init(onStart: onStart, onStop: onStop) }
        addTeardownBlock {
            AudioURLProtocol.callbacks.write { $0[url] = nil }
        }
        let networking = NetworkingClient(configuration: configuration)
        let queue = DispatchQueue(label: "remote-audio-source-test")
        let source: RemoteAudioSource
        if let netStatus {
            source = RemoteAudioSource(networking: networking,
                metadataStreamSource: MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
                icycastHeadersProcessor: IcycastHeadersProcessor(), netStatusProvider: netStatus,
                retrier: Retrier(queue: queue), url: url, httpMethod: nil, httpBody: nil, underlyingQueue: queue, httpHeaders: [:])
        } else {
            source = RemoteAudioSource(networking: networking, url: url, underlyingQueue: queue)
        }
        return (source, networking)
    }
}

private final class AudioURLProtocol: URLProtocol {
    typealias Callback = @Sendable (AudioURLProtocol) -> Void
    struct Callbacks: Sendable {
        let onStart: Callback
        let onStop: Callback
    }
    static let callbacks = Atomic<[URL: Callbacks]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let fixture = Self.callbacks.value[url] else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        fixture.onStart(self)
    }
    override func stopLoading() {
        guard let url = request.url else { return }
        Self.callbacks.value[url]?.onStop(self)
    }

    func respond(length: Int, eTag: String? = nil) {
        var headers = ["Content-Type": "audio/mpeg", "Content-Length": String(length), "Accept-Ranges": "none"]
        headers["ETag"] = eTag
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
}

private final class SourceDelegate: AudioStreamSourceDelegate {
    let onData: (Data) -> Void
    let onError: (Error) -> Void
    let onEOF: () -> Void

    init(onData: @escaping (Data) -> Void = { _ in XCTFail("Unexpected audio data") },
         onError: @escaping (Error) -> Void = { XCTFail("Unexpected error: \($0)") },
         onEOF: @escaping () -> Void = { XCTFail("Unexpected end of stream") }) {
        self.onData = onData
        self.onError = onError
        self.onEOF = onEOF
    }

    func dataAvailable(source: CoreAudioStreamSource, data: Data) { onData(data) }
    func errorOccurred(source: CoreAudioStreamSource, error: Error) { onError(error) }
    func endOfFileOccurred(source: CoreAudioStreamSource) { onEOF() }
    func metadataReceived(data: [String: String]) {}
}

private final class ConnectedNetwork: NetStatusProvider {
    var isConnected: Bool { true }
    var connectionType: NetConnectionType { .wifi(connected: true) }
    func start(connectionChange: @escaping @Sendable (NetConnectionType) -> Void) {}
    func stop() {}
}

private final class RecoveringNetwork: NetStatusProvider {
    private let checkedOfflinePath: XCTestExpectation
    private let recoversDuringFirstOfflineRead: Bool
    private let callback = Atomic<(@Sendable (NetConnectionType) -> Void)?>(nil)
    private let connected = Atomic(false)
    private let reportedOfflineRead = Atomic(false)

    init(checkedOfflinePath: XCTestExpectation, recoversDuringFirstOfflineRead: Bool) {
        self.checkedOfflinePath = checkedOfflinePath
        self.recoversDuringFirstOfflineRead = recoversDuringFirstOfflineRead
    }

    var isConnected: Bool {
        let value = connected.value
        if !value, reportedOfflineRead.write({ reported in
            defer { reported = true }
            return !reported
        }) {
            if recoversDuringFirstOfflineRead { recover() }
            checkedOfflinePath.fulfill()
        }
        return value
    }

    var connectionType: NetConnectionType { .wifi(connected: connected.value) }

    func start(connectionChange: @escaping @Sendable (NetConnectionType) -> Void) {
        callback.write { $0 = connectionChange }
    }

    func recover() {
        connected.write { $0 = true }
        callback.value?(connectionType)
    }

    func stop() {
        callback.write { $0 = nil }
    }
}
