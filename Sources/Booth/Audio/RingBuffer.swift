import Synchronization

/// Single-producer / single-consumer lock-free float ring.
/// The producer is the Core Audio IO thread; it never allocates or locks.
final class RingBuffer: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let head = Atomic<Int>(0)   // total frames written
    private let tail = Atomic<Int>(0)   // total frames read
    private let dropped = Atomic<Int>(0)

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    var droppedFrames: Int { dropped.load(ordering: .relaxed) }

    /// Real-time safe.
    func write(_ src: UnsafePointer<Float>, count: Int, stride: Int = 1) {
        let h = head.load(ordering: .relaxed)
        let t = tail.load(ordering: .acquiring)
        let free = capacity - (h - t)
        let n = min(count, free)
        if n < count { dropped.add(count - n, ordering: .relaxed) }
        var idx = h % capacity
        var s = 0
        for _ in 0..<n {
            storage[idx] = src[s]
            s += stride
            idx += 1
            if idx == capacity { idx = 0 }
        }
        head.store(h + n, ordering: .releasing)
    }

    /// Reads up to `max` frames into `dst`; returns frames read.
    func read(into dst: UnsafeMutablePointer<Float>, max: Int) -> Int {
        let t = tail.load(ordering: .relaxed)
        let h = head.load(ordering: .acquiring)
        let n = min(max, h - t)
        guard n > 0 else { return 0 }
        let start = t % capacity
        let first = min(n, capacity - start)
        dst.update(from: storage + start, count: first)
        if n > first { (dst + first).update(from: storage, count: n - first) }
        tail.store(t + n, ordering: .releasing)
        return n
    }
}
