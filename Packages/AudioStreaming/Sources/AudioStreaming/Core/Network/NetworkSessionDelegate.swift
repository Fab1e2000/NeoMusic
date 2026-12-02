//
//  Created by Dimitrios Chatzieleftheriou on 26/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class NetworkSessionDelegate: NSObject, URLSessionDataDelegate {
    private let providerSlot = WeakTaskProvider()

    var taskProvider: StreamTaskProvider? {
        get { providerSlot.value }
        set { providerSlot.value = newValue }
    }

    func stream(for task: URLSessionTask) -> NetworkDataStream? {
        // URLSession can deliver queued callbacks after its owning client has
        // been released. The weak provider is expected to be nil in that case.
        taskProvider?.dataStream(for: task)
    }

    func urlSession(_: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data)
    {
        guard let stream = stream(for: dataTask) else {
            return
        }
        stream.didReceive(data: data,
                          response: dataTask.response as? HTTPURLResponse)
    }

    func urlSession(_: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?)
    {
        guard let stream = stream(for: task) else {
            return
        }
        stream.didComplete(with: error, response: task.response as? HTTPURLResponse)
    }

    func urlSession(_: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        guard let stream = stream(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
        stream.didReceive(response: response as? HTTPURLResponse)
    }
}

// The weak reference is read and written only under the lock. A retrieved
// provider's task lookup owns its own synchronization.
private final class WeakTaskProvider: @unchecked Sendable {
    private let lock = UnfairLock()
    private weak var provider: StreamTaskProvider?

    var value: StreamTaskProvider? {
        get { lock.withLock { provider } }
        set { lock.withLock { provider = newValue } }
    }
}
