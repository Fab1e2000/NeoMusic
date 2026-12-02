//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import CryptoKit
import Foundation
import Network

enum RemoteAudioSourceError: Error {
    case incompatibleRetryResponse
    case changedContent
}

public class RemoteAudioSource: AudioStreamSource {
    public weak var delegate: AudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        parsedHeader.value?.fileLength ?? 0
    }

    public var canSeek: Bool { supportsSeek }

    private let url: URL
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: NetworkingClient
    private let requestLock = UnfairLock()
    private let queueKey = DispatchSpecificKey<Bool>()
    private var probeRequest: NetworkDataStream?
    private var streamRequest: NetworkDataStream?
    private var pendingNetworkBytes = 0
    private var consumptionSuspended = false
    private var backpressureSuspended = false
    private let networkHighWaterMark = 512 * 1024
    private let networkLowWaterMark = 256 * 1024

    private var additionalRequestHeaders: [String: String]

    // Duration estimation reads the source length outside the source queue.
    private let parsedHeader = Atomic<HTTPHeaderParserOutput?>(nil)
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool
    private var cachedPrefixData = Data()
    private var cachedPrefixEOF = false
    private var hasCompletedInitialRequest = false
    private var activeStreamGeneration = 0
    private let maxPrefixCacheBytes = 64 * 1024 * 1024

    var metadataStreamProcessor: MetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: IcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        guard let output = parsedHeader.value, output.typeId != 0 else {
            return audioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: RemoteMp4Restructure

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: NetStatusProvider
    private var waitingForNetwork = false
    private var deliveredTransportPosition = 0
    private var deliveredPrefixHash: SHA256? = SHA256()
    private var replayPrefixHash = SHA256()
    private var replayBytesRemaining = 0
    private var responseIdentity: ResponseIdentity?
    private var receivedPosition = 0
    private var furthestReceivedPosition = 0
    let retrierTimeout: Retrier

    private struct ResponseIdentity {
        let url: URL?
        let eTag: String?
        let lastModified: String?
        let length: Int
        let encoding: String

        init(_ response: HTTPURLResponse) {
            url = response.url
            eTag = response.value(forHTTPHeaderField: "ETag")
            lastModified = response.value(forHTTPHeaderField: "Last-Modified")
            length = HTTPHeaderParser().parse(input: response)?.fileLength ?? 0
            encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        }

        func matches(_ other: Self) -> Bool {
            url == other.url && eTag == other.eTag && lastModified == other.lastModified
                && encoding == other.encoding && (length == 0 || other.length == 0 || length == other.length)
        }
    }

    init(networking: NetworkingClient,
         metadataStreamSource: MetadataStreamSource,
         icycastHeadersProcessor: IcycastHeadersProcessor,
         netStatusProvider: NetStatusProvider,
         retrier: Retrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String])
    {
        networkingClient = networking
        metadataStreamProcessor = metadataStreamSource
        self.url = url
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        additionalRequestHeaders = httpHeaders
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        retrierTimeout = retrier
        underlyingQueue.setSpecific(key: queueKey, value: true)
        mp4Restructure = RemoteMp4Restructure(networking: networkingClient)
        startNetworkService()
    }
    
    convenience init(networking: NetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        let metadataParser = MetadataParser()
        let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = NetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = IcycastHeadersProcessor()
        let retrierTimeout = Retrier(queue: underlyingQueue)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        _ = resetRequests()
        mp4Restructure.cancel()
    }

    private func resetRequests(retrying generation: Int? = nil) -> Int? {
        let removed = requestLock.withLock { () -> (NetworkDataStream?, NetworkDataStream?, Int)? in
            if let generation {
                guard activeStreamGeneration == generation else { return nil }
                retrierTimeout.cancelPending()
            } else {
                retrierTimeout.reset()
                furthestReceivedPosition = 0
            }
            activeStreamGeneration &+= 1
            let removed = (probeRequest, streamRequest, activeStreamGeneration)
            probeRequest = nil
            streamRequest = nil
            pendingNetworkBytes = 0
            if generation == nil { consumptionSuspended = false }
            backpressureSuspended = false
            waitingForNetwork = false
            streamOperationQueue.cancelAllOperations()
            streamOperationQueue.isSuspended = consumptionSuspended
            return removed
        }
        guard let (probe, stream, generation) = removed else { return nil }
        cancelRequest(probe)
        cancelRequest(stream)
        return generation
    }

    private func cancelRequest(_ request: NetworkDataStream?) {
        guard let request else { return }
        request.cancel()
        networkingClient.remove(task: request)
    }

    private func isCurrent(_ generation: Int) -> Bool {
        requestLock.withLock { activeStreamGeneration == generation }
    }

    public func seek(at offset: Int) {
        guard let generation = resetRequests() else { return }
        onSourceQueue { $0.beginSeek(at: offset, generation: generation) }
    }

    private func onSourceQueue(_ operation: @escaping @Sendable (RemoteAudioSource) -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            operation(self)
        } else {
            underlyingQueue.async { [weak self] in
                guard let self else { return }
                operation(self)
            }
        }
    }

    private func beginSeek(at offset: Int, generation: Int) {
        guard isCurrent(generation) else { return }
        mp4Restructure.cancel(reset: offset == 0)
        responseIdentity = nil
        replayBytesRemaining = 0
        deliveredTransportPosition = offset
        deliveredPrefixHash = offset == 0 ? SHA256() : nil

        relativePosition = 0
        seekOffset = offset

        if parsedHeader.value?.isMp4 != true,
           !cachedPrefixData.isEmpty,
           supportsSeek || cachedPrefixEOF,
           offset >= 0,
           offset < cachedPrefixData.count || (offset == cachedPrefixData.count && cachedPrefixEOF)
        {
            metadataStreamProcessor.reset()
            icycastHeadersProcessor.reset()
            shouldTryParsingIcycastHeaders = false
            replayCachedPrefix(from: offset, generation: generation)
            return
        }

        if !supportsSeek, offset != 0 {
            seekOffset = 0
        }

        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: seekOffset, generation: generation)
    }

    public func suspend() {
        requestLock.withLock {
            consumptionSuspended = true
            streamOperationQueue.isSuspended = true
            updateTransferSuspension()
        }
    }

    public func resume() {
        requestLock.withLock {
            consumptionSuspended = false
            streamOperationQueue.isSuspended = false
            updateTransferSuspension()
        }
    }

    private func updateTransferSuspension() {
        if pendingNetworkBytes >= networkHighWaterMark {
            backpressureSuspended = true
        } else if pendingNetworkBytes <= networkLowWaterMark {
            backpressureSuspended = false
        }
        if consumptionSuspended || backpressureSuspended {
            streamRequest?.suspend()
        } else {
            streamRequest?.resume()
        }
    }

    // MARK: Private

    private func startNetworkService() {
        let recovery = NetworkRecovery(source: self)
        netStatusService.start { connection in
            if connection.isConnected { recovery.scheduleRetry() }
        }
    }

    // The weak reference is set only in init. The monitor reads only state
    // protected by requestLock, and retryTransfer runs on the source queue.
    private final class NetworkRecovery: @unchecked Sendable {
        private weak var source: RemoteAudioSource?

        init(source: RemoteAudioSource) {
            self.source = source
        }

        func scheduleRetry(for expectedGeneration: Int? = nil) {
            guard let source else { return }
            let generation = source.requestLock.withLock { () -> Int? in
                let generation = source.activeStreamGeneration
                guard source.waitingForNetwork, expectedGeneration == nil || expectedGeneration == generation else {
                    return nil
                }
                return generation
            }
            guard let generation else { return }
            source.underlyingQueue.async { self.retryIfCurrent(generation: generation) }
        }

        private func retryIfCurrent(generation: Int) {
            guard let source else { return }
            dispatchPrecondition(condition: .onQueue(source.underlyingQueue))
            let shouldResume = source.requestLock.withLock {
                source.waitingForNetwork && source.activeStreamGeneration == generation
            }
            if shouldResume { source.retryTransfer(generation: generation) }
        }
    }

    private func replayCachedPrefix(from offset: Int, generation: Int) {
        let snapshot = cachedPrefixData
        let reachedEOF = cachedPrefixEOF
        let chunkSize = 64 * 1024

        var cursor = offset
        while cursor < snapshot.count {
            let end = min(cursor + chunkSize, snapshot.count)
            let range = cursor..<end
            addStreamOperation { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                let chunk = snapshot.subdata(in: range)
                self.delegate?.dataAvailable(source: self, data: chunk)
                self.relativePosition += chunk.count
            }
            cursor = end
        }

        if reachedEOF {
            addCompletionOperation { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                self.delegate?.endOfFileOccurred(source: self)
            }
        } else {
            addStreamOperation { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                self.seekOffset = snapshot.count
                self.relativePosition = 0
                self.doPerfomOpen(seek: snapshot.count, generation: generation)
            }
        }
    }

    private func performOpen(seek seekOffset: Int, generation: Int) {
        if seekOffset == 0 {
            if hasCompletedInitialRequest {
                if parsedHeader.value?.isMp4 == true {
                    handleMp4Files(generation: generation)
                } else {
                    doPerfomOpen(seek: 0, generation: generation)
                }
                return
            }
            initialRequest(generation: generation) { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                self.hasCompletedInitialRequest = true
                if self.parsedHeader.value?.isMp4 == true {
                    self.handleMp4Files(generation: generation)
                } else {
                    self.doPerfomOpen(seek: 0, generation: generation)
                }
            }
        } else {
            doPerfomOpen(seek: mp4Restructure.seekAdjusted(offset: seekOffset), generation: generation)
        }
    }

    private func retryTransfer(generation previousGeneration: Int) {
        guard let generation = resetRequests(retrying: previousGeneration) else { return }
        doPerfomOpen(seek: deliveredTransportPosition, generation: generation, isRetry: true)
    }

    private func doPerfomOpen(seek seekOffset: Int, generation: Int, isRetry: Bool = false) {
        guard isCurrent(generation) else { return }
        let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset)
        let request = networkingClient.stream(request: urlRequest)
        request.responseStream { [weak self] event in
            self?.handleResponse(event: event, generation: generation, offset: seekOffset, isRetry: isRetry)
        }
        let installed = requestLock.withLock {
            guard activeStreamGeneration == generation else { return false }
            receivedPosition = seekOffset
            streamRequest = request
            metadataStreamProcessor.delegate = self
            updateTransferSuspension()
            return true
        }
        if !installed { cancelRequest(request) }
    }

    private func initialRequest(generation: Int, completion: @escaping () -> Void) {
        let urlRequest = fetchUrlForPartialContent(with: url)
        let request = networkingClient.stream(request: urlRequest)
        request.responseStream { [weak self, weak request] event in
            guard let self, let request else { return }
            if case .stream(.success) = event { return }
            let ownsProbe = self.requestLock.withLock {
                guard self.activeStreamGeneration == generation, self.probeRequest === request else { return false }
                self.probeRequest = nil
                return true
            }
            guard ownsProbe else { return }
            self.cancelRequest(request)
            guard self.isCurrent(generation) else { return }
            switch event {
            case let .response(response):
                self.addStreamOperation {
                    guard self.isCurrent(generation) else { return }
                    self.parseResponseHeader(response: response)
                    if response.map({ $0.statusCode < 300 }) ?? true { completion() }
                }
            case let .stream(.failure(error)):
                self.reportTransportFailure(error, generation: generation)
            case .complete:
                self.reportTransportFailure(NetworkError.missingData, generation: generation)
            case .stream(.success):
                break
            }
        }
        let installed = requestLock.withLock {
            guard activeStreamGeneration == generation else { return false }
            probeRequest = request
            request.resume()
            return true
        }
        if !installed { cancelRequest(request) }
    }

    private func handleMp4Files(generation: Int) {
        mp4Restructure.optimizeIfNeeded(request: buildUrlRequest(with: url, seekIfNeeded: 0)) { [weak self] result in
            guard let self else { return }
            self.addStreamOperation { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                switch result {
                case let .success(value):
                    if let value {
                        self.supportsSeek = true
                        self.relativePosition += self.processAudio(data: value.initialData)
                        self.doPerfomOpen(seek: value.mdatOffset, generation: generation)
                    } else {
                        self.doPerfomOpen(seek: 0, generation: generation)
                    }
                case let .failure(failure):
                    self.delegate?.errorOccurred(source: self, error: failure)
                }
            }
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: NetworkDataStream.ResponseEvent, generation: Int, offset: Int, isRetry: Bool) {
        guard isCurrent(generation) else { return }
        switch event {
        case let .response(response):
            requestLock.withLock {
                guard activeStreamGeneration == generation else { return }
                receivedPosition = response?.contentRangeStart ?? 0
            }
            addStreamOperation { [weak self] in
                self?.beginResponse(response, generation: generation, offset: offset, isRetry: isRetry)
            }
        case let .stream(.success(response)):
            handleSuccessfulStreamEvent(response: response, generation: generation)
        case let .stream(.failure(error)):
            handleFailedStreamEvent(error: error, generation: generation)
        case let .complete(event):
            if let error = event.error {
                reportTransportFailure(error, generation: generation)
            } else {
                addCompletionOperation { [weak self] in
                    guard let self, self.isCurrent(generation) else { return }
                    guard self.replayBytesRemaining == 0 else {
                        self.failTransfer(RemoteAudioSourceError.changedContent, generation: generation)
                        return
                    }
                    if self.parsedHeader.value?.isMp4 != true,
                       self.seekOffset + self.relativePosition == self.cachedPrefixData.count
                    {
                        self.cachedPrefixEOF = true
                    }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            }
        }
    }

    private func beginResponse(_ response: HTTPURLResponse?, generation: Int, offset: Int, isRetry: Bool) {
        guard isCurrent(generation) else { return }
        guard let response else {
            failTransfer(NetworkError.missingData, generation: generation)
            return
        }
        guard response.statusCode == 200 || response.statusCode == 206 else {
            if response.statusCode == 416, offset > 0, offset == length,
               resetRequests(retrying: generation) != nil {
                delegate?.endOfFileOccurred(source: self)
            } else {
                failTransfer(NetworkError.serverError, generation: generation)
            }
            return
        }
        let identity = ResponseIdentity(response)
        if isRetry, let previous = responseIdentity, !previous.matches(identity) {
            failTransfer(RemoteAudioSourceError.changedContent, generation: generation)
            return
        }
        replayBytesRemaining = 0
        if response.statusCode == 200, offset > 0 {
            guard isRetry, offset == deliveredTransportPosition,
                  deliveredPrefixHash != nil, identity.encoding == "identity" else {
                failTransfer(RemoteAudioSourceError.incompatibleRetryResponse, generation: generation)
                return
            }
            replayBytesRemaining = offset
            replayPrefixHash = SHA256()
        } else if response.statusCode == 206, response.contentRangeStart != offset {
            failTransfer(RemoteAudioSourceError.incompatibleRetryResponse, generation: generation)
            return
        }
        if !isRetry {
            deliveredTransportPosition = offset
            if offset > 0 { deliveredPrefixHash = nil }
        }
        if responseIdentity == nil { responseIdentity = identity }
        parseResponseHeader(response: response, continuesDecoding: isRetry)
    }

    private func failTransfer(_ error: Error, generation: Int) {
        guard resetRequests(retrying: generation) != nil else { return }
        delegate?.errorOccurred(source: self, error: error)
    }

    private func reportTransportFailure(_ error: Error, generation: Int) {
        onSourceQueue { source in
            guard source.isCurrent(generation) else { return }
            source.delegate?.errorOccurred(source: source, error: error)
        }
    }

    private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response, generation: Int) {
        guard let audioData = response.data else {
            reportTransportFailure(NetworkError.missingData, generation: generation)
            return
        }
        requestLock.withLock {
            guard activeStreamGeneration == generation else { return }
            receivedPosition += audioData.count
            if !audioData.isEmpty, receivedPosition > furthestReceivedPosition {
                furthestReceivedPosition = receivedPosition
                retrierTimeout.reset()
            }
            pendingNetworkBytes += audioData.count
            updateTransferSuspension()
            addStreamOperation { [weak self] in
                self?.consume(audioData, generation: generation)
            }
        }
    }

    private func consume(_ incomingData: Data, generation: Int) {
        guard isCurrent(generation) else { return }
        defer {
            requestLock.withLock {
                guard activeStreamGeneration == generation else { return }
                pendingNetworkBytes -= incomingData.count
                updateTransferSuspension()
            }
        }
        var audioData = incomingData
        if replayBytesRemaining > 0 {
            let replayCount = min(replayBytesRemaining, audioData.count)
            replayPrefixHash.update(data: audioData.prefix(replayCount))
            replayBytesRemaining -= replayCount
            guard replayBytesRemaining == 0 else { return }
            guard replayPrefixHash.finalize() == deliveredPrefixHash?.finalize() else {
                failTransfer(RemoteAudioSourceError.changedContent, generation: generation)
                return
            }
            audioData = Data(audioData.dropFirst(replayCount))
        }
        guard !audioData.isEmpty else { return }
        deliveredPrefixHash?.update(data: audioData)
        deliveredTransportPosition += audioData.count
        if shouldTryParsingIcycastHeaders {
            let (header, extractedAudio) = icycastHeadersProcessor.process(data: audioData)
            if let header {
                shouldTryParsingIcycastHeaders = false
                let output = IcycastHeaderParser().parse(input: header)
                parsedHeader.write { $0 = output }
                if let output {
                    metadataStreamProcessor.metadataAvailable(step: output.metadataStep)
                }
            }
            let audioCount = processAudio(data: extractedAudio)
            relativePosition += audioCount
            return
        }
        let audioCount = processAudio(data: audioData)
        relativePosition += audioCount
    }

    private func handleFailedStreamEvent(error: Error, generation: Int) {
        let connected = netStatusService.isConnected
        let exhausted = requestLock.withLock {
            guard activeStreamGeneration == generation else { return false }
            waitingForNetwork = !connected
            guard connected else { return false }
            return !retrierTimeout.schedule { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                self.retryTransfer(generation: generation)
            }
        }
        if exhausted { reportTransportFailure(error, generation: generation) }
        // A path update can arrive before waitingForNetwork is registered.
        if !connected, netStatusService.isConnected {
            NetworkRecovery(source: self).scheduleRetry(for: generation)
        }
    }

    /// Processing audio data, extracting metadata if needed.
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of audio data bytes.
    private func processAudio(data: Data) -> Int {
        let output: Data
        if metadataStreamProcessor.canProcessMetadata {
            output = metadataStreamProcessor.processMetadata(data: data)
        } else {
            output = data
        }
        if parsedHeader.value?.isMp4 != true,
           seekOffset + relativePosition == cachedPrefixData.count,
           cachedPrefixData.count + output.count <= maxPrefixCacheBytes
        {
            cachedPrefixData.append(output)
        }
        delegate?.dataAvailable(source: self, data: output)
        return output.count
    }

    private func parseResponseHeader(response: HTTPURLResponse?, continuesDecoding: Bool = false) {
        guard let response = response else { return }
        let httpStatusCode = response.statusCode
        let parser = HTTPHeaderParser()
        let output = parser.parse(input: response)
        parsedHeader.write { $0 = output }

        guard let output else {
            if !continuesDecoding { shouldTryParsingIcycastHeaders = true }
            checkHTTP(statusCode: httpStatusCode)
            return
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if httpStatusCode == 200 {
            supportsSeek = parser.value(forHTTPHeaderField: HeaderField.acceptRanges, in: response)?.lowercased() == "bytes"
        }

        // check to see if we have metadata to process
        if !continuesDecoding {
            metadataStreamProcessor.metadataAvailable(step: output.metadataStep)
        }
        checkHTTP(statusCode: httpStatusCode)
    }

    private func checkHTTP(statusCode: Int) {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: NetworkError.serverError
            )
        }
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    private func addStreamOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension RemoteAudioSource: MetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}
