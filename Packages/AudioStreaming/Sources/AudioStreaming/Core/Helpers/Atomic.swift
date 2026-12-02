//
//  Created by Dimitrios Chatzieleftheriou on 17/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class Atomic<Value> {
    private let lock = UnfairLock()
    private var _value: Value

    init(_ value: Value) {
        _value = value
    }

    var value: Value { lock.withLock { _value } }

    @discardableResult
    func write<Result>(_ transform: (inout Value) -> Result) -> Result {
        lock.withLock { transform(&self._value) }
    }
}

// The private lock guards every access and the inout mutation stays inside the lock's scope.
extension Atomic: @unchecked Sendable where Value: Sendable {}

extension Atomic: Equatable where Value: Equatable {
    static func == (lhs: Atomic, rhs: Atomic) -> Bool {
        lhs.value == rhs.value
    }
}

extension Atomic: Hashable where Value: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(value)
    }
}

extension Atomic: Comparable where Value: Comparable {
    static func < (lhs: Atomic<Value>, rhs: Atomic<Value>) -> Bool {
        lhs.value < rhs.value
    }
}
