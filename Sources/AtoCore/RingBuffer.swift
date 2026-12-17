import Foundation

/// Fixed-capacity circular buffer with O(1) append and ordered snapshot extraction.
public struct RingBuffer<Element>: Sendable where Element: Sendable {
    public let capacity: Int
    private var storage: [Element?]
    private var head: Int = 0
    public private(set) var count: Int = 0

    public init(capacity: Int) {
        let safeCap = max(1, capacity)
        self.capacity = safeCap
        self.storage = Array(repeating: nil, count: safeCap)
    }

    public mutating func append(_ element: Element) {
        storage[head] = element
        head = (head + 1) % capacity
        if count < capacity {
            count += 1
        }
    }

    public mutating func removeAll() {
        storage = Array(repeating: nil, count: capacity)
        head = 0
        count = 0
    }

    public var latest: Element? {
        guard count > 0 else { return nil }
        let idx = (head - 1 + capacity) % capacity
        return storage[idx]
    }

    public func values() -> [Element] {
        guard count > 0 else { return [] }
        var result: [Element] = []
        result.reserveCapacity(count)
        let start = (head - count + capacity) % capacity
        for i in 0..<count {
            if let item = storage[(start + i) % capacity] {
                result.append(item)
            }
        }
        return result
    }
}
