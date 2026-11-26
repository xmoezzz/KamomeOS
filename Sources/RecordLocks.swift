struct RecordLockRange {
    var first: Int64
    var last: Int64

    func overlaps(_ other: RecordLockRange) -> Bool {
        first <= other.last && other.first <= last
    }

    func touches(_ other: RecordLockRange) -> Bool {
        first - 1 <= other.last && other.first - 1 <= last
    }
}

struct RecordLock {
    var node: Int
    var owner: Int32
    var type: Int16
    var range: RecordLockRange
    var next: UnsafeMutablePointer<RecordLock>? = nil
}

// Accessed under the kernel lock. Each owning process has disjoint intervals
// per inode, including across duplicate descriptions and hard links.
enum RecordLocks {
    static let read: Int16 = 0
    static let write: Int16 = 1
    static let unlock: Int16 = 2
    private static var head: UnsafeMutablePointer<RecordLock>? = nil

    static func conflict(_ request: RecordLock, where matches: (RecordLock) -> Bool = { _ in true }) -> RecordLock? {
        var cursor = head
        while let entry = cursor {
            let lock = entry.pointee
            if lock.node == request.node && lock.owner != request.owner &&
                (lock.type == write || request.type == write) && lock.range.overlaps(request.range) && matches(lock) {
                return lock
            }
            cursor = lock.next
        }
        return nil
    }

    private static func allocate(_ lock: RecordLock) -> UnsafeMutablePointer<RecordLock>? {
        guard let bytes = Heap.allocate(byteCount: MemoryLayout<RecordLock>.stride) else { return nil }
        let entry = bytes.bindMemory(to: RecordLock.self, capacity: 1)
        entry.initialize(to: lock)
        return entry
    }

    private static func free(_ entry: UnsafeMutablePointer<RecordLock>) {
        entry.deinitialize(count: 1)
        Heap.deallocate(UnsafeMutableRawPointer(entry))
    }

    static func apply(_ input: RecordLock) -> Int64 {
        if input.type != unlock && conflict(input) != nil { return -11 }

        var request = input
        var cursor = head
        while let entry = cursor {
            let lock = entry.pointee
            if lock.node == request.node && lock.owner == request.owner && lock.type == request.type &&
                lock.range.touches(request.range) {
                request.range.first = min(request.range.first, lock.range.first)
                request.range.last = max(request.range.last, lock.range.last)
            }
            cursor = lock.next
        }

        let replacement = request.type == unlock ? nil : allocate(request)
        if request.type != unlock && replacement == nil { return -37 }

        // At most one existing interval can straddle both endpoints. Reserve
        // the extra entry before modifying any lock so ENOLCK is atomic.
        var split: UnsafeMutablePointer<RecordLock>? = nil
        cursor = head
        while let entry = cursor {
            var lock = entry.pointee
            if lock.node == request.node && lock.owner == request.owner &&
                lock.range.first < request.range.first && request.range.last < lock.range.last {
                lock.range.first = request.range.last + 1
                lock.next = nil
                split = allocate(lock)
                if split == nil {
                    if let replacement { free(replacement) }
                    return -37
                }
                break
            }
            cursor = lock.next
        }

        var previous: UnsafeMutablePointer<RecordLock>? = nil
        cursor = head
        while let entry = cursor {
            let lock = entry.pointee
            cursor = lock.next
            if lock.node == request.node && lock.owner == request.owner && lock.range.overlaps(request.range) {
                if lock.range.first < request.range.first {
                    entry.pointee.range.last = request.range.first - 1
                } else if request.range.last < lock.range.last {
                    entry.pointee.range.first = request.range.last + 1
                } else {
                    if let previous { previous.pointee.next = cursor } else { head = cursor }
                    free(entry)
                    continue
                }
            }
            previous = entry
        }
        if let split {
            split.pointee.next = head
            head = split
        }
        if let replacement {
            replacement.pointee.next = head
            head = replacement
        }
        return 0
    }

    static func release(owner: Int32, node: Int? = nil) {
        var cursor = head
        var previous: UnsafeMutablePointer<RecordLock>? = nil
        while let entry = cursor {
            cursor = entry.pointee.next
            if entry.pointee.owner == owner && (node == nil || entry.pointee.node == node) {
                if let previous { previous.pointee.next = cursor } else { head = cursor }
                free(entry)
            } else {
                previous = entry
            }
        }
    }
}
