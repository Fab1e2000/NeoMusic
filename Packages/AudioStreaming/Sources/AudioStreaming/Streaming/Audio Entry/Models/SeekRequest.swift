//
//  Created by Dimitrios Chatzieleftheriou on 25/10/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class SeekRequest {
    struct Pending {
        let time: Double
        fileprivate let revision: UInt64
    }

    private let lock = UnfairLock()
    private var revision: UInt64 = 0
    private var request: Pending?

    var pending: Pending? { lock.withLock { request } }

    /// Returns whether the source needs to be woken for the first pending seek.
    func submit(time: Double) -> Bool {
        lock.withLock {
            let needsWake = request == nil
            revision &+= 1
            request = Pending(time: time, revision: revision)
            return needsWake
        }
    }

    /// Returns whether a newer seek needs another pass on the source queue.
    func finish(_ completed: Pending) -> Bool {
        lock.withLock {
            if request?.revision == completed.revision { request = nil }
            return request != nil
        }
    }

    func reset() { lock.withLock { request = nil } }
}
