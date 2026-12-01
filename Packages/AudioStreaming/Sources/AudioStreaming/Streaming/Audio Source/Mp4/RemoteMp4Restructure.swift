//
//  Created by Dimitrios Chatzieleftheriou on 10/03/2024.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class RemoteMp4Restructure {
    struct RestructuredData {
        var initialData: Data
        var mdatOffset: Int
    }

    private let lock = UnfairLock()
    private var task: NetworkDataStream?
    private let networking: NetworkingClient
    private let mp4Restructure = Mp4Restructure()
    private var generation = 0

    init(networking: NetworkingClient) {
        self.networking = networking
    }

    func cancel(reset: Bool = false) {
        let cancelled = lock.withLock {
            generation &+= 1
            if reset { mp4Restructure.clear() }
            defer { task = nil }
            return task
        }
        remove(cancelled)
    }

    func seekAdjusted(offset: Int) -> Int {
        lock.withLock { mp4Restructure.seekAdjusted(offset: offset) }
    }

    func optimizeIfNeeded(request: URLRequest, completion: @escaping (Result<RestructuredData?, Error>) -> Void) {
        let generation = lock.withLock { self.generation }
        probe(request: request, offset: 0, generation: generation, inspect: { [unowned self] data, response, length, atEOF in
            let probe = try self.mp4Restructure.probe(data, totalLength: length, atEOF: atEOF)
            if case .relocateMoov = probe, response.statusCode != 206 {
                throw Mp4RestructureError.nonOptimizedMp4AndServerCannotSeek
            }
            return probe == .needsMoreData ? nil : probe
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.streamable):
                completion(.success(nil))
            case let .success(.relocateMoov(searchOffset)):
                self.probe(request: request, offset: searchOffset, generation: generation, inspect: { [unowned self] data, _, length, atEOF in
                    try self.mp4Restructure.restructureMoov(data: data, tailLength: length, atEOF: atEOF)
                }) { movie in
                    completion(movie.map { RestructuredData(initialData: $0.initialData, mdatOffset: $0.mdatOffset) })
                }
            case .success(.needsMoreData):
                completion(.failure(Mp4RestructureError.missingMoovAtom))
            case let .failure(error):
                completion(.failure(error))
            }
        }
    }

    private func probe<Value>(
        request: URLRequest,
        offset: Int,
        generation: Int,
        inspect: @escaping (Data, HTTPURLResponse, Int?, Bool) throws -> Value?,
        completion: @escaping (Result<Value, Error>) -> Void
    ) {
        var request = request
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        let stream = networking.stream(request: request)
        var data = Data()
        var httpResponse: HTTPURLResponse?
        stream.responseStream { [weak self, weak stream] event in
            guard let self, let stream else { return }
            let result: Result<Value, Error>? = self.lock.withLock {
                guard self.task === stream else { return nil }
                do {
                    let atEOF: Bool
                    switch event {
                    case let .response(response):
                        guard let response, (response.statusCode == 200 && offset == 0)
                                || (response.statusCode == 206 && response.contentRangeStart == offset) else {
                            throw Mp4RestructureError.invalidOffset
                        }
                        httpResponse = response
                        return nil
                    case let .stream(.success(response)):
                        guard let chunk = response.data else { throw Mp4RestructureError.unableToRestructureData }
                        data.append(chunk)
                        atEOF = false
                    case let .stream(.failure(error)):
                        throw Mp4RestructureError.networkError(error)
                    case .complete:
                        atEOF = true
                    }
                    guard let response = httpResponse else { throw Mp4RestructureError.unableToRestructureData }
                    let length = Int(exactly: response.expectedContentLength).flatMap { $0 > 0 ? $0 : nil }
                    if let value = try inspect(data, response, length, atEOF) {
                        self.task = nil
                        return .success(value)
                    }
                    if atEOF { throw Mp4RestructureError.missingMoovAtom }
                    return nil
                } catch {
                    self.task = nil
                    return .failure(error)
                }
            }
            guard let result else { return }
            self.remove(stream)
            completion(result)
        }
        let installed = lock.withLock {
            guard self.generation == generation else { return false }
            task = stream
            stream.resume()
            return true
        }
        if !installed { remove(stream) }
    }

    private func remove(_ stream: NetworkDataStream?) {
        guard let stream else { return }
        stream.cancel()
        networking.remove(task: stream)
    }
}
