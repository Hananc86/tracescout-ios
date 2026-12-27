import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public protocol GovernedEventSink: EventSink {
    var governedDomain: GovernedDomain { get }
}

public final class GovernedDomain {
    public enum ConsentOutcome: Equatable {
        case withdrawn(revision: Int64)

        case granted(revision: Int64)

        /// Nothing changed. `reason` is one of the `refused*` codes.
        case refused(reason: String)

        case storageUnavailable(reason: String)
    }

    public enum ResetOutcome: Equatable {
        case completed

        case noDomain

        case pending(reason: String)

        case incomplete(reason: String)

        /// The record could not be read or written. Nothing was erased.
        case storageUnavailable(reason: String)
    }

    public static let refusedStaleRevision = "stale_revision"
    public static let refusedResetPending = "reset_pending"
    public static let refusedRecordUnreadable = "record_unreadable"
    public static let refusedWriteFailed = "record_write_failed"

    static let refusedWithdrawn = "consent_withdrawn"
    public static let pendingSendInFlight = "send_in_flight"
    public static let incompleteEraseFailed = "erase_failed"
    public static let incompleteFilesKept = "unattributed_files_kept"

    /// The on-disk spelling of the queue file this domain governs.
    public let queueURL: URL
    let replayAvailability = ReplayAvailability()
    let monthlyQuota: MonthlyQuota
    let pictures: PictureStore

    /// How many pictures wait and how many were lost, by reason.
    public var pictureReport: PictureReport { pictures.report }

    static func erasePictures(for url: URL, withdrawing: Bool = false) -> Bool {
        let key = canonicalKey(url)
        registryLock.lock()
        let store = registry[key]?.pictures
        registryLock.unlock()
        let pictures = store ?? PictureStore(queue: url)
        return withdrawing ? pictures.withdraw() : pictures.erase()
    }

    static func keepPictures(for url: URL, of generation: String?) {
        let key = canonicalKey(url)
        registryLock.lock()
        let store = registry[key]?.pictures
        registryLock.unlock()
        (store ?? PictureStore(queue: url)).keep(generation)
    }

    func pictureGeneration() -> String? {
        lock.lock()
        let open = queues.compactMap { $0.queue }
        lock.unlock()
        for q in open { if let g = q.pictureGeneration() { return g } }
        return nil
    }

    static func generationOnDisk(_ url: URL) -> DurableEventQueue.FileGeneration {
        DurableEventQueue.generationOnDisk(url.path)
    }

    static func eraseQuota(for url: URL) -> DurableEventQueue.EraseReport {
        let key = canonicalKey(url)
        registryLock.lock()
        let quota = registry[key]?.monthlyQuota
        registryLock.unlock()
        return (quota ?? MonthlyQuota(queue: url)).erase()
    }

    let recordURL: URL

    private let lock = NSLock()

    private let resetLock = NSLock()

    private var state: RecordState?

    private var unreadable = false

    private var fenced = false

    private var withdrawalErased = false

    private var confirmed = true
    private var inFlightSends = 0

    private var queues: [WeakQueue] = []

    private var trackers: [WeakTracker] = []

    struct RecordState: Equatable {
        var withdrawn: Bool
        var revision: Int64
        var resetPending: Bool
    }

    private struct WeakQueue { weak var queue: DurableEventQueue? }
    private struct WeakTracker { weak var tracker: SessionTracker? }

    private init(queueURL: URL) {
        self.queueURL = queueURL
        self.monthlyQuota = MonthlyQuota(queue: queueURL)
        self.pictures = PictureStore(queue: queueURL)
        self.recordURL = queueURL.deletingLastPathComponent()
            .appendingPathComponent(queueURL.lastPathComponent + Self.recordSuffix)
        pictures.domain = self
        readRecordLocked()
    }

    static let recordSuffix = ".consent"

    static let witnessSuffix = ".consent.seen"
    private var witnessURL: URL {
        queueURL.deletingLastPathComponent()
            .appendingPathComponent(queueURL.lastPathComponent + Self.witnessSuffix)
    }

    private static let registryLock = NSLock()
    private static var registry: [String: GovernedDomain] = [:]

    static func domain(for url: URL) -> GovernedDomain {
        let onDisk = DurableEventQueue.onDiskBase(of: url)
        let key = canonicalKey(onDisk)
        registryLock.lock(); defer { registryLock.unlock() }
        if let d = registry[key] { return d }
        let d = GovernedDomain(queueURL: onDisk)
        registry[key] = d
        return d
    }

    private static func canonicalKey(_ url: URL) -> String {
        let dir = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let name = url.lastPathComponent
        return dir.path + "/" + (volumeIsCaseSensitive(dir)
            ? name.precomposedStringWithCanonicalMapping : DurableEventQueue.foldedName(name))
    }

    private static func volumeIsCaseSensitive(_ dir: URL) -> Bool {
        #if canImport(Darwin)

        var at = dir
        while true {
            if let v = try? at.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]) {
                return v.volumeSupportsCaseSensitiveNames ?? false
            }
            let up = at.deletingLastPathComponent()
            if up.path == at.path { return false }
            at = up
        }
        #else
        return true
        #endif
    }

    static func resetRegistryForTesting() {
        registryLock.lock(); registry = [:]; registryLock.unlock()
    }

    func attach(_ q: DurableEventQueue, load: () -> Void) {
        resetLock.lock(); defer { resetLock.unlock() }
        rereadIfUnreadable()

        finishDeletionHoldingResetLock()
        if resetPending, !sendingWithdrawn, persistResetIntent().failure == nil { _ = eraseHoldingResetLock() }

        lock.lock()
        let withdrawn = state?.withdrawn ?? false
        lock.unlock()
        if withdrawn { pictures.withdraw() }
        lock.lock()
        queues.removeAll { $0.queue == nil || $0.queue === q }
        queues.append(WeakQueue(queue: q))
        lock.unlock()
        load()
    }

    func register(_ t: SessionTracker) {
        lock.lock(); defer { lock.unlock() }
        trackers.removeAll { $0.tracker == nil }
        trackers.append(WeakTracker(tracker: t))
    }

    var admitsAppend: Bool {
        lock.lock(); defer { lock.unlock() }
        if unreadable { readRecordLocked() }
        return admitsLocked
    }

    /// Whether a session may be published. Same rule as `admitsAppend`.
    public var admitsCapture: Bool { admitsAppend }

    private var admitsLocked: Bool {
        if unreadable || fenced { return false }
        guard let s = state else { return true }
        return !s.withdrawn && !s.resetPending
    }

    public var revision: Int64? {
        lock.lock(); defer { lock.unlock() }
        if unreadable { readRecordLocked() }
        if unreadable { return nil }
        return state?.revision ?? 0
    }

    /// Whether a deletion is still owed: a reset, or what a withdrawal deletes.
    public var resetPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return state?.resetPending == true || deletionOwedLocked
    }

    var sendingWithdrawn: Bool {
        lock.lock(); defer { lock.unlock() }
        return withdrawnLocked
    }
    private var withdrawnLocked: Bool { fenced || state?.withdrawn == true }

    private var deletionOwedLocked: Bool {
        withdrawnLocked && (!withdrawalErased || state?.resetPending == true)
    }

    func beginSend() -> String? {
        lock.lock(); defer { lock.unlock() }
        if unreadable { readRecordLocked() }
        if unreadable { return Self.refusedRecordUnreadable }
        if withdrawnLocked { return Self.refusedWithdrawn }
        if state?.resetPending == true { return Self.refusedResetPending }
        inFlightSends += 1
        return nil
    }

    func endSend() {
        lock.lock()
        inFlightSends = max(0, inFlightSends - 1)
        let finish = inFlightSends == 0 && deletionOwedLocked
        lock.unlock()
        if finish { finishDeletion() }
    }

    func withdraw() -> ConsentOutcome {
        let outcome = recordWithdrawal()

        retireTrackers()
        pictures.withdraw()
        drainQueues()
        finishDeletion()
        return outcome
    }

    private func finishDeletion() {
        resetLock.lock(); defer { resetLock.unlock() }
        finishDeletionHoldingResetLock()
    }

    private func finishDeletionHoldingResetLock() {
        lock.lock()
        let owed = deletionOwedLocked
        let recorded = !fenced && !unreadable && state?.resetPending == true
        lock.unlock()
        guard owed else { return }

        _ = eraseHoldingResetLock(withdrawing: true,
                                  recording: recorded && persistResetIntent().failure == nil)
    }

    private func rereadIfUnreadable() {
        lock.lock(); defer { lock.unlock() }
        if unreadable { readRecordLocked() }
    }

    private func recordWithdrawal() -> ConsentOutcome {
        rereadIfUnreadable()
        lock.lock(); defer { lock.unlock() }
        if unreadable {
            let fresh = RecordState(withdrawn: true,
                                    revision: Int64(Date().timeIntervalSince1970 * 1_000_000),
                                    resetPending: true)

            fenced = true
            withdrawalErased = false
            guard writeRecordLocked(fresh) == .durable else {
                return .storageUnavailable(reason: Self.refusedRecordUnreadable)
            }
            state = fresh
            unreadable = false
            fenced = false
            return .withdrawn(revision: fresh.revision)
        }
        if let s = state, s.withdrawn, !fenced {
            guard confirmed || writeRecordLocked(s) == .durable else {
                return .storageUnavailable(reason: Self.refusedWriteFailed)
            }
            return .withdrawn(revision: s.revision)
        }

        let next = RecordState(withdrawn: true, revision: (state?.revision ?? 0) + 1, resetPending: true)
        fenced = true
        withdrawalErased = false
        guard writeRecordLocked(next) == .durable else {
            return .storageUnavailable(reason: Self.refusedWriteFailed)
        }
        state = next
        fenced = false
        return .withdrawn(revision: next.revision)
    }

    func grant(after revision: Int64) -> ConsentOutcome {
        finishDeletion()
        return replayAvailability.withConsentGrant { recordGrant(after: revision) }
    }

    private func recordGrant(after revision: Int64) -> ConsentOutcome {
        lock.lock(); defer { lock.unlock() }
        if unreadable { readRecordLocked() }
        if unreadable { return .storageUnavailable(reason: Self.refusedRecordUnreadable) }

        if fenced { return .storageUnavailable(reason: Self.refusedWriteFailed) }
        let current = state?.revision ?? 0
        guard revision == current else { return .refused(reason: Self.refusedStaleRevision) }
        if state?.resetPending == true || deletionOwedLocked { return .refused(reason: Self.refusedResetPending) }
        let next = RecordState(withdrawn: false, revision: current + 1, resetPending: false)
        let wrote = writeRecordLocked(next)
        guard wrote == .durable else {
            if wrote == .unconfirmed { takeBackLocked(state ?? Self.firstUse) }
            return .storageUnavailable(reason: Self.refusedWriteFailed)
        }
        state = next
        return .granted(revision: next.revision)
    }

    func reset() -> ResetOutcome {
        while true {
            let intent = persistResetIntent()
            if let failed = intent.failure {
                Self.afterIntentFailedForTesting?()

                if intent.owed { retireTrackers() }
                return failed
            }

            retireTrackers()
            if let outcome = eraseIfStillOwed() { return outcome }

        }
    }

    private func eraseIfStillOwed() -> ResetOutcome? {
        resetLock.lock(); defer { resetLock.unlock() }
        return resetPending ? eraseHoldingResetLock() : nil
    }

    private func persistResetIntent() -> (failure: ResetOutcome?, owed: Bool) {
        lock.lock(); defer { lock.unlock() }
        if unreadable { readRecordLocked() }
        if unreadable { return (.storageUnavailable(reason: Self.refusedRecordUnreadable), false) }
        let prior = state ?? Self.firstUse
        if !prior.resetPending || !confirmed || fenced {
            var next = prior
            next.resetPending = true

            if fenced && !prior.withdrawn {
                next.withdrawn = true
                next.revision = prior.revision + 1
            }
            let wrote = writeRecordLocked(next)

            if wrote == .unconfirmed { state = next }
            guard wrote == .durable else {
                return (.storageUnavailable(reason: Self.refusedWriteFailed), state?.resetPending == true)
            }
            state = next
            fenced = false
        }
        return (nil, true)
    }

    private func eraseHoldingResetLock(withdrawing: Bool = false, recording: Bool = true) -> ResetOutcome {
        lock.lock()
        let sending = inFlightSends > 0
        lock.unlock()
        if sending { return .pending(reason: Self.pendingSendInFlight) }

        let live = liveQueues()
        for q in live { q.lockForGovernance() }
        defer { for q in live { q.unlockForGovernance() } }

        guard let before = directoryEntries(), Self.failEraseForTesting?(queueURL) != true else {
            return .incomplete(reason: Self.incompleteEraseFailed)
        }
        let report = DurableEventQueue.eraseReport(forQueueAt: queueURL, withdrawing: withdrawing)
        guard !report.failed, let after = directoryEntries() else {
            return .incomplete(reason: Self.incompleteEraseFailed)
        }

        let dir = queueURL.deletingLastPathComponent()
        let kept = report.kept.filter { !DurableEventQueue.holdsNothing(dir.appendingPathComponent($0).path) }
        let existed = !before.subtracting(after).isEmpty
        for q in live { q.reloadForGovernance() }

        lock.lock(); defer { lock.unlock() }
        withdrawalErased = true
        guard recording else { return existed ? .completed : .noDomain }
        guard var done = state else { return .storageUnavailable(reason: Self.refusedRecordUnreadable) }

        if fenced && !done.withdrawn {
            done.withdrawn = true
            done.revision += 1
            state = done
        }
        done.resetPending = false
        let wrote = writeRecordLocked(done)
        guard wrote == .durable else {
            if wrote == .unconfirmed, let owed = state { takeBackLocked(owed) }

            return .incomplete(reason: Self.refusedWriteFailed)
        }
        state = done
        fenced = false
        if !kept.isEmpty { return .incomplete(reason: Self.incompleteFilesKept) }
        return existed ? .completed : .noDomain
    }

    private func liveQueues() -> [DurableEventQueue] {
        lock.lock(); defer { lock.unlock() }
        queues.removeAll { $0.queue == nil }
        return queues.compactMap { $0.queue }
    }

    private func retireTrackers() {
        lock.lock()
        trackers.removeAll { $0.tracker == nil }
        let live = trackers.compactMap { $0.tracker }
        trackers = []
        lock.unlock()
        for t in live { t.retireForGovernance() }
    }

    private func drainQueues() {
        for q in liveQueues() { q.governanceBarrier() }
    }

    private func directoryEntries() -> Set<String>? {
        (try? FileManager.default.contentsOfDirectory(atPath: queueURL.deletingLastPathComponent().path))
            .map(Set.init)
    }

    static var failRecordWriteForTesting: ((URL) -> Bool)?

    static var failDirectorySyncForTesting: ((URL) -> Bool)?

    static var afterIntentFailedForTesting: (() -> Void)?

    static var failEraseForTesting: ((URL) -> Bool)?

    private func readRecordLocked() {
        let path = recordURL.path
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT || errno == ENAMETOOLONG {
                var w = stat()
                state = nil
                unreadable = !(lstat(witnessURL.path, &w) != 0 && (errno == ENOENT || errno == ENAMETOOLONG))
                return
            }
            unreadable = true; return
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              let data = FileManager.default.contents(atPath: path),
              let parsed = Self.decodeRecord(data) else {
            unreadable = true; return
        }
        state = parsed
        unreadable = false
    }

    static let maxRevision: Int64 = 1 << 53
    private static let firstUse = RecordState(withdrawn: false, revision: 0, resetPending: false)

    static func decodeRecord(_ data: Data) -> RecordState? {
        guard data.count <= 256,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (o["v"] as? NSNumber)?.intValue == 1,
              let st = o["state"] as? String, st == "withdrawn" || st == "granted",
              let rev = (o["rev"] as? NSNumber)?.int64Value, rev >= 0, rev <= maxRevision,
              let reset = o["reset"] as? Bool else { return nil }
        return RecordState(withdrawn: st == "withdrawn", revision: rev, resetPending: reset)
    }

    static func encodeRecord(_ s: RecordState) -> Data {
        let st = s.withdrawn ? "withdrawn" : "granted"
        return Data("{\"v\":1,\"state\":\"\(st)\",\"rev\":\(s.revision),\"reset\":\(s.resetPending)}".utf8)
    }

    private enum Write { case durable, unpublished, unconfirmed }

    private func writeRecordLocked(_ s: RecordState) -> Write {
        if Self.failRecordWriteForTesting?(recordURL) == true { return .unpublished }

        guard s.revision <= Self.maxRevision else { return .unpublished }
        guard publishLocked(s) else { return .unpublished }
        confirmed = false
        let dir = recordURL.deletingLastPathComponent()
        guard Self.syncDirectory(dir) else { return .unconfirmed }

        let w = open(witnessURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if w >= 0 {
            close(w)
            guard Self.syncDirectory(dir) else { return .unconfirmed }
        } else if errno != EEXIST { return .unconfirmed }
        confirmed = true
        return .durable
    }

    private func takeBackLocked(_ closed: RecordState) {
        if !publishLocked(closed) { unlink(recordURL.path) }
        let w = open(witnessURL.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        if w >= 0 { close(w) }
        _ = Self.syncDirectory(recordURL.deletingLastPathComponent())
    }

    private func publishLocked(_ s: RecordState) -> Bool {
        let tmp = recordURL.deletingLastPathComponent()
            .appendingPathComponent("." + recordURL.lastPathComponent + ".tmp")

        if DurableEventQueue.holdsQueueRecords(recordURL) || DurableEventQueue.holdsQueueRecords(tmp) { return false }
        let bytes = Self.encodeRecord(s)
        unlink(tmp.path)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let wrote = bytes.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return write(fd, base, raw.count)
        }
        let synced = fsync(fd) == 0
        close(fd)
        guard wrote == bytes.count, synced, rename(tmp.path, recordURL.path) == 0 else {
            unlink(tmp.path); return false
        }
        return true
    }

    private static func syncDirectory(_ dir: URL) -> Bool {
        if failDirectorySyncForTesting?(dir) == true { return false }
        let fd = open(dir.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fsync(fd) == 0
    }
}
