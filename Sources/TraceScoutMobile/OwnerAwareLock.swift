import Foundation

final class OwnerAwareLock {
    private let mutex = NSLock()

    private let ownerMutex = NSLock()

    private var owner: Thread?

    init() {}

    private func markOwner() {
        ownerMutex.lock()
        owner = Thread.current
        ownerMutex.unlock()
    }

    func lock() {
        mutex.lock()
        markOwner()
    }

    func tryLock() -> Bool {
        guard mutex.try() else { return false }
        markOwner()
        return true
    }

    func lock(before limit: Date) -> Bool {
        guard mutex.lock(before: limit) else { return false }
        markOwner()
        return true
    }

    func unlock() {
        ownerMutex.lock()
        owner = nil
        ownerMutex.unlock()
        mutex.unlock()
    }

    var isHeldByCurrentThread: Bool {
        ownerMutex.lock()
        defer { ownerMutex.unlock() }
        return owner === Thread.current
    }
}
