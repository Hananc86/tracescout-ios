import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)

import Glibc
#endif

public enum EventPriority {
    private static let classes: [String: Int] = [
        "mobile_crash": 3,
        "mobile_hang": 3,
        "mobile_session_start": 2,
        "mobile_session_end": 2,
        "mobile_view_hierarchy": 1,
        "mobile_screen_snapshot": 1,
        "mobile_view_mutation": 1,
        "mobile_visual_frame": 1,
        "mobile_interaction": 1,
        "mobile_navigation": 1,
        "mobile_lifecycle": 1,
        "mobile_performance": 0,
    ]

    public static func of(_ eventType: String) -> Int { classes[eventType] ?? 0 }

    public static let known: Set<String> = [
        "mobile_session_start", "mobile_screen_snapshot", "mobile_view_hierarchy",
        "mobile_view_mutation", "mobile_interaction", "mobile_navigation",
        "mobile_lifecycle", "mobile_visual_frame", "mobile_network_request",
        "mobile_performance", "mobile_crash", "mobile_hang", "mobile_session_end",

        "mobile_custom_event", "mobile_log", "mobile_handled_error",
    ]
}

public struct EvictionResult: Equatable {
    /// Event ids retained, in queue order. Equal to the whole input whenever
    /// `refused` is non-nil.
    public let kept: [String]

    public let droppedByEventType: [String: Int]
    public let reason: String

    public let droppedByFamily: [String: Int]

    public let refused: String?

    public init(kept: [String], droppedByEventType: [String: Int],
                reason: String, droppedByFamily: [String: Int] = [:],
                refused: String? = nil) {
        self.kept = kept; self.droppedByEventType = droppedByEventType
        self.reason = reason; self.droppedByFamily = droppedByFamily
        self.refused = refused
    }
}

public func evictToFit(_ queue: [QueuedRecord],
                       maxCount: Int,
                       reason: String = "queue_full") -> EvictionResult {
    var kept = queue
    var dropped: [String: Int] = [:]
    var byFamily: [String: Int] = [:]

    while kept.count > maxCount {
        var victim = 0
        for i in 1..<kept.count {
            let pv = EventPriority.of(kept[victim].eventType)
            let pi = EventPriority.of(kept[i].eventType)
            if pi < pv || (pi == pv && kept[i].sequence < kept[victim].sequence) {
                victim = i
            }
        }

        guard let family = LossFamilies.family(for: kept[victim].eventType) else {
            return EvictionResult(kept: queue.map { $0.eventId },
                                  droppedByEventType: [:],
                                  reason: reason,
                                  droppedByFamily: [:],
                                  refused: "unknown_event_type")
        }
        let gone = kept.remove(at: victim)
        dropped[gone.eventType, default: 0] += 1
        byFamily[family, default: 0] += 1
    }
    return EvictionResult(kept: kept.map { $0.eventId },
                          droppedByEventType: dropped, reason: reason,
                          droppedByFamily: byFamily)
}

public func canonicalOrder(_ records: [QueuedRecord]) -> [QueuedRecord] {
    records.sorted { a, b in
        let c = compareCanonicalDecimal(a.monotonicNanos, b.monotonicNanos)
        return c == 0 ? a.eventId < b.eventId : c < 0
    }
}

func compareCanonicalDecimal(_ a: String, _ b: String) -> Int {
    let x = stripLeadingZeros(a), y = stripLeadingZeros(b)
    if x.count != y.count { return x.count < y.count ? -1 : 1 }
    if x == y { return 0 }
    return x < y ? -1 : 1
}

private func stripLeadingZeros(_ s: String) -> String {
    guard !s.isEmpty else { return "0" }
    let t = s.drop(while: { $0 == "0" })
    return t.isEmpty ? "0" : String(t)
}

public struct LossRecord: Equatable {
    public let sessionId: String?
    public let eventType: String

    public let family: String?

    /// The cause, in the queue's existing vocabulary (`queue_full`).
    public let reason: String
    public let count: Int
}

/// A persistent queue for pending events.
public final class DurableEventQueue {
    public enum QueueError: Error, Equatable {
        case openFailed(code: Int32)
        case writeFailed(code: Int32)
        case encodeFailed
        case replaceFailed(String)

        /// A directory sync failed after publication. Retry with the same ID to avoid duplicates.
        case admissionUnconfirmed(eventId: String)
    }

    /// Result of loading the queue.
    public struct LoadReport: Equatable {
        public let recovered: Int

        public let discardedLines: Int

        public var repaired = false

        /// Non-nil when the repair itself could not be written.
        public var repairError: String? = nil

        public var unreadableLines = 0

        public var lossRecovered = 0

        public var lossResolvedAtLoad = 0

        public var lossRecordError: String? = nil

        public var lossUnconfirmedAtLoad = 0

        public var lossErasedWithQueue = false

        public var lossDiscardedUnbound = false

        public var siblingPathOccupied = false
    }

    private let url: URL
    private let maxCount: Int
    private let lock = NSLock()
    private var records: [QueuedRecord] = []

    private var eraseGeneration: UInt64 = 0

    private var admittedInFlight = 0

    private var inFlightIds: Set<String> = []

    private var eraseUnfinished = false

    private var completedErases: UInt64 = 0

    var afterEraseGenerationBumpForTesting: (() -> Void)?

    private var withheld: [(before: Int, line: Data)] = []

    private var needsSeparator = false

    private var unterminatedTail: Data? = nil

    private var pendingTornTail: Data? = nil

    private var partialSnapshotClaims: Set<String> = []

    private var partialSnapshotClaimsUnknown = false

    var rollbackTruncate: (Int32, off_t) -> Int32 = { ftruncate($0, $1) }
    private var _lastLoad = LoadReport(recovered: 0, discardedLines: 0)
    private var _evictionRefusals = 0

    private struct LossRow {
        var sessionId: String?
        var eventType: String
        var reason: String
        var count: Int
    }

    private struct LossVictim {
        let eventId, eventType, sessionId: String
        var sequence: Int64? = nil
        var family: String? = nil
        init(eventId: String, eventType: String, sessionId: String, sequence: Int64? = nil, family: String? = nil) {
            self.eventId = eventId; self.eventType = eventType; self.sessionId = sessionId
            self.sequence = sequence; self.family = family
        }
        init(_ r: QueuedRecord) {
            self.init(eventId: r.eventId, eventType: r.eventType, sessionId: r.sessionId,
                      sequence: r.sequence, family: LossFamilies.family(for: r.eventType))
        }
    }

    private var lossStates: [(id: String, state: LossSessionState)] = []

    private var liveSessions: Set<String> = []
    private var stoppedByDamage: Set<String> = []

    private var unboundDamage: Data?

    private var refusedAppends: [(eventId: String, sessionId: String, sequence: Int64)] = []

    private var appendOutcomeUnknown = false

    static let quarantinedReason = "quarantined"
    private var lossRows: [LossRow] = []

    private var lossIntentStale = false

    private var reclaimOnDisk: ReclaimIntent?

    var afterReclaimIntentForTesting: (() -> Void)?
    var afterReclaimReplaceForTesting: (() -> Void)?

    private var lossBlocked: String?

    private var lossBlockRetryable = false

    private var queueReadAtLoad = true

    private var queueFileKnown = false

    private var queueIdentity: (ino: UInt64, dev: UInt64, size: Int64)?

    private var queueImage: Data?

    private func queueFileChangedLocked(_ st: stat) -> Bool {
        guard let id = queueIdentity else { return false }
        return id.ino != UInt64(st.st_ino) || id.dev != UInt64(truncatingIfNeeded: st.st_dev)
            || id.size != Int64(st.st_size)
    }

    private func noteQueueIdentityLocked() {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        queueFileKnown = true
        queueIdentity = (UInt64(st.st_ino), UInt64(truncatingIfNeeded: st.st_dev),
                         queueImage.map { Int64($0.count) } ?? Int64(st.st_size))
    }

    private func noteAppendedLocked(_ bytes: Data) {
        if queueImage == nil && !queueFileKnown { queueImage = Data() }
        queueImage?.append(bytes)
    }

    private func queueContentMatchesLocked(fd: Int32) -> Bool { queueContentLocked(fd: fd) == .same }

    private enum QueueContent { case same, differs, unreadable }

    private func queueContentLocked(fd: Int32) -> QueueContent {
        guard let image = queueImage else { return .differs }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return .unreadable }
        guard Int64(st.st_size) == Int64(image.count) else { return .differs }
        let want = image.count + 1
        var buf = [UInt8](repeating: 0, count: want)
        var got = 0
        while got < want {
            let n = failQueueContentReadForTesting
                ? { errno = EIO; return -1 }()
                : buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress!.advanced(by: got), want - got, off_t(got)) }
            if n < 0 { if errno == EINTR { continue }; return .unreadable }
            if n == 0 { break }
            got += n
        }
        return got == image.count && buf[0..<got].elementsEqual(image) ? .same : .differs
    }

    private func servableLocked() -> Bool {
        recoverLocked()
        for _ in 0..<2 {
            guard queueReadAtLoad else { return false }

            var lst = stat()
            if records.isEmpty, lstat(url.path, &lst) != 0, errno == ENOENT { return true }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0 {
                guard errno == ENOENT else { return false }
                _ = loadLocked()
                continue
            }
            var st = stat()
            var state: QueueContent
            if fstat(fd, &st) != 0 { state = .unreadable }
            else if (st.st_mode & S_IFMT) != S_IFREG || queueFileChangedLocked(st)
                        || queueIdentity == nil { state = .differs }
            else {
                let read = queueContentLocked(fd: fd)
                afterQueueContentReadForTesting?()
                state = read == .same && !stillAtPathLocked(fd, since: st) ? .differs : read

                if state == .same { state = queueContentLocked(fd: fd) }
                afterSecondQueueContentReadForTesting?()

                if state == .same && !stillAtPathLocked(fd, since: st) { state = .differs }
            }
            close(fd)
            switch state {
            case .same: return true
            case .unreadable: return false
            case .differs: _ = loadLocked()
            }
        }

        return false
    }

    var afterSecondQueueContentReadForTesting: (() -> Void)?

    private func stillAtPathLocked(_ fd: Int32, since before: stat) -> Bool {
        var held = stat(), named = stat()
        guard fstat(fd, &held) == 0, held.st_nlink > 0 else { return false }
        betweenHeldAndNamedStatForTesting?()
        guard lstat(url.path, &named) == 0, let image = queueImage else { return false }
        let size = Int64(image.count)
        return held.st_ino == named.st_ino && held.st_dev == named.st_dev
            && Int64(held.st_size) == size && Int64(named.st_size) == size
            && (sameTickTimestampsForTesting
                || (Self.sameChangeTime(held, before) && Self.sameChangeTime(named, before)))
    }

    private static func sameChangeTime(_ a: stat, _ b: stat) -> Bool {
        #if canImport(Darwin)
        return a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
        #else
        return a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec
            && a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec
        #endif
    }

    private var queueUndecodedIds: Set<String> = []
    private var queueUnidentifiedLines = 0

    private var lossUnsettledIds: Set<String> = []

    private var queueNameUnsynced = false

    private var lossNameUnsynced = false

    private var generation: String?

    private var nameReserved: Bool
    private let maxLossSessions: Int

    private let refusedEvictionCeiling: Int

    var afterEvictionIntentForTesting: (() -> Void)?

    var beforeQueueRewriteForTesting: (() -> Void)?

    var beforeQueuePublishForTesting: ((String) -> Void)?

    var afterQueueSwapForTesting: ((String) -> Void)?

    var beforeQueueExchangeForTesting: ((String) -> Void)?
    var beforeQueueRenameForTesting: ((String) -> Void)?

    var afterQueueInstallForTesting: (() -> Void)?

    var failQueueContentReadForTesting = false

    var afterQueueContentReadForTesting: (() -> Void)?

    var betweenHeldAndNamedStatForTesting: (() -> Void)?

    var sameTickTimestampsForTesting = false

    var failKeepForTesting: (() -> Bool)?

    var exchangeUnsupportedForTesting = false
    var afterForeignPublishUndoneForTesting: (() -> Void)?

    var failNextAppendAfterBytesForTesting: Int?

    var failNextAppendCodeForTesting: Int32 = ENOSPC
    var failAppendRollbackForTesting = false
    var lossWriteErrorForTesting: (() -> Int32?)?

    var failDirectorySyncForTesting: (() -> Bool)?

    var directoryFsyncForTesting: ((Int32) -> Int32)?

    var failAttributeReadForTesting: ((String) -> Bool)?
    var backupExclusionReaderForTesting: ((String) -> Bool)?
    var backupExclusionWriterForTesting: ((String) -> Bool)?

    var fileProtectionReaderForTesting: ((String) -> String?)?
    var fileProtectionWriterForTesting: ((String, String) -> Bool)?

    var beforeTempBytesForTesting: ((String) -> Void)?

    var afterTempCreatedForTesting: ((String) -> Void)?

    var beforeLossSwapForTesting: ((String) -> Void)?

    var afterLossSwapForTesting: ((String) -> Void)?

    var beforeLossPreserveForTesting: ((String) -> Void)?
    private var lossURL: URL { url.appendingPathExtension("loss") }

    static let tempSlots = ["", ".1", ".2"]
    private var queueTmpURLs: [URL] {
        Self.tempSlots.map {
            url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp\($0)")
        }
    }
    private var lossTmpURLs: [URL] {
        Self.tempSlots.map {
            url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).loss.tmp\($0)")
        }
    }

    public var lastLoad: LoadReport {
        lock.lock(); defer { lock.unlock() }; return _lastLoad
    }

    public var evicted: [String: Int] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: Int] = [:]
        for r in lossRows where !Self.isUnconfirmed(r.reason) && r.reason != Self.quarantinedReason {
            out[r.eventType] = Self.satAdd(out[r.eventType] ?? 0, r.count)
        }
        return out
    }

    public var lossRecords: [LossRecord] {
        lock.lock(); defer { lock.unlock() }
        return lossRows.map {
            LossRecord(sessionId: $0.sessionId, eventType: $0.eventType,
                       family: LossFamilies.family(for: $0.eventType),
                       reason: $0.reason, count: $0.count)
        }
    }

    public var lossRecordURL: URL { lossURL }

    let governance: GovernedDomain

    static func holdsQueueRecords(_ url: URL) -> Bool {
        if case .data(let data) = readFile(url.path) { return looksLikeQueue(data) }
        return false
    }

    static func isReservedName(_ name: String) -> Bool {
        let name = foldedName(name)
        if name.hasPrefix(".") && name.hasSuffix(MonthlyQuota.suffix) { return true }
        if name.hasSuffix(".loss") || name.contains(".loss.unreadable-") { return true }

        if name.hasSuffix(GovernedDomain.recordSuffix) || name.hasSuffix(GovernedDomain.witnessSuffix)
            || name.hasSuffix(GovernedDomain.recordSuffix + ".tmp") { return true }
        guard name.hasPrefix(".") else { return false }
        if name.hasSuffix(".tmp") || name.contains(".tmp-") { return true }
        return tempSlots.contains { !$0.isEmpty && name.hasSuffix(".tmp\($0)") }
    }

    static func foldedName(_ name: String) -> String {
        var now = name.precomposedStringWithCanonicalMapping
        for _ in 0..<4 {
            let next = now.uppercased().lowercased()
            if next == now { break }
            now = next
        }
        return now
    }

    static func makeQuarantine(for url: URL, keep: Bool = false,
                               expect: String? = nil, staged: String? = nil) -> URL? {
        for _ in 0..<3 {
            switch makeQuarantineOnce(for: url, keep: keep, expect: expect, staged: staged) {
            case .made(let entry): return entry
            case .directoryVanished: continue
            case .failed: return nil
            }
        }
        return nil
    }

    private enum QuarantineAttempt { case made(URL), directoryVanished, failed }

    static var afterQuarantineDirMadeForTesting: ((String) -> Void)?

    private static func makeQuarantineOnce(for url: URL, keep: Bool, expect: String?,
                                           staged: String?) -> QuarantineAttempt {
        let origin = url.lastPathComponent

        let qdir = url.deletingLastPathComponent().appendingPathComponent(keep
            ? keepDirPrefix + String(format: "%016llx", UInt64.random(in: 0...UInt64.max)) + ".d"
            : ".\(origin).del-\(UInt64.random(in: 0...UInt64.max)).d")
        guard mkdir(qdir.path, 0o700) == 0 else { return .failed }
        afterQuarantineDirMadeForTesting?(qdir.path)
        var fields: [String: Any] = ["tsQuarantine": 1, "origin": origin]
        if keep { fields["keep"] = 1 }
        if let expect = expect, let staged = staged { fields["expect"] = expect; fields["staged"] = staged }
        guard let marker = try? JSONSerialization.data(withJSONObject: fields,
                                                     options: [.sortedKeys]) else { rmdir(qdir.path); return .failed }
        let markerPath = qdir.appendingPathComponent(quarantineMarker).path
        let fd = open(markerPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            if errno == ENOENT { return .directoryVanished }
            rmdir(qdir.path); return .failed
        }
        let written = (try? writeAll(marker, fd: fd)) != nil && fsync(fd) == 0
        close(fd)

        guard written, syncDirectory(qdir.path), syncDirectory(url.deletingLastPathComponent().path) else {
            unlink(markerPath); rmdir(qdir.path); return .failed
        }

        return .made(qdir.appendingPathComponent(keep ? keptEntry : origin))
    }
    static let quarantineMarker = "quarantine.json"

    static func contentTag(_ data: Data) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in data { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return "\(data.count):" + String(format: "%016llx", h)
    }
    static let keptEntry = "kept.image"
    static let keepDirPrefix = ".tsq-keep-"

    static func isKeepDirName(_ name: String) -> Bool {
        guard name.hasPrefix(keepDirPrefix), name.hasSuffix(".d") else { return false }
        let hex = name.dropFirst(keepDirPrefix.count).dropLast(2)
        return hex.count == 16 && hex.allSatisfy { $0.isHexDigit }
    }

    static func keepOrigin(_ qdir: URL) -> String? {
        var st = stat()
        guard lstat(qdir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: qdir.path),
              Set(entries).isSubset(of: [quarantineMarker, keptEntry]),
              case .data(let m) = readFile(qdir.appendingPathComponent(quarantineMarker).path),
              let mo = (try? JSONSerialization.jsonObject(with: m)) as? [String: Any], mo.count == 3,
              (mo["tsQuarantine"] as? NSNumber)?.intValue == 1, (mo["keep"] as? NSNumber)?.intValue == 1,
              let origin = mo["origin"] as? String, !origin.isEmpty else { return nil }
        return origin
    }

    static func keepBelongs(_ origin: String, to base: String, in dir: URL) -> Bool {
        if origin == base { return true }
        guard foldedName(origin) == foldedName(base) else { return false }
        var a = stat(), b = stat()
        let ra = lstat(dir.appendingPathComponent(origin).path, &a)
        let ea = errno
        let rb = lstat(dir.appendingPathComponent(base).path, &b)
        if ra == 0 && rb == 0 { return a.st_ino == b.st_ino && a.st_dev == b.st_dev }
        return ra != 0 && rb != 0 && ea == ENOENT && errno == ENOENT
    }

    static func dropQuarantine(_ inside: URL) {
        let qdir = inside.deletingLastPathComponent()
        unlink(qdir.appendingPathComponent(quarantineMarker).path)
        rmdir(qdir.path)
    }

    private static func syncDirectory(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fsync(fd) == 0
    }

    static var beforeQuarantineMoveForTesting: ((String) -> Void)?

    static var holdFailsForTesting = false

    static var afterExclusiveCreateRefusedForTesting: ((String) -> Void)?

    static func quarantineOrigin(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".d") else { return nil }
        let core = name.dropFirst().dropLast(2)
        guard let r = core.range(of: ".del-", options: .backwards) else { return nil }
        let number = core[r.upperBound...]
        guard !number.isEmpty, number.count <= 20, number.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        let origin = String(core[..<r.lowerBound])
        return origin.isEmpty ? nil : origin
    }

    @discardableResult
    static func recoverQuarantined(ofQueueAt url: URL, erasing: Bool = false) -> Bool {
        let r = settleQuarantined(ofQueueAt: url, erasing: erasing)
        return r.ok && r.kept.isEmpty
    }

    private static func settleQuarantined(ofQueueAt url: URL, erasing: Bool) -> (ok: Bool, kept: [String]) {
        let dir = url.deletingLastPathComponent()
        let base = url.lastPathComponent, lossName = "\(base).loss"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return (true, []) }
        var ok = true
        var kept: [String] = []
        for name in names {
            if isKeepDirName(name) {
                let qdir = dir.appendingPathComponent(name)
                guard let origin = keepOrigin(qdir) else {
                    var dst = stat()
                    guard lstat(qdir.path, &dst) == 0, (dst.st_mode & S_IFMT) == S_IFDIR,
                          let entries = try? FileManager.default.contentsOfDirectory(atPath: qdir.path)
                    else { ok = false; continue }
                    guard Set(entries).isSubset(of: [quarantineMarker]) else { kept.append(name); continue }
                    if entries.isEmpty { rmdir(qdir.path) }
                    continue
                }
                guard keepBelongs(origin, to: base, in: dir) else { continue }
                let inside = qdir.appendingPathComponent(keptEntry)
                var st = stat()
                if lstat(inside.path, &st) != 0 {
                    if errno == ENOENT { dropQuarantine(inside) } else { ok = false }
                    continue
                }
                guard (st.st_mode & S_IFMT) == S_IFREG,
                      settleKept(inside.path, at: dir.appendingPathComponent(base).path, owner: base, in: dir,
                                 erasing: erasing) else { ok = false; continue }
                dropQuarantine(inside)
                continue
            }

            guard let origin = quarantineOrigin(name) else { continue }
            let spelled = sameFileSpelling(name, base: base, in: dir, lead: ".").flatMap(quarantineOrigin) ?? origin
            guard spelled == base || spelled == lossName || spelled.hasPrefix(".\(base).")
                    || spelled.hasPrefix("\(lossName).unreadable-") else { continue }
            let qdir = dir.appendingPathComponent(name)
            var dst = stat()
            guard lstat(qdir.path, &dst) == 0 else { ok = false; continue }
            guard (dst.st_mode & S_IFMT) == S_IFDIR else { kept.append(name); continue }
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: qdir.path) else { ok = false; continue }
            let marker = readFile(qdir.appendingPathComponent(quarantineMarker).path)
            if case .failed = marker { ok = false; continue }
            guard case .data(let m) = marker,
                  let mo = (try? JSONSerialization.jsonObject(with: m)) as? [String: Any],
                  (mo["tsQuarantine"] as? NSNumber)?.intValue == 1, mo["origin"] as? String == origin,
                  mo.count == 2 || (mo.count == 4 && mo["expect"] is String && mo["staged"] is String),
                  Set(entries).isSubset(of: [quarantineMarker, origin])
            else { kept.append(name); continue }
            let expect = mo["expect"] as? String, staged = mo["staged"] as? String
            let inside = qdir.appendingPathComponent(origin)
            let q = inside.path, o = dir.appendingPathComponent(origin).path
            var st = stat()
            if lstat(q, &st) != 0 {
                if errno == ENOENT { dropQuarantine(inside) } else { ok = false }
                continue
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else { kept.append(name); continue }
            guard case .data(let d) = readFile(q) else { ok = false; continue }

            let removable = expect.map { tag in
                let own = contentTag(d)
                return own == staged
                    || (own == tag && (decodesAsLoss(d) || keptDamagedCopy(of: d, besideQueueAt: url) != nil))
            } ?? (ownsLoss(d, owner: base) || isOwnQueueImage(d, owner: base)
                  || (spelled == lossName && keptDamagedCopy(of: d, besideQueueAt: url) != nil))
            if removable {
                if unlink(q) != 0 && errno != ENOENT { ok = false; continue }
                dropQuarantine(inside); continue
            }
            if link(q, o) == 0 { unlink(q); dropQuarantine(inside); continue }
            guard errno == EEXIST else { ok = false; continue }

            guard spelled == lossName, case .data(let current) = readFile(o),
                  looksLikeLoss(current), ownsLoss(current, owner: base) else { kept.append(name); continue }
            guard exchangePaths(q, o) else { ok = false; continue }

            let g = ((try? JSONSerialization.jsonObject(with: current)) as? [String: Any])?["g"] as? String
            let keep = "\(lossName).unreadable-\(UInt32.random(in: 0...UInt32.max))" + (g.map { ".\($0)" } ?? "")
            if link(q, dir.appendingPathComponent(keep).path) == 0 { unlink(q); dropQuarantine(inside) } else { ok = false }
        }
        return (ok, kept)
    }

    private static func settleKept(_ q: String, at o: String, owner base: String, in dir: URL,
                                   erasing: Bool = false) -> Bool {
        var kept = stat(), live = stat()
        guard lstat(q, &kept) == 0 else { return errno == ENOENT }

        let stagingNames = tempSlots.map { ".\(base).tmp\($0)" }
            + ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter {
                hasDecimalSuffix(sameFileSpelling($0, base: base, in: dir) ?? $0, after: ".\(base).tmp-")
            }
        func staged(sameFileAs of: stat) -> [String] {
            stagingNames.compactMap { name in
                let path = dir.appendingPathComponent(name).path
                var st = stat()
                guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
                      st.st_ino == of.st_ino, st.st_dev == of.st_dev else { return nil }
                return path
            }
        }

        func dropKept() -> Bool {
            for path in staged(sameFileAs: kept) where unlink(path) != 0 && errno != ENOENT { return false }
            return unlink(q) == 0 || errno == ENOENT
        }
        if erasing { return dropKept() }
        guard lstat(o, &live) == 0 else { return errno == ENOENT && dropKept() }
        if live.st_ino == kept.st_ino && live.st_dev == kept.st_dev { return unlink(q) == 0 || errno == ENOENT }
        guard (live.st_mode & S_IFMT) == S_IFREG else { return false }
        if live.st_size == 0 { return dropKept() }
        guard case .data(let now) = readFile(o) else { return false }
        if !staged(sameFileAs: live).isEmpty {
            guard rename(q, o) == 0 else { return false }
            _ = syncDirectory(dir.path)
            return true
        }
        guard isOwnQueueImage(now, owner: base) else { return false }
        return dropKept()
    }

    static func hasUnsettledKeep(ofQueueAt url: URL) -> Bool {
        let dir = url.deletingLastPathComponent(), base = url.lastPathComponent
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
        return names.contains { name in

            guard isKeepDirName(name), let origin = keepOrigin(dir.appendingPathComponent(name)),
                  keepBelongs(origin, to: base, in: dir) else { return false }
            var st = stat()
            return lstat(dir.appendingPathComponent(name).appendingPathComponent(keptEntry).path, &st) == 0
        }
    }

    @discardableResult
    public static func eraseFiles(forQueueAt url: URL) -> Bool {
        let r = eraseReport(forQueueAt: url)
        return !r.failed && r.kept.isEmpty
    }

    struct EraseReport {
        var failed = false

        var kept: [String] = []
    }

    static func holdsNothing(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return errno == ENOENT }
        if (st.st_mode & S_IFMT) == S_IFREG { return st.st_size == 0 }
        guard (st.st_mode & S_IFMT) == S_IFDIR,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return entries.isEmpty
    }

    static func eraseReport(forQueueAt url: URL, withdrawing: Bool = false) -> EraseReport {
        let url = onDiskBase(of: url)
        let path = url.path
        var report = GovernedDomain.eraseQuota(for: url)
        if !GovernedDomain.erasePictures(for: url, withdrawing: withdrawing) { report.failed = true }
        var binding: String?
        if case .data(let bytes) = readFile(path), let first = bytes.split(separator: 0x0A).first {
            binding = markerGeneration(Data(first))
        }

        let settled = settleQuarantined(ofQueueAt: url, erasing: true)
        if !settled.ok { report.failed = true }
        report.kept += settled.kept
        if isReservedName(url.lastPathComponent) {
            if !canOpenQueue(url) {
                switch readFile(path) {
                case .absent: break
                case .data: report.kept.append(url.lastPathComponent)
                case .failed: report.failed = true
                }
            } else {
                switch unlinked(path, stillOurs: { canOpenQueue(url, read: readFile($0)) }) {
                case .removed, .absent: break
                case .foreign: report.kept.append(url.lastPathComponent)
                case .failed: report.failed = true
                }
            }
        } else if unlink(path) != 0 && errno != ENOENT { report.failed = true }
        let out = eraseSiblings(ofQueueAt: url, keepGeneration: binding)
        if !out.ok { report.failed = true }
        report.kept += out.foreign + out.foreignTemp
        return report
    }

    static func onDiskBase(of url: URL) -> URL {
        let dir = url.deletingLastPathComponent(), base = url.lastPathComponent
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return url }

        if names.contains(base) { return url }
        let folded = foldedName(base)
        for n in names.sorted() {
            for prefix in foldPrefixes(of: n, matching: folded) where prefix != base {
                let rest = String(n.dropFirst(prefix.count))
                var a = stat(), b = stat()
                guard lstat(dir.appendingPathComponent(base + rest).path, &a) == 0,
                      lstat(dir.appendingPathComponent(n).path, &b) == 0,
                      a.st_ino == b.st_ino, a.st_dev == b.st_dev else { continue }
                return dir.appendingPathComponent(prefix)
            }
        }
        return url
    }

    static func sameFileSpelling(_ entry: String, base: String, in dir: URL, lead: String = "") -> String? {
        for p in [lead + ".\(base)", lead + base] {
            for prefix in foldPrefixes(of: entry, matching: foldedName(p))
            where prefix != p && prefix.count < entry.count {
                let ours = p + entry.dropFirst(prefix.count)
                var a = stat(), b = stat()
                guard lstat(dir.appendingPathComponent(ours).path, &a) == 0,
                      lstat(dir.appendingPathComponent(entry).path, &b) == 0,
                      a.st_ino == b.st_ino, a.st_dev == b.st_dev else { continue }
                return ours
            }
        }
        return nil
    }

    static func foldPrefixes(of name: String, matching folded: String) -> [String] {
        var out: [String] = []
        var prefix = ""
        for ch in name {
            prefix.append(ch)
            if prefix.count > folded.count { break }
            if foldedName(prefix) == folded { out.append(prefix) }
        }
        return out.reversed()
    }

    struct EraseOutcome {
        var ok = true
        var removed = 0

        var foreign: [String] = []

        var foreignTemp: [String] = []
    }

    private static func hasDecimalSuffix(_ name: String, after prefix: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        return !rest.isEmpty && rest.count <= 20 && rest.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    static func preservedBinding(_ name: String, base: String) -> (generation: String?, Void)? {
        let prefix = "\(base).loss.unreadable-"
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        let number = rest.prefix { $0 != "." }
        guard !number.isEmpty, number.count <= 20, number.allSatisfy({ $0 >= "0" && $0 <= "9" })
        else { return nil }
        if number.count == rest.count { return (nil, ()) }
        let g = String(rest.dropFirst(number.count + 1))
        guard isGenerationText(g) else { return nil }
        return (g, ())
    }

    private static func isGenerationText(_ g: String) -> Bool {
        !g.isEmpty && g.utf8.count <= 64 && g.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x61 && $0.value <= 0x7A) || $0.value == 0x2D
        }
    }

    private static func looksLikeQueue(_ data: Data) -> Bool {
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            let d = Data(line)
            if decode(d) != nil || markerGeneration(d) != nil || salvageAll(d) != nil { return true }
        }
        return false
    }

    private static func keptDamagedCopy(of data: Data, besideQueueAt url: URL, generation: String? = nil) -> URL? {
        let dir = url.deletingLastPathComponent(), base = url.lastPathComponent
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).lazy
            .filter {
                guard let bound = preservedBinding(sameFileSpelling($0, base: base, in: dir) ?? $0, base: base)
                else { return false }
                return generation == nil || bound.generation == generation
            }
            .map { dir.appendingPathComponent($0) }
            .first {
                guard case .data(let d) = readFile($0.path), ownsLoss(d, owner: base),
                      let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                      generation == nil || o["g"] as? String == generation,
                      let kept = o[unreadableBytesKey] as? String else { return false }
                return Data(base64Encoded: kept) == data
            }
    }

    private static let unreadableBytesKey = "unreadable"

    private static func looksLikeLoss(_ data: Data) -> Bool {
        guard !looksLikeQueue(data),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              o["v"] is NSNumber,
              (o["rows"] is [Any] || (o["g"] as? String).map(isGenerationText) == true) else { return false }
        return true
    }

    private static func ownsLoss(_ data: Data, owner: String?, generation: String? = nil) -> Bool {
        guard looksLikeLoss(data), let owner = owner,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }

        if let claimed = o["owner"] as? String { return foldedName(claimed) == foldedName(owner) }
        return generation != nil && o["g"] as? String == generation
    }

    static func isHeldByAKeep(_ url: URL) -> Bool {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        let dir = url.deletingLastPathComponent(), base = url.lastPathComponent
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return true }
        return names.contains { name in
            var k = stat()
            let qdir = dir.appendingPathComponent(name)
            guard isKeepDirName(name),
                  lstat(qdir.appendingPathComponent(keptEntry).path, &k) == 0,
                  k.st_ino == st.st_ino, k.st_dev == st.st_dev else { return false }
            if let origin = keepOrigin(qdir), keepBelongs(origin, to: base, in: dir) { return false }
            return true
        }
    }

    private static func canOpenQueue(_ url: URL) -> Bool {
        canOpenQueue(url, read: readFile(url.path))
    }

    private static func canOpenQueue(_ url: URL, read: FileRead) -> Bool {
        switch read {
        case .data(let data):

            let name = url.lastPathComponent

            if isReservedName(name), isHeldByAKeep(url) { return false }
            if isReservedName(name), let first = data.split(separator: 0x0A).first,
               let o = (try? JSONSerialization.jsonObject(with: Data(first))) as? [String: Any],
               let owner = o["owner"] as? String, markerGeneration(Data(first)) != nil,
               foldedName(owner) != foldedName(name) { return false }
            return !isReservedName(name) || data.isEmpty || looksLikeQueue(data)
        default: return !isReservedName(url.lastPathComponent)
        }
    }

    private static func eraseSiblings(ofQueueAt url: URL, quarantineOnly: Bool = false,
                                      keepGeneration: String? = nil) -> EraseOutcome {
        let dir = url.deletingLastPathComponent()
        let base = url.lastPathComponent
        var out = EraseOutcome()

        var names: [(String, SiblingRule)] = []
        if !quarantineOnly {
            names = [("\(base).loss", .notAQueue)]
            for slot in tempSlots {
                names.append((".\(base).loss.tmp\(slot)", .notAQueue))
                names.append((".\(base).tmp\(slot)", .ownQueueImage))
            }
        }
        let lossTempNames = Set(tempSlots.map { ".\(base).loss.tmp\($0)" })
        if let all = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for entry in all.sorted() {
                let n = sameFileSpelling(entry, base: base, in: dir) ?? entry
                if let bound = preservedBinding(n, base: base) {
                    if quarantineOnly, let keep = keepGeneration, bound.generation == keep { continue }
                    names.append((n, .notAQueue))
                } else if quarantineOnly {
                    continue
                } else if hasDecimalSuffix(n, after: ".\(base).loss.tmp-") {
                    names.append((n, .notAQueue))
                } else if hasDecimalSuffix(n, after: ".\(base).tmp-") {
                    names.append((n, .ownQueueImage))
                }
            }
        } else if FileManager.default.fileExists(atPath: dir.path) {
            out.ok = false
        }
        for (n, rule) in names {
            let path = dir.appendingPathComponent(n).path
            switch removeIfOwned(path, rule, owner: base, generation: preservedBinding(n, base: base)?.generation ?? keepGeneration) {
            case .absent: continue
            case .removed: out.removed += 1
            case .foreign:

                if rule == .ownQueueImage || rule == .legacyTemp || lossTempNames.contains(n) { out.foreignTemp.append(n) }
                else { out.foreign.append(n) }
            case .failed: out.ok = false
            }
        }
        return out
    }

    enum SiblingRule {
        case notAQueue

        case ownQueueImage

        case legacyTemp
    }
    enum SiblingRemoval { case absent, removed, foreign, failed }

    static func isOwnQueueImage(_ data: Data, owner: String? = nil) -> Bool {
        guard let owner = owner,
              let line = data.split(separator: 0x0A).first,
              let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              let named = object["owner"] as? String, foldedName(named) == foldedName(owner),
              markerGeneration(Data(line)) != nil else { return false }
        return true
    }

    static func isOwnTornLossTemp(_ data: Data, owner: String) -> Bool {
        tornLossHeader(data).map { foldedName($0.owner) == foldedName(owner) } ?? false
    }

    private static func tornLossHeader(_ data: Data, ownerMayEnd: Bool = false) -> (generation: String?, owner: String)? {
        guard (try? JSONSerialization.jsonObject(with: data)) == nil else { return nil }
        var generation: String?
        let bytes = [UInt8](data)
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
        var i = 1
        guard bytes.first == UInt8(ascii: "{") else { return nil }
        func has(_ s: String, at k: Int) -> Bool {
            let t = [UInt8](s.utf8)
            return bytes.count >= k + t.count && Array(bytes[k..<(k + t.count)]) == t
        }

        func close(from k: Int) -> Int? {
            var j = k
            while j < bytes.count {
                if bytes[j] == backslash { j += 2; continue }
                if bytes[j] == quote { return j }
                j += 1
            }
            return nil
        }
        if has("\"g\":\"", at: 1) {
            let start = 1 + 5
            guard let end = close(from: start), end + 1 < bytes.count, bytes[end + 1] == UInt8(ascii: ",")
            else { return nil }
            let gen = String(bytes: bytes[start..<end], encoding: .utf8)
            if let gen = gen, isGenerationText(gen) { generation = gen }
            else if !ownerMayEnd { return nil }
            i = end + 2
        }
        guard has("\"owner\":\"", at: i) else { return nil }
        let start = i + 9

        guard let end = close(from: start),
              end + 1 < bytes.count ? bytes[end + 1] == UInt8(ascii: ",") : ownerMayEnd,
              let named = (try? JSONSerialization.jsonObject(with: Data(bytes[(start - 1)...end]),
                                                             options: [.fragmentsAllowed])) as? String
        else { return nil }
        return (generation, named)
    }

    private static func lossNames(_ data: Data) -> (generation: String?, owner: String?) {
        if let torn = tornLossHeader(data, ownerMayEnd: true) { return (torn.generation, torn.owner) }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return ((o?["g"] as? String).flatMap { isGenerationText($0) ? $0 : nil }, o?["owner"] as? String)
    }

    static func removeIfOwned(_ path: String, _ rule: SiblingRule, owner: String? = nil, generation: String? = nil) -> SiblingRemoval {
        var st = stat()
        if lstat(path, &st) != 0 { return errno == ENOENT ? .absent : .failed }
        let regular = (st.st_mode & S_IFMT) == S_IFREG
        if rule == .legacyTemp { return .foreign }

        if rule == .notAQueue, regular, let owner = owner,
           let name = path.split(separator: "/").last,
           name.hasPrefix(".\(owner).loss.tmp") || name == "\(owner).loss",
           case .data(let d) = readFile(path), isOwnTornLossTemp(d, owner: owner) {
            let fd = open(path, O_RDONLY | O_NONBLOCK)
            guard fd >= 0 else { return errno == ENOENT ? .absent : .failed }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return .foreign }
            return unlinked(path) { q in
                guard case .data(let now) = readFile(q) else { return false }
                return isOwnTornLossTemp(now, owner: owner)
            }
        }
        do {
            guard regular else { return .foreign }
            switch readFile(path) {
            case .absent: return .absent
            case .failed:

                return .failed
            case .data(let d):
                if rule == .notAQueue ? !ownsLoss(d, owner: owner, generation: generation) : !isOwnQueueImage(d, owner: owner) { return .foreign }
            }
        }
        return unlinked(path) { q in
            guard case .data(let now) = readFile(q) else { return false }
            return rule == .notAQueue ? ownsLoss(now, owner: owner, generation: generation)
                : isOwnQueueImage(now, owner: owner)
        }
    }

    private static func unlinked(_ path: String, stillOurs: (String) -> Bool) -> SiblingRemoval {
        guard let inside = makeQuarantine(for: URL(fileURLWithPath: path)) else { return .failed }
        let q = inside.path
        beforeQuarantineMoveForTesting?(path)
        if rename(path, q) != 0 {
            let code = errno
            dropQuarantine(inside)
            return code == ENOENT ? .absent : .failed
        }
        var st = stat()
        if lstat(q, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, stillOurs(q) {
            guard unlink(q) == 0 || errno == ENOENT else { return .failed }
            dropQuarantine(inside)
            return .removed
        }
        if link(q, path) == 0 { unlink(q); dropQuarantine(inside); return .foreign }
        return .failed
    }

    public var evictedByFamily: [String: Int] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: Int] = [:]
        for r in lossRows where !Self.isUnconfirmed(r.reason) && r.reason != Self.quarantinedReason {
            if let f = LossFamilies.family(for: r.eventType) { out[f] = Self.satAdd(out[f] ?? 0, r.count) }
        }
        return out
    }
    public var evictionRefusals: Int {
        lock.lock(); defer { lock.unlock() }; return _evictionRefusals
    }

    public var count: Int { lock.lock(); defer { lock.unlock() }; return records.count }
    public var fileURL: URL { url }

    public init(url: URL, maxCount: Int, maxLossSessions: Int) {
        self.url = url
        self.maxCount = max(1, maxCount)
        self.maxLossSessions = max(1, maxLossSessions)
        let bound = max(1, maxCount)
        self.refusedEvictionCeiling = bound > Int.max / 2 ? Int.max : bound * 2
        self.nameReserved = !Self.canOpenQueue(url)

        self.governance = GovernedDomain.domain(for: url)
        governance.attach(self) { load() }
    }

    func governanceBarrier() {
        lock.lock(); lock.unlock()
    }

    func lockForGovernance() { lock.lock() }
    func unlockForGovernance() { lock.unlock() }

    func reloadForGovernance() {
        eraseGeneration &+= 1
        forgetSessionsLocked()
        _ = loadLocked()
        noteEraseLocked()
        eraseUnfinished = !records.isEmpty || !queueReadAtLoad
    }

    private func noteEraseLocked() {
        var st = stat()

        guard lstat(url.path, &st) != 0, errno == ENOENT else { return }
        if lossBlocked == nil, records.isEmpty, lossStates.isEmpty { completedErases &+= 1 }
    }

    public convenience init(url: URL, maxCount: Int = 2_000) {
        self.init(url: url, maxCount: maxCount, maxLossSessions: 256)
    }

    @discardableResult
    public func load() -> LoadReport {
        lock.lock(); defer { lock.unlock() }
        return loadLocked()
    }

    static let admissionClosedError =
        "capture admission is closed for this queue (consent withdrawn, reset owed or consent record unreadable); not enqueued"

    private static let reservedNameError =
        "queue file name is reserved for another queue's sibling files; nothing is stored here"

    private func loadLocked() -> LoadReport {
        tmpOccupiedAtLoad = false
        _ = loadBodyLocked()
        if tmpOccupiedAtLoad { _lastLoad.siblingPathOccupied = true }
        return _lastLoad
    }
    private var tmpOccupiedAtLoad = false

    private var attestation: QueueFileAttestation?

    private func loadBodyLocked() -> LoadReport {
        records = []
        generation = nil
        admissionReceipts = []
        queueUndecodedIds = []
        queueUnidentifiedLines = 0

        withheld = []
        needsSeparator = false
        unterminatedTail = nil
        pendingTornTail = nil
        var discarded = 0

        var (queueRead, readHold) = Self.readFileHolding(url.path, noFollow: true)
        nameReserved = !Self.canOpenQueue(url, read: queueRead)
        if !nameReserved {
            Self.recoverQuarantined(ofQueueAt: url)

            if Self.hasUnsettledKeep(ofQueueAt: url) {
                queueReadAtLoad = false
                attestLoadedLocked(nil, hold: readHold)
                var held = LoadReport(recovered: 0, discardedLines: 0)
                loadLossLocked(&held, queueReadable: false)
                held.lossRecordError = "a kept queue file could not be settled; nothing is written until it is"
                _lastLoad = held
                return _lastLoad
            }

            if readHold >= 0 { close(readHold) }
            (queueRead, readHold) = Self.readFileHolding(url.path, noFollow: true)
            nameReserved = !Self.canOpenQueue(url, read: queueRead)
        }

        attestLoadedLocked(nameReserved ? nil : queueRead, hold: readHold)
        if nameReserved {
            queueReadAtLoad = false
            resetLossStateLocked()
            var refused = LoadReport(recovered: 0, discardedLines: 0)
            refused.lossRecordError = Self.reservedNameError
            _lastLoad = refused
            return _lastLoad
        }

        let tmpStates = queueTmpURLs.map { Self.removeIfOwned($0.path, .ownQueueImage, owner: url.lastPathComponent) }
        tmpOccupiedAtLoad = tmpStates.contains { $0 == .foreign || $0 == .failed }
        if let names = try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) {
            for name in names where Self.hasDecimalSuffix(name, after: ".\(url.lastPathComponent).tmp-") {
                let result = Self.removeIfOwned(url.deletingLastPathComponent().appendingPathComponent(name).path,
                                               .ownQueueImage, owner: url.lastPathComponent)
                if result == .foreign || result == .failed { tmpOccupiedAtLoad = true }
            }
        }

        let data: Data
        switch queueRead {
        case .data(let d):
            data = d; queueReadAtLoad = true; queueImage = d; noteQueueIdentityLocked()
        case .absent:
            queueReadAtLoad = true
            queueFileKnown = false
            queueIdentity = nil
            queueImage = nil

            var empty = LoadReport(recovered: 0, discardedLines: 0)
            resetLossStateLocked()
            let erased = Self.eraseSiblings(ofQueueAt: url)

            GovernedDomain.keepPictures(for: url, of: nil)
            if !erased.foreignTemp.isEmpty { tmpOccupiedAtLoad = true }
            if erased.removed > 0 { empty.lossErasedWithQueue = true }
            if erased.foreign.contains("\(url.lastPathComponent).loss") {
                lossBlocked = "the loss record's path is occupied by a file that is not a loss record"
                lossBlockRetryable = true
                empty.lossRecordError = lossBlocked
            } else if !erased.ok {
                lossBlocked = "queue file absent; the files beside it could not be erased"
                lossBlockRetryable = true
                empty.lossRecordError = lossBlocked
            }
            _lastLoad = empty
            return _lastLoad
        case .failed(let code):
            queueReadAtLoad = false
            var empty = LoadReport(recovered: 0, discardedLines: 0)
            loadLossLocked(&empty, queueReadable: false)
            if empty.lossRecordError == nil {
                empty.lossRecordError = "queue unreadable, errno \(code)"
            }
            _lastLoad = empty
            return _lastLoad
        }

        let endsWithNewline = data.last == 0x0A
        let segments = data.split(separator: 0x0A).filter { !$0.isEmpty }
        var tornTail = false
        var unreadable = 0
        for (i, line) in segments.enumerated() {
            if let r = Self.decode(Data(line)) {
                switch Self.legacyIncidentScrub(r) {
                case .unchanged:
                    records.append(r)
                    if i == segments.count - 1 && !endsWithNewline { unterminatedTail = Data(line) }
                case .scrubbed(let clean):
                    records.append(clean)

                    if i == segments.count - 1 && !endsWithNewline { unterminatedTail = Data(line) }
                case .unscrubbable:
                    unreadable += 1
                    withheld.append((records.count, Data(line) + Data([0x0A])))

                    queueUndecodedIds.insert(r.eventId)
                }
                continue
            }
            if let g = Self.markerGeneration(Data(line)) {
                if generation == nil {
                    generation = g
                    admissionReceipts = Set(((try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any])?["admissions"] as? [String] ?? [])
                }
                continue
            }
            let isFinalSegment = (i == segments.count - 1)
            if isFinalSegment && !endsWithNewline {
                tornTail = true
            } else {
                unreadable += 1
                withheld.append((records.count, Data(line) + Data([0x0A])))

                if let (whole, _, unknown) = Self.salvageAll(Data(line)) {
                    for r in whole { queueUndecodedIds.insert(r.eventId) }
                    for bytes in unknown {
                        if let id = ((try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any])?["eventId"] as? String,
                           !id.isEmpty { queueUndecodedIds.insert(id) } else { queueUnidentifiedLines += 1 }
                    }
                } else if let id = ((try? JSONSerialization.jsonObject(with: Data(line)))
                                as? [String: Any])?["eventId"] as? String, !id.isEmpty {
                    queueUndecodedIds.insert(id)
                } else {
                    queueUnidentifiedLines += 1
                }
            }
        }
        discarded = unreadable + (tornTail ? 1 : 0)

        needsSeparator = !endsWithNewline && !tornTail && !segments.isEmpty
        var report = LoadReport(recovered: records.count, discardedLines: discarded)
        report.unreadableLines = unreadable

        var lossTemps = lossTmpURLs
        if let names = try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) {
            lossTemps += names.filter { Self.hasDecimalSuffix($0, after: ".\(url.lastPathComponent).loss.tmp-") }
                .map { url.deletingLastPathComponent().appendingPathComponent($0) }
        }
        for temp in lossTemps {
            let result = Self.removeIfOwned(temp.path, .notAQueue, owner: url.lastPathComponent, generation: generation)
            if result == .foreign || result == .failed { tmpOccupiedAtLoad = true }
        }

        if tornTail {
            let keep = data.lastIndex(of: 0x0A)
                .map { data.distance(from: data.startIndex, to: $0) + 1 } ?? 0
            needsSeparator = true
            pendingTornTail = Data(data[data.index(data.startIndex, offsetBy: keep)...])
        }

        GovernedDomain.keepPictures(for: url, of: generation)
        loadLossLocked(&report, queueReadable: true)
        deriveLossStatesLocked()
        _lastLoad = report
        if reclaimOnDisk != nil { resolveReclaimLocked() }
        return _lastLoad
    }

    @discardableResult
    public func append(_ record: QueuedRecord) throws -> EvictionResult? {
        lock.lock(); defer { lock.unlock() }

        appendOutcomeUnknown = false
        takeBackRefusedLocked(record)
        do {
            let result = try appendLocked(record)
            noteQueuedLocked(record)
            return result
        } catch {
            if case QueueError.admissionUnconfirmed = error { appendOutcomeUnknown = true }
            noteRefusedLocked(eventId: record.eventId, eventType: record.eventType, sessionId: record.sessionId,
                              sequence: record.sequence, explicitEnd: Self.isExplicitEnd(record))
            throw error
        }
    }

    private func appendLocked(_ record: QueuedRecord) throws -> EvictionResult? {
        let line = try Self.encode(record)
        releaseErasedAttestationLocked()

        if nameReserved { _ = loadLocked() }
        if nameReserved { throw QueueError.replaceFailed(Self.reservedNameError) }
        recoverLocked()

        if nameReserved { throw QueueError.replaceFailed(Self.reservedNameError) }
        if !queueReadAtLoad {
            throw QueueError.replaceFailed("queue file could not be read; not enqueued")
        }

        if !governance.admitsAppend {
            throw QueueError.replaceFailed(Self.admissionClosedError)
        }

        if mayBeOwnRestoreInProgressLocked() {
            throw QueueError.replaceFailed("the queue file may be a restore of this queue still being written; nothing is written until it is read whole; not enqueued")
        }
        guard terminatePartialSnapshotLocked() else {
            throw QueueError.replaceFailed("the queue file is not the one read, or its owed separator could not be written; not enqueued")
        }
        if let why = lossBlocked, !(why == Self.partialSnapshotLoss && pendingTornTail != nil) {
            throw QueueError.replaceFailed("loss record could not be read (\(why)); not enqueued")
        }

        if reclaimOnDisk != nil { resolveReclaimLocked() }
        if reclaimOnDisk != nil {
            throw QueueError.replaceFailed("an unreadable-line reclaim is not resolved yet; not enqueued")
        }

        if !lossUnsettledIds.isEmpty {
            try? writeLossLocked(pendingReason: nil, pending: [])
            if lossUnsettledIds.contains(record.eventId) {
                throw QueueError.replaceFailed(
                    "loss record still names this event id as destroyed and could not be settled")
            }
        }
        if admissionReceipts.contains(record.eventId),
           let existing = records.first(where: { $0.eventId == record.eventId }) {
            guard try Self.encode(existing) == line else {
                throw QueueError.replaceFailed("admission receipt ID reused with different content")
            }
            guard syncDirectoryLocked(of: url) else {
                throw QueueError.admissionUnconfirmed(eventId: record.eventId)
            }
            queueNameUnsynced = false

            if !lossUnsettledIds.isEmpty { try? writeLossLocked(pendingReason: nil, pending: []) }
            return nil
        }

        let finishedExisting = try finishUnterminatedRecordLocked(line)

        let atCeiling = !finishedExisting && records.count >= refusedEvictionCeiling
        let candidate = finishedExisting ? records : records + [record]
        if atCeiling && records.contains(where: { $0.eventId == record.eventId }) {
            throw QueueError.replaceFailed("duplicate event ids at hard ceiling; not enqueued")
        }

        let claimed = protectedEventIdsLocked()
        if !finishedExisting, candidate.count > maxCount,
           records.lazy.filter({ claimed.contains($0.eventId) }).count >= maxCount {
            _evictionRefusals += 1
            throw QueueError.replaceFailed("queue_full: every record is being sent or claimed; not enqueued")
        }

        if !atCeiling && !finishedExisting {
            try appendLineLocked(line)
            records.append(record)
        }
        guard candidate.count > maxCount else { return nil }
        let free = claimed.isEmpty ? candidate : candidate.filter { !claimed.contains($0.eventId) }
        let room = maxCount - (candidate.count - free.count)
        let planned = room > 0 ? evictToFit(free, maxCount: room)
            : EvictionResult(kept: candidate.map { $0.eventId }, droppedByEventType: [:],
                             reason: "queue_full", refused: "protected_records")
        let result = claimed.isEmpty ? planned
            : planned.refused != nil
            ? EvictionResult(kept: candidate.map { $0.eventId }, droppedByEventType: planned.droppedByEventType,
                             reason: planned.reason, refused: planned.refused)
            : EvictionResult(kept: candidate.map { $0.eventId }.filter(Set(planned.kept).union(claimed).contains),
                             droppedByEventType: planned.droppedByEventType, reason: planned.reason,
                             droppedByFamily: planned.droppedByFamily)
        if let why = result.refused {
            _evictionRefusals += 1
            if atCeiling { throw QueueError.replaceFailed("eviction refused: \(why); not enqueued") }
            return result
        }

        let keep = Set(result.kept)
        if atCeiling && !keep.contains(record.eventId) {
            throw QueueError.replaceFailed("incoming record would be evicted before admission; not enqueued")
        }
        let survivors = candidate.filter { keep.contains($0.eventId) }

        let victims = candidate.filter { !keep.contains($0.eventId) }.map(LossVictim.init)
        func refusal(_ why: String) throws -> EvictionResult {
            if atCeiling { throw QueueError.replaceFailed("eviction failed: \(why); not enqueued") }
            _evictionRefusals += 1
            return EvictionResult(kept: records.map { $0.eventId },
                                  droppedByEventType: [:],
                                  reason: result.reason,
                                  refused: why)
        }

        if victims.isEmpty || survivors.count > maxCount {
            return try refusal("duplicate_event_id")
        }
        var actual = result
        if victims.count != result.droppedByEventType.values.reduce(0, +) {
            var byType: [String: Int] = [:], byFamily: [String: Int] = [:]
            for v in victims {
                byType[v.eventType, default: 0] += 1
                if let f = LossFamilies.family(for: v.eventType) { byFamily[f, default: 0] += 1 }
            }
            actual = EvictionResult(kept: survivors.map { $0.eventId },
                                    droppedByEventType: byType, reason: result.reason,
                                    droppedByFamily: byFamily)
        }

        let marker = generation ?? Self.newGeneration()
        let prepared: PreparedQueue
        do { prepared = try prepareQueueLocked(survivors, marker: marker, admission: atCeiling ? record.eventId : nil) }
        catch { return try refusal("rewrite_failed") }
        do {
            try writeLossLocked(pendingReason: result.reason, pending: victims,
                                queueInode: prepared.inode, durableName: true, bind: marker)
        } catch {
            Self.discardPrepared(prepared)
            return try refusal("loss_record_failed")
        }
        afterEvictionIntentForTesting?()
        let directorySynced: Bool
        do {
            directorySynced = try publishQueueLocked(prepared, survivors, marker: marker)
        } catch {
            Self.discardPrepared(prepared)

            do { try writeLossLocked(pendingReason: nil, pending: []) }
            catch { lossIntentStale = true }
            return try refusal("rewrite_failed")
        }

        foldLossLocked(victims, reason: result.reason)
        if directorySynced {
            do { try writeLossLocked(pendingReason: nil, pending: []) }
            catch { lossUnsettledIds.formUnion(victims.map { $0.eventId }) }
        } else {
            lossUnsettledIds.formUnion(victims.map { $0.eventId })
        }
        if atCeiling && !directorySynced {
            throw QueueError.admissionUnconfirmed(eventId: record.eventId)
        }
        return actual
    }

    private func recoverLocked() {
        var st = stat()
        if queueFileKnown, queueReadAtLoad, lstat(url.path, &st) != 0, errno == ENOENT { _ = loadLocked() }

        else if queueReadAtLoad, lstat(url.path, &st) == 0, queueFileChangedLocked(st) { _ = loadLocked() }
        if !queueReadAtLoad || (lossBlocked != nil && lossBlockRetryable) { _ = loadLocked() }
        settleUnboundDamageLocked()
    }

    private func finishUnterminatedRecordLocked(_ line: Data) throws -> Bool {
        guard needsSeparator, let tail = unterminatedTail, tail + Data([0x0A]) == line else { return false }
        defer { noteQueueIdentityLocked() }
        do {
            try Self.appendLine(Data([0x0A]), toPath: url.path, truncate: rollbackTruncate,
                                admit: reservedAdmitLocked())
            noteAppendedLocked(Data([0x0A]))
            needsSeparator = false
            unterminatedTail = nil
        } catch is ReservedRefusal {
            nameReserved = true
            throw QueueError.replaceFailed(Self.reservedNameError)
        } catch let failed as AppendNotRolledBack where failed.landed == Data([0x0A]) {
            noteAppendedLocked(Data([0x0A]))
            needsSeparator = false
            unterminatedTail = nil
        } catch let failed as AppendNotRolledBack {
            if let landed = failed.landed { noteAppendedLocked(landed) } else { queueImage = nil }
        } catch {
        }
        return true
    }

    private func appendLineOnceLocked(_ line: Data) throws {
        defer { noteQueueIdentityLocked() }
        let payload = needsSeparator ? Data([0x0A]) + line : line
        let failAfter = failNextAppendAfterBytesForTesting
        failNextAppendAfterBytesForTesting = nil
        let truncate: (Int32, off_t) -> Int32 = failAppendRollbackForTesting ? { _, _ in -1 } : rollbackTruncate

        if !queueFileKnown { queueImage = Data() }
        do {
            try createWithRememberedAttributesLocked()
            try Self.appendLine(payload, toPath: url.path, truncate: truncate, failAfter: failAfter,
                                failCode: failNextAppendCodeForTesting, admit: reservedAdmitLocked(), created: { self.attestCreatedLocked($0) })
            noteAppendedLocked(payload)
            needsSeparator = false
            unterminatedTail = nil
            withholdTerminatedTornTail()
        } catch let unheld as CreatedUnheld {
            queueReadAtLoad = false
            throw QueueError.openFailed(code: unheld.code)
        } catch is ReservedRefusal {
            nameReserved = true
            throw QueueError.replaceFailed(Self.reservedNameError)
        } catch let failed as AppendNotRolledBack {
            if let landed = failed.landed { noteAppendedLocked(landed) } else { queueImage = nil }
            guard let landed = failed.landed else {
                needsSeparator = true
                unterminatedTail = nil
                withholdTerminatedTornTail()
                appendOutcomeUnknown = true
                throw failed.write
            }

            if payload.first == 0x0A && landed.first == 0x0A { withholdTerminatedTornTail() }
            if landed == payload.dropLast() {
                needsSeparator = true
                unterminatedTail = line.dropLast()
                return
            }

            if !landed.isEmpty {
                needsSeparator = landed.last != 0x0A
                unterminatedTail = nil

                let stranded = payload.first == 0x0A && landed.first == 0x0A
                    ? landed.dropFirst() : landed[...]
                if !stranded.isEmpty {
                    withheld.append((records.count, Data(stranded) + Data([0x0A])))
                }
            }
            throw failed.write
        }
    }

    @discardableResult
    private func terminatePartialSnapshotLocked() -> Bool {
        guard lossBlocked == Self.partialSnapshotLoss, pendingTornTail != nil, needsSeparator else { return true }
        guard !mayBeOwnRestoreInProgressLocked() else { return false }
        guard writeSnapshotSeparatorLocked() else { return false }
        _ = loadLocked()

        return queueReadAtLoad && !nameReserved
    }

    private func mayBeOwnRestoreInProgressLocked() -> Bool {
        guard lossBlocked == Self.partialSnapshotLoss, generation == nil,
              let torn = pendingTornTail, let image = queueImage,
              Data(image.drop(while: { $0 == 0x0A })) == torn else { return false }
        if partialSnapshotClaimsUnknown { return true }
        return partialSnapshotClaims.contains {
            Self.couldStartGenerationLine(torn, generation: $0, owner: url.lastPathComponent)
        }
    }

    static func couldStartGenerationLine(_ bytes: Data, generation g: String, owner: String) -> Bool {
        let b = [UInt8](bytes)
        guard !b.isEmpty, !b.contains(0x0A) else { return false }
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        if b.count < bom.count && bom.starts(with: b) { return true }
        var i = b.starts(with: bom) ? bom.count : 0
        func ws() { while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0D { i += 1 } }

        func string() -> [UInt8]? {
            var raw: [UInt8] = []
            while i < b.count {
                let c = b[i]; i += 1
                if c == 0x5C {
                    raw.append(c)
                    if i == b.count { return nil }
                    raw.append(b[i]); i += 1
                    continue
                }
                if c == 0x22 { return raw }
                raw.append(c)
            }
            return nil
        }
        func text(_ raw: [UInt8]) -> String? {
            (try? JSONSerialization.jsonObject(with: Data([0x22] + raw + [0x22]), options: [.fragmentsAllowed])) as? String
        }

        func decoded(_ partial: ArraySlice<UInt8>) -> [UInt8]? {
            var known: [UInt8] = []
            let p = Array(partial)
            var k = 0
            scan: while k < p.count {
                guard p[k] == 0x5C else { known.append(p[k]); k += 1; continue }
                guard k + 1 < p.count else { break scan }
                switch p[k + 1] {
                case 0x22, 0x5C, 0x2F: known.append(p[k + 1]); k += 2
                case 0x62: known.append(0x08); k += 2
                case 0x66: known.append(0x0C); k += 2
                case 0x6E: known.append(0x0A); k += 2
                case 0x72: known.append(0x0D); k += 2
                case 0x74: known.append(0x09); k += 2
                case 0x75:
                    guard k + 6 <= p.count else { break scan }
                    guard let v = UInt32(String(decoding: p[(k + 2)..<(k + 6)], as: UTF8.self), radix: 16)
                    else { return nil }
                    known.append(v < 0x80 ? UInt8(v) : 0xFF)
                    k += 6
                default: return nil
                }
            }
            return known
        }
        func canBecome(_ partial: ArraySlice<UInt8>, _ want: [String]) -> Bool {
            guard let known = decoded(partial) else { return false }
            return want.contains { Array($0.utf8).starts(with: known) }
        }

        func canBecomeSettling(_ partial: ArraySlice<UInt8>) -> Bool {
            guard let known = decoded(partial) else { return false }
            let head = Array(settlingHead(g).utf8)
            if head.starts(with: known) { return true }
            guard known.starts(with: head), known.count - head.count <= 8 else { return false }
            return isSettlingTail(String(decoding: known[head.count...], as: UTF8.self))
        }
        let keys = ["g", "tsq", "owner", "admissions"]
        ws(); if i == b.count { return true }
        guard b[i] == 0x7B else { return false }
        i += 1
        var seen = Set<String>()
        while true {
            ws(); if i == b.count { return true }
            if b[i] == 0x7D {
                i += 1; ws()
                guard i == b.count, seen.contains("g"), seen.contains("tsq") else { return false }
                return !seen.contains("admissions") || seen.contains("owner")
            }
            if !seen.isEmpty {
                guard b[i] == 0x2C else { return false }
                i += 1; ws(); if i == b.count { return true }
            }
            guard b[i] == 0x22 else { return false }
            i += 1
            let keyStart = i
            guard let rawKey = string() else { return canBecome(b[keyStart...], keys) }
            guard let key = text(rawKey), keys.contains(key) else { return false }
            ws(); if i == b.count { return true }
            guard b[i] == 0x3A else { return false }
            i += 1; ws(); if i == b.count { return true }
            switch key {
            case "g", "owner":
                guard b[i] == 0x22 else { return false }
                i += 1
                let valueStart = i
                guard let raw = string() else {
                    return key == "owner" || canBecome(b[valueStart...], [g]) || canBecomeSettling(b[valueStart...])
                }
                guard let v = text(raw) else { return false }

                if key == "g" { guard v == g || settles(g, into: v) else { return false } }
                else { guard foldedName(v) == foldedName(owner) else { return false } }
            case "tsq":
                let s = i
                while i < b.count, b[i] == 0x2B || b[i] == 0x2D || b[i] == 0x2E || b[i] == 0x45 || b[i] == 0x65
                        || (b[i] >= 0x30 && b[i] <= 0x39) { i += 1 }
                if i == b.count { return true }
                guard i > s, let d = Double(String(decoding: b[s..<i], as: UTF8.self)), d == 1 else { return false }
            default:
                guard b[i] == 0x5B else { return false }
                i += 1
                var first = true
                while true {
                    ws(); if i == b.count { return true }
                    if b[i] == 0x5D { i += 1; break }
                    if !first {
                        guard b[i] == 0x2C else { return false }
                        i += 1; ws(); if i == b.count { return true }
                    }
                    guard b[i] == 0x22 else { return false }
                    i += 1
                    if string() == nil { return true }
                    first = false
                }
            }
            seen.insert(key)
        }
    }

    var beforeSnapshotSeparatorOpenForTesting: (() -> Void)?

    var beforeSnapshotSeparatorWriteForTesting: (() -> Void)?

    var failSnapshotSeparatorWriteForTesting = false

    private func writeSnapshotSeparatorLocked() -> Bool {
        beforeSnapshotSeparatorOpenForTesting?()
        let fd = open(url.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if Self.isReservedName(url.lastPathComponent) {
            guard flock(fd, LOCK_EX) == 0, Self.stillOwnedLocked(url, fd: fd) else { return false }
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, queueIdentity != nil,
              !queueFileChangedLocked(st), queueContentLocked(fd: fd) == .same,
              stillAtPathLocked(fd, since: st) else { return false }
        beforeSnapshotSeparatorWriteForTesting?()
        var newline: UInt8 = 0x0A
        while true {
            let n: Int
            if failSnapshotSeparatorWriteForTesting {
                errno = ENOSPC; n = -1
            } else {
                #if canImport(Darwin)
                n = Darwin.write(fd, &newline, 1)
                #else
                n = Glibc.write(fd, &newline, 1)
                #endif
            }
            if n == 1 { return true }
            if n < 0 && errno == EINTR { continue }
            return false
        }
    }

    private func withholdTerminatedTornTail() {
        guard let t = pendingTornTail else { return }
        withheld.append((records.count, t + Data([0x0A])))
        pendingTornTail = nil
    }

    public func headBatch(budgetBytes: Int64 = ChunkBounds.defaultBodyBudgetBytes,
                          maxRecords: Int = ChunkBounds.maxRecordsPerChunk) -> ChunkBatch? {
        servedHeadBatch(budgetBytes: budgetBytes, maxRecords: maxRecords).batch
    }

    func servedHeadBatch(budgetBytes: Int64, maxRecords: Int, skipping: [String] = [],
                         only session: String? = nil, holding: Set<String> = [])
        -> (batch: ChunkBatch?, withheld: Bool, held: Bool, eraseGeneration: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard !eraseUnfinished, servableLocked() else { return (nil, true, false, eraseGeneration) }
        let held = heldRecordIdsLocked(holding)
        let batch = headBatchLocked(budgetBytes: budgetBytes, maxRecords: maxRecords, skipping: skipping,
                                    only: session, held: held)
        let waits = batch == nil && records.contains {
            held.contains($0.eventId) && (session == nil || $0.sessionId == session)
        }
        return (batch, false, waits, eraseGeneration)
    }

    private func heldRecordIdsLocked(_ holding: Set<String>) -> Set<String> {
        guard !holding.isEmpty else { return [] }
        let held = records.filter { holding.contains($0.eventType) }
        var ids = Set(held.map { $0.eventId })
        for (id, st) in lossStates where st.disabled == nil {
            guard let c = st.pending, c.kind == .delivery, let first = c.firstSequence,
                  first <= c.throughSequence else { continue }
            let covered = first...c.throughSequence
            guard held.contains(where: { $0.sessionId == id && covered.contains($0.sequence) }) else { continue }
            ids.formUnion(records.lazy.filter {
                $0.sessionId == id && (covered.contains($0.sequence) || first == 0)
            }.map { $0.eventId })
        }
        return ids
    }

    func stillServes(_ batch: ChunkBatch, servedAt: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard servedAt == eraseGeneration, !eraseUnfinished else { return false }
        guard servableLocked() else { return false }
        let covered = Set(batch.records.map { $0.eventId })
        guard batch.prefixStillMatches(canonicalOrder(records).filter { covered.contains($0.eventId) })
        else { return false }
        admittedInFlight += 1

        inFlightIds.formUnion(covered)
        return true
    }

    func recordQuota(key: String, session: String, reset: Date, now: Date, servedAt: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard servedAt == eraseGeneration else { return false }
        return governance.monthlyQuota.refuse(key: key, session: session, reset: reset,
                                               now: now, records: records)
    }

    func endAdmission() {
        lock.lock(); defer { lock.unlock() }
        admittedInFlight -= 1
        if admittedInFlight == 0 { inFlightIds = [] }
    }

    /// Result of erasing the queue.
    public struct QueueEraseResult: Equatable {
        public let filesErased: Bool

        public let uploadAdmittedBeforeErase: Bool
    }

    @discardableResult
    public func erase() -> QueueEraseResult {
        lock.lock(); defer { lock.unlock() }
        eraseGeneration &+= 1
        afterEraseGenerationBumpForTesting?()
        let ok = Self.eraseFiles(forQueueAt: url)
        if ok { forgetSessionsLocked() }
        _ = loadLocked()
        noteEraseLocked()
        eraseUnfinished = !ok && (!records.isEmpty || !queueReadAtLoad)
        return QueueEraseResult(filesErased: ok, uploadAdmittedBeforeErase: admittedInFlight > 0)
    }

    private func headBatchLocked(budgetBytes: Int64, maxRecords: Int,
                                 skipping: [String] = [], only session: String? = nil,
                                 held: Set<String> = []) -> ChunkBatch? {
        let all = canonicalOrder(session == nil && held.isEmpty ? records : records.filter {
            (session == nil || $0.sessionId == session) && !held.contains($0.eventId)
        })

        let skipped = Set(skipping)
        var ordered = skipped.isEmpty ? all : all.filter { !skipped.contains($0.sessionId) }
        if ordered.isEmpty, !all.isEmpty {
            let present = Set(all.map { $0.sessionId })
            let turn = skipping.first(where: present.contains) ?? all[0].sessionId
            ordered = all.filter { $0.sessionId == turn }
        }
        guard let first = ordered.first else { return nil }
        let owner = first.sessionId

        let run = ordered.prefix { $0.sessionId == owner }.enumerated()
            .sorted { ($0.element.sequence, $0.offset) < ($1.element.sequence, $1.offset) }.map { $0.element }
        var owned: [QueuedRecord] = []
        for r in run {
            if let prev = owned.last, r.eventId != prev.eventId,
               prev.sequence == Int64.max || r.sequence != prev.sequence + 1 { break }
            owned.append(r)
        }
        func fitting(_ rs: [QueuedRecord]) -> Int {
            ChunkBounds.boundedCount(sessionIdUtf8Len: owner.utf8.count,
                                     recordSizes: rs.map { $0.bytes.count },
                                     budgetBytes: budgetBytes,
                                     maxRecords: maxRecords)
        }

        if let p = lossStates.first(where: { $0.id == owner })?.state, p.disabled == nil, let c = p.pending,
           c.kind == .delivery, c.firstSequence == owned.first?.sequence,
           let end = owned.lastIndex(where: { $0.sequence == c.throughSequence }) {
            let claimed = Array(owned[...end])
            if fitting(claimed) == claimed.count { return ChunkBatch(sessionId: owner, records: canonicalOrder(claimed)) }
        }
        let n = fitting(owned)
        guard n > 0 else { return nil }
        return ChunkBatch(sessionId: owner, records: canonicalOrder(Array(owned.prefix(n))))
    }

    @discardableResult
    public func removeDelivered(_ batch: ChunkBatch) throws -> Bool {
        try removeDelivered(batch, servedAt: nil)
    }

    func removeDelivered(_ batch: ChunkBatch, servedAt: UInt64?) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let servedAt = servedAt, servedAt != eraseGeneration { return false }
        return try removeLocked(batch, lostAs: nil)
    }

    func quarantine(_ batch: ChunkBatch, servedAt: UInt64? = nil) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let servedAt = servedAt, servedAt != eraseGeneration { return false }

        let before = lossStateLocked(batch.sessionId)
        if before.sentUnclaimedThrough != nil {
            var st = before
            st.sentUnclaimedThrough = nil
            setLossStateLocked(batch.sessionId, st)
        }
        func restore() {
            guard let u = before.sentUnclaimedThrough else { return }
            var st = lossStateLocked(batch.sessionId)
            st.sentUnclaimedThrough = u
            setLossStateLocked(batch.sessionId, st)
        }
        do {
            let gone = try removeLocked(batch, lostAs: Self.quarantinedReason)
            if !gone { restore() }
            return gone
        } catch { restore(); throw error }
    }

    private func removeLocked(_ batch: ChunkBatch, lostAs reason: String?) throws -> Bool {
        recoverLocked()

        if nameReserved { throw QueueError.replaceFailed(Self.reservedNameError) }
        if !queueReadAtLoad {
            throw QueueError.replaceFailed("queue file could not be read; delivery not applied")
        }

        if lossBlocked == Self.partialSnapshotLoss {
            let covered = Set(batch.records.map { $0.eventId })
            guard batch.prefixStillMatches(canonicalOrder(records).filter { covered.contains($0.eventId) })
            else { return false }
            terminatePartialSnapshotLocked()
        }
        if let why = lossBlocked {
            throw QueueError.replaceFailed("loss record could not be read (\(why)); delivery not applied")
        }

        if lossIntentStale || !lossUnsettledIds.isEmpty {
            do { try writeLossLocked(pendingReason: nil, pending: []) }
            catch { throw QueueError.replaceFailed("loss record is stale and could not be rewritten") }
        }
        let covered = Set(batch.records.map { $0.eventId })
        let present = canonicalOrder(records).filter { covered.contains($0.eventId) }
        guard batch.prefixStillMatches(present) else { return false }
        let survivors = records.filter { !covered.contains($0.eventId) }

        guard let why = reason else { try rewriteLocked(survivors); return true }
        let victims = present.map(LossVictim.init)
        let marker = generation ?? Self.newGeneration()
        let prepared = try prepareQueueLocked(survivors, marker: marker)
        do {
            try writeLossLocked(pendingReason: why, pending: victims, queueInode: prepared.inode, bind: marker)
        } catch { Self.discardPrepared(prepared); throw error }
        let synced: Bool
        do { synced = try publishQueueLocked(prepared, survivors, marker: marker) }
        catch {
            Self.discardPrepared(prepared)
            do { try writeLossLocked(pendingReason: nil, pending: []) } catch { lossIntentStale = true }
            throw error
        }
        foldLossLocked(victims, reason: why)

        if !synced || (try? writeLossLocked(pendingReason: nil, pending: [])) == nil {
            lossUnsettledIds.formUnion(victims.map { $0.eventId })
        }
        return true
    }

    enum ClaimDecision: Equatable { case attach(LossCheckpointClaim), omit(String) }

    func lossClaim(for batch: ChunkBatch, projectId: String, resumed: Bool) -> ClaimDecision {
        lock.lock(); defer { lock.unlock() }
        recoverLocked()

        guard !nameReserved, queueReadAtLoad, lossBlocked == nil else { return .omit("no_loss_authority") }

        let covered = Set(batch.records.map { $0.eventId })
        guard batch.prefixStillMatches(canonicalOrder(records).filter { covered.contains($0.eventId) }),
              let first = batch.records.map({ $0.sequence }).min(), first >= 0, let last = batch.records.map({ $0.sequence }).max(),
              last - first == Int64(Set(batch.records.map { $0.sequence }).count - 1)
        else { return .omit("batch_not_contiguous_or_moved") }
        var st = lossStateLocked(batch.sessionId)
        if st.disabled != nil { return .omit("disabled") }

        func unclaimed(_ why: String) -> ClaimDecision { .omit(why) }

        let passes = records.contains { $0.sessionId == batch.sessionId && $0.sequence < first }

        if let p = st.projectId, p != projectId.lowercased() { return unclaimed("another_project") }
        if let p = st.pending {
            if st.holdsPending { return unclaimed("claim_held") }
            return p.rides(batch) ? .attach(p) : unclaimed("claim_pending")
        }
        if st.passedHeldRecord || passes { return unclaimed("passed_held_record") }
        if resumed { return unclaimed("resumed_without_claim") }
        switch st.claim(sessionId: batch.sessionId, first: first, last: last) {
        case .failure(let e):
            if e.reason == .intervalMismatch {
                st.disable(e.reason.rawValue)
                setLossStateLocked(batch.sessionId, st)

                try? persistLossStatesLocked()
            }
            return .omit(e.reason.rawValue)
        case .success(let claim):
            let before = lossStates
            let unclaimedBefore = st.sentUnclaimedThrough
            st.pending = claim
            st.sentUnclaimedThrough = nil
            st.projectId = projectId.lowercased()
            setLossStateLocked(batch.sessionId, st)
            do { try persistLossStatesLocked() } catch {
                lossStates = before
                return unclaimed("claim_not_durable")
            }
            newClaim = (claim.checkpointId, unclaimedBefore, 0)
            return .attach(claim)
        }
    }

    private var newClaim: (id: String, unclaimedThrough: Int64?, sends: Int)?

    func noteClaimSent(_ claim: LossCheckpointClaim) {
        lock.lock(); defer { lock.unlock() }
        if newClaim?.id == claim.checkpointId { newClaim?.sends += 1 }
    }

    private var unclaimedSend: (sessionId: String, chunkId: String, before: LossSessionState, sends: Int)?

    private var takeBackUnsettled = false

    func noteUnclaimedSend(_ batch: ChunkBatch, servedAt: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard servedAt == eraseGeneration else { return false }
        let id = batch.sessionId, sequences = batch.records.map { $0.sequence }
        var st = lossStateLocked(id)

        guard !nameReserved, queueReadAtLoad, lossBlocked == nil, st.disabled == nil, st.pending?.rides(batch) != true,
              let first = sequences.min(), let last = sequences.max() else { return true }
        let before = st
        if records.contains(where: { $0.sessionId == id && $0.sequence < first }) { st.passedHeldRecord = true }
        if last > max(st.sentUnclaimedThrough ?? -1, st.acknowledgedThrough) { st.sentUnclaimedThrough = last }
        if st == before, !(takeBackUnsettled && st.passedHeldRecord) {
            if unclaimedSend?.chunkId == batch.chunkId { unclaimedSend?.sends += 1 }
            else if unclaimedSend?.sessionId == id { unclaimedSend = nil }
            return true
        }
        let all = lossStates
        setLossStateLocked(id, st)
        do { try persistLossStatesLocked(); takeBackUnsettled = false } catch {
            if st.passedHeldRecord, !before.passedHeldRecord || takeBackUnsettled { lossStates = all; return false }
        }
        unclaimedSend = (id, batch.chunkId, before, 1)
        return true
    }

    func takeBackUnclaimedSend(_ batch: ChunkBatch, servedAt: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard servedAt == eraseGeneration, let mine = unclaimedSend, mine.chunkId == batch.chunkId, mine.sends == 1,
              let at = lossStates.firstIndex(where: { $0.id == batch.sessionId }) else { return false }
        let before = lossStates
        lossStates[at].state.passedHeldRecord = mine.before.passedHeldRecord
        lossStates[at].state.sentUnclaimedThrough = mine.before.sentUnclaimedThrough
        do { try persistLossStatesLocked() } catch { lossStates = before; takeBackUnsettled = true; return false }
        unclaimedSend = nil
        return true
    }

    func wouldOvertake(budgetBytes: Int64, maxRecords: Int, skipping: [String], only session: String?,
                       holding: Set<String>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !eraseUnfinished, servableLocked(),
              let batch = headBatchLocked(budgetBytes: budgetBytes, maxRecords: maxRecords, skipping: skipping,
                                          only: session, held: heldRecordIdsLocked(holding)),
              let first = batch.records.map({ $0.sequence }).min() else { return false }
        let st = lossStateLocked(batch.sessionId)
        return st.disabled == nil && !st.passedHeldRecord
            && records.contains { $0.sessionId == batch.sessionId && $0.sequence < first }
    }

    func takeBackClaim(_ claim: LossCheckpointClaim, refusedSends: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let mine = newClaim, mine.id == claim.checkpointId, mine.sends == refusedSends,
              let at = lossStates.firstIndex(where: { $0.id == claim.sessionId }),
              lossStates[at].state.pending == claim else { return }
        let before = lossStates
        lossStates[at].state.pending = nil
        lossStates[at].state.sentUnclaimedThrough = mine.unclaimedThrough
        do { try persistLossStatesLocked(); newClaim = nil } catch { lossStates = before }
    }

    func eventlessClaim(projectId: String, session: String? = nil, finality: Bool, skipping held: Set<String>)
        -> (claim: LossCheckpointClaim, servedAt: UInt64)? {
        lock.lock(); defer { lock.unlock() }

        guard lossStates.contains(where: { $0.state.pending != nil || finality }) else { return nil }

        guard !eraseUnfinished, servableLocked(), !nameReserved, lossBlocked == nil else { return nil }
        for (id, state) in lossStates where session == nil || id == session {
            guard state.disabled == nil, state.projectId == projectId.lowercased() else { continue }
            if let p = state.pending {
                if state.holdsPending || held.contains(p.checkpointId) { continue }
                if records.contains(where: { $0.sessionId == id && $0.sequence <= p.throughSequence }) { continue }
                admittedInFlight += 1
                return (p, eraseGeneration)
            }
            guard finality, let claim = state.finalityClaim(sessionId: id),
                  !records.contains(where: { $0.sessionId == id }) else { continue }
            let before = lossStates
            var st = state
            st.pending = claim
            setLossStateLocked(id, st)
            do { try persistLossStatesLocked() } catch { lossStates = before; continue }
            admittedInFlight += 1
            return (claim, eraseGeneration)
        }
        return nil
    }

    @discardableResult
    func settleLossCheckpoint(_ ack: LossCheckpointAck, servedAt: UInt64? = nil) -> LossSessionState.Settlement {
        lock.lock(); defer { lock.unlock() }
        if let servedAt = servedAt, servedAt != eraseGeneration { return .mismatch }
        recoverLocked()
        guard let at = lossStates.firstIndex(where: { $0.id == ack.sessionId }) else { return .mismatch }
        let before = lossStates
        let result = lossStates[at].state.settle(ack)
        if result == .settled {
            do { try persistLossStatesLocked() } catch { lossStates = before; return .mismatch }
        }
        return result
    }

    func requestSessionEnd(_ sessionId: String) throws {
        lock.lock(); defer { lock.unlock() }
        recoverLocked()
        let before = lossStates
        var st = lossStateLocked(sessionId)
        st.terminalRequested = true
        setLossStateLocked(sessionId, st)
        do { try persistLossStatesLocked() } catch { lossStates = before; throw error }
    }

    func noteNotRepresentable(_ event: MobileEvent) {
        lock.lock(); defer { lock.unlock() }
        recoverLocked()
        noteRefusedLocked(event)
    }

    private func noteRefusedLocked(_ event: MobileEvent) {
        appendOutcomeUnknown = false
        noteRefusedLocked(eventId: event.eventId, eventType: event.eventType.rawValue, sessionId: event.sessionId,
                          sequence: Int64(event.sequence),
                          explicitEnd: event.eventType == .sessionEnd && event.endReason == .manual)
    }

    func lossState(_ sessionId: String) -> LossSessionState? {
        lock.lock(); defer { lock.unlock() }
        return lossStates.first { $0.id == sessionId }?.state
    }

    private func lossStateLocked(_ id: String) -> LossSessionState {
        if let known = lossStates.first(where: { $0.id == id }) { return known.state }
        var st = LossSessionState()

        if stoppedByDamage.contains(id) { st.disable(Self.lossRecordUnreadable) }
        return st
    }

    private func setLossStateLocked(_ id: String, _ st: LossSessionState) {
        if let i = lossStates.firstIndex(where: { $0.id == id }) { lossStates[i].state = st }
        else { lossStates.append((id, st)) }
    }

    static let idleLossStates = 32

    @discardableResult
    private func boundLossStatesLocked() -> Bool {
        let before = lossStates.count
        guard before > min(Self.idleLossStates, maxLossSessions) else { return false }
        let queued = Set(records.map { $0.sessionId })
        func drop(to bound: Int, _ spent: (LossSessionState) -> Bool) {
            var excess = lossStates.count - bound
            guard excess > 0, let newest = lossStates.last?.id else { return }
            lossStates.removeAll { entry in
                guard excess > 0, entry.id != newest, !queued.contains(entry.id), spent(entry.state) else { return false }
                excess -= 1
                return true
            }
        }
        drop(to: min(Self.idleLossStates, maxLossSessions)) {
            $0.disabled != nil || ($0.pending == nil && $0.passedHeldRecord)
                || ($0.pending == nil && $0.lost.isEmpty && (!$0.terminalRequested || $0.acknowledgedTerminal))
        }

        drop(to: maxLossSessions) { $0.pending == nil }
        drop(to: maxLossSessions) { _ in true }
        return lossStates.count != before
    }

    private func persistLossStatesLocked() throws {
        guard !nameReserved, queueReadAtLoad, queueFileKnown else {
            throw QueueError.replaceFailed("no queue file vouches for the loss record")
        }

        if let g = generation, case .data(let current) = Self.readFile(lossURL.path),
           let o = (try? JSONSerialization.jsonObject(with: current)) as? [String: Any],
           let theirs = o["g"] as? String, theirs != g {
            throw QueueError.replaceFailed("the loss record belongs to another generation of the queue")
        }
        if generation == nil {
            guard unterminatedTail == nil, !needsSeparator else {
                throw QueueError.replaceFailed("the queue file ends in an unfinished line")
            }
            if lossIntentStale || !lossUnsettledIds.isEmpty { try writeLossLocked(pendingReason: nil, pending: []) }
            if let why = lossBlocked { throw QueueError.replaceFailed("loss record may not be replaced: \(why)") }
            try rewriteLocked(records)
        }
        try writeLossLocked(pendingReason: nil, pending: [])
    }

    func pictureGeneration() -> String? {
        lock.lock(); defer { lock.unlock() }
        recoverLocked()

        if case .read(let now) = Self.generationOnDisk(url.path), now != generation { _ = loadLocked() }
        guard !nameReserved, queueReadAtLoad, queueFileKnown else { return nil }
        if generation == nil { try? persistLossStatesLocked() }
        return generation
    }

    enum FileGeneration: Equatable { case unreadable, read(String?) }

    static func generationOnDisk(_ path: String) -> FileGeneration {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return errno == ENOENT ? .read(nil) : .unreadable }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return .unreadable }
        var line = Data()
        var buf = [UInt8](repeating: 0, count: 4_096)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { return .unreadable }
            let end = buf[0..<n].firstIndex(of: 0x0A)
            line.append(contentsOf: buf[0..<(end ?? n)])
            if n == 0 || end != nil { return .read(markerGeneration(line)) }
        }
    }

    private func protectedEventIdsLocked() -> Set<String> {
        var through: [String: Int64] = [:]
        for (id, st) in lossStates where st.disabled == nil {
            let t = max(st.pending?.throughSequence ?? -1, st.passedHeldRecord ? -1 : st.sentUnclaimedThrough ?? -1)
            if t >= 0 { through[id] = t }
        }
        guard !through.isEmpty else { return inFlightIds }
        return inFlightIds.union(records.lazy.filter { $0.sequence <= through[$0.sessionId] ?? -1 }.map { $0.eventId })
    }

    private static func isExplicitEnd(_ r: QueuedRecord) -> Bool {
        r.eventType == MobileEvent.EventType.sessionEnd.rawValue
            && ((try? JSONSerialization.jsonObject(with: r.bytes)) as? [String: Any])?["reason"] as? String
                == MobileEvent.EndReason.manual.rawValue
    }

    private func takeBackRefusedLocked(_ record: QueuedRecord) {
        guard let i = refusedAppends.firstIndex(where: {
            $0.eventId == record.eventId && $0.sessionId == record.sessionId && $0.sequence == record.sequence
        }) else { return }
        refusedAppends.remove(at: i)
        var st = lossStateLocked(record.sessionId)
        guard st.disabled == nil else { return }

        if record.sequence <= max(st.acknowledgedThrough, st.pending?.throughSequence ?? -1) {
            st.disable("lost_sequence_requeued")
        } else if st.isLost(record.sequence) {
            st.withdraw(record.sequence)
        } else { return }
        setLossStateLocked(record.sessionId, st)

        if generation != nil { try? persistLossStatesLocked() }
    }

    private func noteLiveLocked(_ id: String) {
        liveSessions.insert(id)
    }

    private func noteQueuedLocked(_ record: QueuedRecord) {
        var st = lossStateLocked(record.sessionId)
        if st.terminalRequested && record.sequence > st.highWater { st.disable("sequence_after_end") }
        if st.isLost(record.sequence), records.contains(where: { $0.eventId == record.eventId }) {
            st.disable("lost_sequence_requeued")
        }
        if Self.isExplicitEnd(record) { st.end(at: record.sequence) } else { st.highWater = max(st.highWater, record.sequence) }
        noteLiveLocked(record.sessionId)
        setLossStateLocked(record.sessionId, st)
        boundLossStatesLocked()
    }

    private func noteRefusedLocked(eventId: String, eventType: String, sessionId: String,
                                   sequence: Int64, explicitEnd: Bool) {
        guard !nameReserved else { return }
        noteLiveLocked(sessionId)
        var st = lossStateLocked(sessionId)
        if st.terminalRequested && sequence > st.highWater { st.disable("sequence_after_end") }
        if appendOutcomeUnknown {
            st.disable("append_outcome_unknown")
        } else if records.contains(where: { $0.sessionId == sessionId && $0.sequence == sequence }) {
            return
        } else {
            st.lose(sequence, family: LossFamilies.family(for: eventType), cause: "append_refused")
            if unclaimedSend?.sessionId == sessionId { unclaimedSend = nil }
            refusedAppends.append((eventId, sessionId, sequence))
            if refusedAppends.count > 16 { refusedAppends.removeFirst() }
        }
        if explicitEnd { st.end(at: sequence) }
        setLossStateLocked(sessionId, st)
        boundLossStatesLocked()

        if generation != nil, !appendOutcomeUnknown { try? persistLossStatesLocked() }
    }

    private func deriveLossStatesLocked() {
        guard !records.isEmpty else { return }
        var high: [String: Int64] = [:], ends: [String: Int64] = [:], order: [String] = []
        for r in records {
            if high[r.sessionId] == nil { order.append(r.sessionId) }
            high[r.sessionId] = max(high[r.sessionId] ?? -1, r.sequence)
            if Self.isExplicitEnd(r) { ends[r.sessionId] = min(ends[r.sessionId] ?? .max, r.sequence) }
        }
        for id in order {
            let known = lossStates.contains { $0.id == id }
            var st = lossStateLocked(id)
            if !known { st.highWaterUnknown = true }

            if let end = ends[id] { st.end(at: end) }
            if st.terminalRequested, !st.highWaterUnknown, high[id] ?? -1 > st.highWater { st.disable("sequence_after_end") }
            st.highWater = max(st.highWater, high[id] ?? -1)
            setLossStateLocked(id, st)
        }
    }

    /// Snapshot of the queue in delivery order.
    public func snapshot() -> [QueuedRecord] {
        lock.lock(); defer { lock.unlock() }
        return records
    }

    private func rewriteLocked(_ survivors: [QueuedRecord]) throws {
        let marker = generation ?? unboundDamage.flatMap { Self.lossNames($0).generation }.map(Self.settlingGeneration)
            ?? Self.newGeneration()
        let prepared = try prepareQueueLocked(survivors, marker: marker)
        do { _ = try publishQueueLocked(prepared, survivors, marker: marker) }
        catch { Self.discardPrepared(prepared); throw error }
    }

    private static func discardPrepared(_ prepared: PreparedQueue) {
        if prepared.isAt(prepared.path) { unlink(prepared.path) }
        prepared.release()
    }

    private static func newGeneration() -> String { UUID().uuidString.lowercased() }

    private static func settlingGeneration(_ named: String) -> String {
        settlingHead(named) + String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
    }
    private static func settlingHead(_ named: String) -> String { String(named.prefix(54)) + "-s" }
    private static func isSettlingTail<S: StringProtocol>(_ tail: S) -> Bool {
        tail.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
    }

    static func settles(_ named: String?, into g: String?) -> Bool {
        guard let named = named, let g = g else { return false }
        let head = settlingHead(named)
        guard g.hasPrefix(head) else { return false }
        let tail = g.dropFirst(head.count)
        return tail.count == 8 && isSettlingTail(tail)
    }

    private var admissionReceipts: Set<String> = []
    private final class PreparedQueue {
        let path: String; let inode: UInt64; let admissions: Set<String>

        let bytes: Data

        let withheld: [(before: Int, line: Data)]

        private(set) var fd: Int32
        let device: UInt64
        init(path: String, fd: Int32, inode: UInt64, device: UInt64, admissions: Set<String>,
             withheld: [(before: Int, line: Data)], bytes: Data) {
            self.path = path; self.fd = fd; self.inode = inode; self.device = device
            self.admissions = admissions; self.withheld = withheld; self.bytes = bytes
        }

        func isAt(_ path: String) -> Bool {
            var st = stat()
            return fd >= 0 && lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
                && UInt64(st.st_ino) == inode && UInt64(truncatingIfNeeded: st.st_dev) == device
        }
        func release() { if fd >= 0 { close(fd); fd = -1 } }
        deinit { release() }
    }

    private func markerLine(_ generation: String, admissions: Set<String>) throws -> Data {
        var object: [String: Any] = ["g": generation, "tsq": 1, "owner": url.lastPathComponent]
        if !admissions.isEmpty { object["admissions"] = admissions.sorted() }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) + Data([0x0A])
    }

    public static func isGenerationLine(_ line: Data) -> Bool { markerGeneration(line) != nil }

    private static func markerGeneration(_ line: Data) -> String? {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              (o.count == 2 || (o.count == 3 && o["owner"] is String)
                || (o.count == 4 && o["owner"] is String && o["admissions"] is [String])),
              let v = o["tsq"] as? NSNumber, !isJSONBool(v), v.doubleValue == 1,
              let g = o["g"] as? String, isGenerationText(g)
        else { return nil }
        return g
    }

    private func prepareQueueLocked(_ survivors: [QueuedRecord], marker: String,
                                    probe: Bool = false, admission: String? = nil) throws -> PreparedQueue {
        if !probe { beforeQueueRewriteForTesting?() }
        var blob = Data()
        var receipts = admissionReceipts.intersection(Set(survivors.map { $0.eventId }))
        if let id = admission { receipts.insert(id) }
        blob.append(try markerLine(marker, admissions: receipts))
        var keptWithheld: [(before: Int, line: Data)] = []
        var w = 0, kept = 0
        for (i, r) in records.enumerated() {
            while w < withheld.count && withheld[w].before <= i {
                blob.append(withheld[w].line)
                keptWithheld.append((kept, withheld[w].line))
                w += 1
            }
            if kept < survivors.count && survivors[kept].eventId == r.eventId
                && survivors[kept].bytes == r.bytes {
                blob.append(try Self.encode(r))
                kept += 1
            }
        }
        while w < withheld.count {
            blob.append(withheld[w].line)
            keptWithheld.append((kept, withheld[w].line))
            w += 1
        }

        for r in survivors[kept...] { blob.append(try Self.encode(r)) }

        let (fd, tmp) = try openTempLocked(.ownQueueImage)
        do {
            try Self.writeAll(blob, fd: fd)

            if fsync(fd) != 0 { throw QueueError.writeFailed(code: errno) }
        } catch {
            close(fd)
            unlink(tmp)
            throw error
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let code = errno
            close(fd)
            unlink(tmp)
            throw QueueError.writeFailed(code: code)
        }
        _ = flock(fd, LOCK_UN)
        return PreparedQueue(path: tmp, fd: fd, inode: UInt64(st.st_ino),
                             device: UInt64(truncatingIfNeeded: st.st_dev), admissions: receipts,
                             withheld: keptWithheld, bytes: blob)
    }

    private func publishQueueLocked(_ prepared: PreparedQueue,
                                    _ survivors: [QueuedRecord], marker: String) throws -> Bool {
        if Self.isReservedName(url.lastPathComponent) {
            let fd = open(url.path, O_RDONLY | O_NONBLOCK)
            guard fd >= 0 else { nameReserved = true; throw QueueError.replaceFailed(Self.reservedNameError) }
            defer { close(fd) }
            guard flock(fd, LOCK_EX) == 0, Self.stillOwnedLocked(url, fd: fd) else {
                nameReserved = true
                throw QueueError.replaceFailed(Self.reservedNameError)
            }

            try installAttestedLocked(prepared)
        } else {
            try installAttestedLocked(prepared)
        }
        records = survivors

        queueImage = prepared.bytes
        queueFileKnown = true
        queueIdentity = (prepared.inode, prepared.device, Int64(prepared.bytes.count))
        afterQueueInstallForTesting?()
        var now = stat()
        if lstat(url.path, &now) != 0 || queueFileChangedLocked(now) { queueReadAtLoad = false }
        admissionReceipts = prepared.admissions
        generation = marker
        let synced = syncDirectoryLocked(of: url)
        if !synced { queueNameUnsynced = true }

        withheld = prepared.withheld
        needsSeparator = false
        unterminatedTail = nil

        pendingTornTail = nil
        return synced
    }

    private func installPreparedLocked(_ prepared: PreparedQueue) throws {
        beforeQueuePublishForTesting?(prepared.path)
        let notOurs = "the staged queue image was replaced before it was published; nothing was replaced"
        func isPrepared(_ path: String) -> Bool { prepared.isAt(path) }
        guard isPrepared(prepared.path) else { throw QueueError.replaceFailed(notOurs) }
        var old = stat()
        if lstat(url.path, &old) != 0 {
            guard errno == ENOENT else { throw QueueError.replaceFailed("queue file unreadable, errno \(errno)") }

            guard !queueFileKnown else {
                queueReadAtLoad = false
                throw QueueError.replaceFailed("the queue file was removed; nothing is republished")
            }
            guard link(prepared.path, url.path) == 0 else {
                throw QueueError.replaceFailed("link failed, errno \(errno)")
            }
            guard isPrepared(url.path) else { unlink(url.path); throw QueueError.replaceFailed(notOurs) }
            Self.discardPrepared(prepared)
            return
        }

        guard (old.st_mode & S_IFMT) == S_IFREG else {
            throw QueueError.replaceFailed("the queue path is not a regular file; nothing was replaced")
        }

        let pin = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        defer { if pin >= 0 { close(pin) } }
        var pinned = stat()
        guard pin >= 0, fstat(pin, &pinned) == 0, pinned.st_ino == old.st_ino, pinned.st_dev == old.st_dev else {
            throw QueueError.replaceFailed("the queue path changed while it was checked; nothing was replaced")
        }

        if queueFileChangedLocked(pinned) || !queueContentMatchesLocked(fd: pin) {
            queueReadAtLoad = false
            throw QueueError.replaceFailed("the queue file was replaced or reset by the host; nothing was replaced")
        }

        var kept: URL? = liveIsOwnImageLocked(old) ? nil : try keepLiveQueueLocked(old)
        func dropKeep() { if let k = kept { unlink(k.path); Self.dropQuarantine(k); kept = nil } }
        beforeQueueExchangeForTesting?(prepared.path)
        if !exchangeUnsupportedForTesting, Self.exchangePaths(prepared.path, url.path) {
            guard isPrepared(url.path) else {
                _ = Self.exchangePaths(prepared.path, url.path)
                dropKeep()
                throw QueueError.replaceFailed(notOurs)
            }

            var displaced = stat()

            guard lstat(prepared.path, &displaced) == 0, displaced.st_ino == old.st_ino,
                  displaced.st_dev == old.st_dev, displaced.st_size == pinned.st_size,
                  queueContentMatchesLocked(fd: pin) else {
                let back = Self.exchangePaths(prepared.path, url.path)

                queueReadAtLoad = false

                if back { dropKeep() }
                throw QueueError.replaceFailed(back
                    ? "the queue path was replaced before the exchange; it was put back and nothing changed"
                    : "the queue path was replaced before the exchange and could not be put back, errno \(errno)")
            }
            afterQueueSwapForTesting?(prepared.path)

            if lstat(prepared.path, &displaced) == 0, displaced.st_ino == old.st_ino, displaced.st_dev == old.st_dev {
                unlink(prepared.path)
            }
            dropKeep()
            prepared.release()
            return
        }
        let code = exchangeUnsupportedForTesting ? ENOTSUP : errno
        guard code == EINVAL || code == ENOTSUP || code == ENOSYS || code == EOPNOTSUPP else {
            dropKeep()
            throw QueueError.replaceFailed("exchange failed, errno \(code)")
        }

        guard isPrepared(prepared.path) else { dropKeep(); throw QueueError.replaceFailed(notOurs) }

        let keptForRename = try kept ?? keepLiveQueueLocked(old)
        kept = keptForRename
        beforeQueueRenameForTesting?(prepared.path)
        var current = stat()
        guard lstat(url.path, &current) == 0, current.st_ino == old.st_ino, current.st_dev == old.st_dev,
              current.st_size == pinned.st_size, queueContentMatchesLocked(fd: pin) else {
            dropKeep()
            queueReadAtLoad = false
            throw QueueError.replaceFailed("the queue path was replaced before the rename; nothing was replaced")
        }
        guard rename(prepared.path, url.path) == 0 else {
            let code = errno
            dropKeep()
            throw QueueError.replaceFailed("rename failed, errno \(code)")
        }

        guard isPrepared(url.path) else {
            var foreign = stat(), now = stat()
            var restored = false
            if lstat(url.path, &foreign) == 0, link(url.path, prepared.path) == 0 {
                afterForeignPublishUndoneForTesting?()
                if lstat(url.path, &now) == 0, now.st_ino == foreign.st_ino, now.st_dev == foreign.st_dev,
                   rename(keptForRename.path, url.path) == 0 {
                    restored = true
                }
            }
            if restored {
                Self.dropQuarantine(keptForRename)
            } else {
                queueReadAtLoad = false
            }
            throw QueueError.replaceFailed(notOurs)
        }

        dropKeep()
        prepared.release()
    }

    private func keepLiveQueueLocked(_ old: stat) throws -> URL {
        if let fail = failKeepForTesting, fail() {
            throw QueueError.replaceFailed("the queue file could not be kept; nothing was replaced")
        }
        guard let kept = Self.makeQuarantine(for: url, keep: true) else {
            throw QueueError.replaceFailed("the queue file could not be kept; nothing was replaced")
        }
        var st = stat()
        guard link(url.path, kept.path) == 0, lstat(kept.path, &st) == 0,
              st.st_ino == old.st_ino, st.st_dev == old.st_dev,
              Self.syncDirectory(kept.deletingLastPathComponent().path) else {
            if lstat(kept.path, &st) == 0 { unlink(kept.path) }
            Self.dropQuarantine(kept)
            throw QueueError.replaceFailed("the queue file could not be kept; nothing was replaced")
        }
        return kept
    }

    private func liveIsOwnImageLocked(_ old: stat) -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_ino == old.st_ino, st.st_dev == old.st_dev else { return false }
        var head = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while head.count < Self.maxOwnHeaderBytes {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            head.append(contentsOf: buffer[0..<n])
            if buffer[0..<n].contains(0x0A) { break }
        }
        guard let end = head.firstIndex(of: 0x0A) else { return false }
        return Self.isOwnQueueImage(head[head.startIndex..<end] + Data([0x0A]), owner: url.lastPathComponent)
    }
    private static let maxOwnHeaderBytes = 1 << 20

    private func syncDirectoryLocked(of file: URL) -> Bool {
        if let fail = failDirectorySyncForTesting, fail() { return false }
        let fd = open(file.deletingLastPathComponent().path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let rc = directoryFsyncForTesting.map { $0(fd) } ?? fsync(fd)
        return rc == 0
    }

    private func isExcludedFromBackupLocked(_ path: String) throws -> Bool {
        if failAttributeReadForTesting?(path) == true { throw QueueError.replaceFailed("attribute read failed") }
        if let read = backupExclusionReaderForTesting { return read(path) }
        #if canImport(Darwin)
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        guard let excluded = values.isExcludedFromBackup else { throw QueueError.replaceFailed("backup attribute unavailable") }
        return excluded
        #else
        return false
        #endif
    }

    private func setExcludedFromBackupLocked(_ path: String) -> Bool {
        if let write = backupExclusionWriterForTesting { return write(path) }
        #if canImport(Darwin)
        var u = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        return (try? u.setResourceValues(values)) != nil
        #else
        return false
        #endif
    }

    private func fileProtectionLocked(_ path: String) throws -> String? {
        if failAttributeReadForTesting?(path) == true { throw QueueError.replaceFailed("attribute read failed") }
        if let read = fileProtectionReaderForTesting { return read(path) }
        #if canImport(Darwin)
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let protection = (attrs[.protectionKey] as? FileProtectionType)?.rawValue
        #if os(iOS) && !targetEnvironment(simulator)
        guard protection != nil else { throw QueueError.replaceFailed("file protection attribute unavailable") }
        #endif
        return protection
        #else
        return nil
        #endif
    }

    private func setFileProtectionLocked(_ path: String, _ cls: String) -> Bool {
        if let write = fileProtectionWriterForTesting { return write(path, cls) }
        #if canImport(Darwin)
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType(rawValue: cls)],
                                                  ofItemAtPath: path)
            return true
        } catch { return false }
        #else
        return false
        #endif
    }

    private func carryQueueAttributesLocked(to path: String) throws {
        let queue = try queueAttributesLocked()
        if queue.excluded {
            guard setExcludedFromBackupLocked(path), try isExcludedFromBackupLocked(path) else {
                throw QueueError.replaceFailed("the queue file is excluded from backup and the new file could not be")
            }
        }
        if let cls = queue.protection, try fileProtectionLocked(path) != cls {
            guard setFileProtectionLocked(path, cls), try fileProtectionLocked(path) == cls else {
                throw QueueError.replaceFailed(
                    "the queue file has a file-protection class and the new file could not be given it")
            }
        }
    }

    private var lastQueueAttributes: (excluded: Bool, protection: String?)?

    private func queueAttributesLocked() throws -> (excluded: Bool, protection: String?) {
        var st = stat()
        if lstat(url.path, &st) != 0, errno == ENOENT, let known = lastQueueAttributes { return known }
        let now = (excluded: try isExcludedFromBackupLocked(url.path), protection: try fileProtectionLocked(url.path))
        lastQueueAttributes = now
        return now
    }

    private func createWithRememberedAttributesLocked() throws {
        guard let known = lastQueueAttributes, known.excluded || known.protection != nil,
              !Self.isReservedName(url.lastPathComponent) else { return }
        var st = stat()
        guard lstat(url.path, &st) != 0, errno == ENOENT else { return }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { if errno == EEXIST { return }; throw QueueError.openFailed(code: errno) }
        do {
            if known.excluded {
                guard setExcludedFromBackupLocked(url.path), try isExcludedFromBackupLocked(url.path) else {
                    throw QueueError.replaceFailed("the queue file was excluded from backup and the new file could not be")
                }
            }
            if let cls = known.protection, try fileProtectionLocked(url.path) != cls {
                guard setFileProtectionLocked(url.path, cls), try fileProtectionLocked(url.path) == cls else {
                    throw QueueError.replaceFailed(
                        "the queue file had a file-protection class and the new file could not be given it")
                }
            }
        } catch {
            close(fd)
            var now = stat()
            if lstat(url.path, &now) == 0, now.st_size == 0 { unlink(url.path) }
            throw error
        }

        attestCreatedLocked(fd)
    }

    private func openTempLocked(_ rule: SiblingRule) throws -> (fd: Int32, path: String) {
        var candidates = rule == .ownQueueImage ? queueTmpURLs : lossTmpURLs
        if candidates.contains(where: {
            var st = stat()
            guard lstat($0.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
            if case .data(let bytes) = Self.readFile($0.path) {
                return !Self.looksLikeQueue(bytes) && !Self.looksLikeLoss(bytes)
            }
            return false
        }) {
            candidates.append(url.deletingLastPathComponent().appendingPathComponent(
                ".\(url.lastPathComponent)\(rule == .ownQueueImage ? "" : ".loss").tmp-\(UInt64.random(in: 0...UInt64.max))"))
        }
        for candidate in candidates {
            let path = candidate.path
            switch Self.removeIfOwned(path, rule, owner: url.lastPathComponent, generation: generation) {
            case .absent, .removed: break
            case .foreign, .failed: continue
            }
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw QueueError.openFailed(code: errno) }
            afterTempCreatedForTesting?(path)

            if flock(fd, LOCK_EX | LOCK_NB) != 0 || !Self.isEmptyFile(fd) { close(fd); continue }
            do { try carryQueueAttributesLocked(to: path) }
            catch { close(fd); unlink(path); throw error }
            beforeTempBytesForTesting?(path)
            return (fd, path)
        }
        throw QueueError.replaceFailed(
            "every temp path of this queue is occupied by a file that is not its own; nothing was written")
    }

    private func foldLossLocked(_ victims: [LossVictim], reason: String) {
        for v in victims {
            if let i = lossRows.firstIndex(where: {
                $0.sessionId == v.sessionId && $0.eventType == v.eventType && $0.reason == reason
            }) {
                lossRows[i].count = Self.satAdd(lossRows[i].count, 1)
            } else {
                lossRows.append(LossRow(sessionId: v.sessionId, eventType: v.eventType,
                                        reason: reason, count: 1))
            }

            var st = lossStateLocked(v.sessionId)
            if Self.isUnconfirmed(reason) { st.disable("loss_unconfirmed") }
            else if let seq = v.sequence { st.lose(seq, family: v.family, cause: reason) }
            else { st.disable("loss_without_sequence") }
            if unclaimedSend?.sessionId == v.sessionId { unclaimedSend = nil }
            setLossStateLocked(v.sessionId, st)
        }
        boundLossLocked()
        boundLossStatesLocked()
    }

    @discardableResult
    private func boundLossLocked() -> Bool {
        var order: [String] = []
        for r in lossRows { if let s = r.sessionId, !order.contains(s) { order.append(s) } }
        guard order.count > maxLossSessions else { return false }
        let fold = Set(order.prefix(order.count - maxLossSessions))
        var out: [LossRow] = []
        for var r in lossRows {
            if let s = r.sessionId, fold.contains(s) { r.sessionId = nil }
            if let i = out.firstIndex(where: {
                $0.sessionId == r.sessionId && $0.eventType == r.eventType && $0.reason == r.reason
            }) { out[i].count = Self.satAdd(out[i].count, r.count) } else { out.append(r) }
        }
        lossRows = out
        return true
    }

    static let unconfirmedSuffix = "_unconfirmed"
    private static func isUnconfirmed(_ reason: String) -> Bool { reason.hasSuffix(unconfirmedSuffix) }

    private static func isJSONBool(_ n: NSNumber) -> Bool { n.objCType.pointee == 0x63 }

    private static func satAdd(_ a: Int, _ b: Int) -> Int {
        let (v, over) = a.addingReportingOverflow(b)
        return over ? Int.max : v
    }

    private func writeLossLocked(pendingReason: String?, pending: [LossVictim],
                                 queueInode: UInt64? = nil, durableName: Bool = true,
                                 bind: String? = nil, replacing damaged: Data? = nil,
                                 reclaim: ReclaimIntent? = nil) throws {
        if let why = lossBlocked ?? unboundDamage.map({ _ in "damaged and not kept aside yet" }) {
            throw QueueError.replaceFailed("loss record may not be replaced: \(why)")
        }
        if queueNameUnsynced {
            guard syncDirectoryLocked(of: url) else {
                throw QueueError.replaceFailed("the queue's directory entry is not yet synced")
            }
            queueNameUnsynced = false
        }
        var obj: [String: Any] = [
            "v": 1,
            "owner": url.lastPathComponent,
            "rows": lossRows.map { r -> [String: Any] in
                var o: [String: Any] = ["t": r.eventType, "r": r.reason, "n": r.count]
                if let s = r.sessionId { o["s"] = s }
                return o
            },
        ]
        let isIntent = pendingReason != nil && !pending.isEmpty
        if let why = pendingReason, !pending.isEmpty {
            var p: [String: Any] = [
                "r": why,
                "victims": pending.map { v -> [String: Any] in
                    var o: [String: Any] = ["e": v.eventId, "t": v.eventType, "s": v.sessionId]
                    if let n = v.sequence { o["n"] = String(n) }
                    if let f = v.family { o["f"] = f }
                    return o
                },
            ]
            if let ino = queueInode { p["q"] = String(ino) }
            obj["pending"] = p
        }
        if let g = bind ?? generation {
            obj["g"] = g

            let states = lossStates.filter { !$0.state.isDefault }.map { $0.state.stored(sessionId: $0.id) }

            if !states.isEmpty { obj["sessions"] = states }

            if let r = reclaim { obj["reclaim"] = r.stored }
        }
        if reclaim != nil && obj["g"] == nil { throw QueueError.replaceFailed("a reclaim intent needs a generation") }
        guard let blob = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        else { throw QueueError.encodeFailed }
        let target = lossURL

        let tmp = try stageLossLocked(blob)

        func replaceable(_ d: Data) -> Bool {
            if let damaged = damaged { return d == damaged }
            return Self.looksLikeLoss(d) && Self.ownsLoss(d, owner: url.lastPathComponent, generation: generation)
                && Self.decodesAsLoss(d)
        }

        switch Self.readFile(target.path) {
        case .absent:
            guard link(tmp, target.path) == 0 else {
                let code = errno
                unlink(tmp)
                throw QueueError.replaceFailed(code == EEXIST
                    ? "the loss record's path was taken while it was written; nothing was replaced"
                    : "link failed, errno \(code)")
            }

            unlink(tmp)
        case .data(let current) where replaceable(current):

            guard let partnerURL = Self.makeQuarantine(for: target, expect: Self.contentTag(current),
                                                       staged: Self.contentTag(blob)) else {
                unlink(tmp)
                throw QueueError.replaceFailed("loss record quarantine could not be made; nothing was replaced")
            }
            let partner = partnerURL.path
            guard rename(tmp, partner) == 0 else {
                let code = errno
                Self.dropQuarantine(partnerURL)
                unlink(tmp)
                throw QueueError.replaceFailed("loss record staging failed, errno \(code); nothing was replaced")
            }
            beforeLossSwapForTesting?(target.path)
            guard Self.exchangePaths(partner, target.path) else {
                let code = errno
                unlink(partner)
                Self.dropQuarantine(partnerURL)
                throw QueueError.replaceFailed("loss record exchange failed, errno \(code); nothing was replaced")
            }
            afterLossSwapForTesting?(partner)
            if case .data(let displaced) = Self.readFile(partner), replaceable(displaced) {
                unlink(partner)
                Self.dropQuarantine(partnerURL)
            } else {
                if Self.exchangePaths(partner, target.path) { unlink(partner); Self.dropQuarantine(partnerURL) }
                throw QueueError.replaceFailed(
                    "the loss record's path was taken while it was written; nothing was replaced")
            }
        case let found:
            unlink(tmp)

            if case .data(let current) = found, !Self.looksLikeQueue(current),
               !Self.looksLikeLoss(current) || !Self.decodesAsLoss(current) {
                lossBlocked = "damaged while the queue was open"
                lossBlockRetryable = true
            }
            throw QueueError.replaceFailed(
                "the loss record's path is occupied by a file that is not this queue's loss record; nothing was replaced")
        }

        let synced = syncDirectoryLocked(of: target)
        lossNameUnsynced = !synced
        if !synced {
            if isIntent { lossIntentStale = true }
            throw QueueError.replaceFailed("loss record written but its directory entry could not be synced")
        }
        lossIntentStale = false
        lossUnsettledIds = []
    }

    private func stageLossLocked(_ blob: Data) throws -> String {
        let (fd, tmp) = try openTempLocked(.notAQueue)
        do {
            if let code = lossWriteErrorForTesting?() { throw QueueError.writeFailed(code: code) }
            try Self.writeAll(blob, fd: fd)
            if fsync(fd) != 0 { throw QueueError.writeFailed(code: errno) }
            close(fd)
        } catch {
            close(fd)
            unlink(tmp)
            throw error
        }
        return tmp
    }

    private func resetLossStateLocked() {
        partialSnapshotClaims = []
        partialSnapshotClaimsUnknown = false
        lossRows = []
        lossIntentStale = false
        lossBlocked = nil
        lossBlockRetryable = false
        lossUnsettledIds = []
        lossStates = []
        refusedAppends = []
        unboundDamage = nil
        reclaimOnDisk = nil
    }

    private func committedLossLocked() -> Int {
        lossRows.reduce(0) { Self.isUnconfirmed($1.reason) ? $0 : Self.satAdd($0, $1.count) }
    }

    private static let partialSnapshotLoss =
        "queue file ends mid-line; the loss record beside it is kept until the queue is read whole"

    private func loadLossLocked(_ report: inout LoadReport, queueReadable: Bool) {
        let unsettled = lossUnsettledIds
        resetLossStateLocked()
        if lossNameUnsynced {
            guard syncDirectoryLocked(of: lossURL) else {
                lossUnsettledIds = unsettled
                lossBlocked = "loss settlement directory entry is not synced"
                lossBlockRetryable = true
                report.lossRecordError = lossBlocked
                return
            }
            lossNameUnsynced = false
        }

        let snapshotWhole = pendingTornTail == nil || generation != nil
        if queueReadable && snapshotWhole {
            let erased = Self.eraseSiblings(ofQueueAt: url, quarantineOnly: true, keepGeneration: generation)
            if erased.removed > 0 { report.lossDiscardedUnbound = true }
            if !erased.ok {
                lossBlocked = "a preserved loss record that does not belong to this queue file could not be erased"
                lossBlockRetryable = true
                report.lossRecordError = lossBlocked
                return
            }
        }

        if queueReadable, let g = generation {
            do {
                for name in try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) {
                    guard Self.preservedBinding(name, base: url.lastPathComponent)?.generation == g else { continue }
                    let path = url.deletingLastPathComponent().appendingPathComponent(name).path
                    if case .data(let bytes) = Self.readFile(path), Self.looksLikeLoss(bytes) {
                        try carryQueueAttributesLocked(to: path)
                    } else {
                        throw QueueError.replaceFailed("preserved loss ownership unavailable")
                    }
                }
            } catch {
                lossBlocked = "preserved loss attributes or ownership could not be reconciled"
                lossBlockRetryable = true
                report.lossRecordError = lossBlocked
                return
            }
        }

        var siblingClaims = Set<String>()
        var siblingsUnknown = false
        if queueReadable && !snapshotWhole {
            let dir = url.deletingLastPathComponent(), base = url.lastPathComponent
            if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                for name in names {
                    let spelled = Self.sameFileSpelling(name, base: base, in: dir) ?? name
                    guard let g = Self.preservedBinding(spelled, base: base)?.generation else { continue }

                    switch Self.readFile(dir.appendingPathComponent(name).path) {
                    case .absent: continue
                    case .failed: siblingsUnknown = true
                    case .data(let bytes):

                        guard Self.looksLikeLoss(bytes) else { continue }
                        let named = (((try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any])?["g"] as? String).flatMap { Self.isGenerationText($0) ? $0 : nil }
                        if named == nil || named == g || Self.settles(named, into: g) { siblingClaims.insert(g) }
                    }
                }
            } else {
                siblingsUnknown = true
            }
        }
        func holdPartialSnapshot(_ claim: String?) {
            partialSnapshotClaimsUnknown = siblingsUnknown
            partialSnapshotClaims = siblingClaims.union(claim.map { [$0] } ?? [])
            lossBlocked = Self.partialSnapshotLoss
            lossBlockRetryable = true
            report.lossRecordError = lossBlocked
        }
        let path = lossURL.path
        let data: Data
        switch Self.readFile(path) {
        case .absent:
            if !siblingClaims.isEmpty || siblingsUnknown { holdPartialSnapshot(nil) }
            return
        case .data(let d): data = d
        case .failed(let code):

            lossBlocked = "present and unreadable, errno \(code)"
            lossBlockRetryable = true
            report.lossRecordError = lossBlocked
            return
        }
        if queueReadable, Self.looksLikeLoss(data),
           !Self.ownsLoss(data, owner: url.lastPathComponent, generation: generation) {
            lossBlocked = "loss metadata has no ownership binding to this queue; preserved in place"
            lossBlockRetryable = true
            report.lossRecordError = lossBlocked
            return
        }
        if !queueReadable {
            lossBlocked = "queue unreadable; the loss record beside it could not be reconciled"
            report.lossRecordError = lossBlocked
            return
        }
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = o["v"] as? NSNumber, !Self.isJSONBool(version),
              version.doubleValue == 1,
              let rawRows = o["rows"] as? [[String: Any]],
              let rows = Self.decodeLossRows(rawRows),
              let pending = Self.decodeLossPending(o["pending"]),
              let bound = Self.decodeLossGeneration(o["g"]),
              let states = Self.decodeLossStates(o["sessions"])
        else {
            if Self.looksLikeQueue(data) {
                lossBlocked = "the loss record's path is occupied by a file that is not a loss record"
                lossBlockRetryable = true
                report.lossRecordError = lossBlocked
                return
            }
            guard Self.looksLikeLoss(data) else {
                if !snapshotWhole { holdPartialSnapshot(Self.lossNames(data).generation) }
                else { loadUnreadableLossLocked(data, &report) }
                return
            }

            let rawClaim = (((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["g"] as? String)
                .flatMap { $0.isEmpty ? nil : $0 }

            let claimedGeneration = rawClaim.flatMap { Self.isGenerationText($0) ? $0 : nil }
            if !snapshotWhole && (generation == nil || rawClaim != generation) {
                holdPartialSnapshot(rawClaim)
                return
            }
            if generation == nil && !queueIsResetLocked { return noteUnboundDamageLocked(data, &report) }
            guard let g = generation, claimedGeneration == nil || claimedGeneration == g
                    || Self.settles(claimedGeneration, into: g) else {
                let erased = Self.unlinked(path) { q in
                    if case .data(let now) = Self.readFile(q) { return now == data }
                    return false
                }
                if erased == .removed || erased == .absent {
                    report.lossDiscardedUnbound = true
                } else {
                    lossBlocked = "a loss record that does not belong to this queue file could not be erased"
                    lossBlockRetryable = true
                    report.lossRecordError = lossBlocked
                }
                return
            }
            setDamagedLossAsideLocked(data, generation: g, &report)
            return
        }

        let present = Set(records.map { $0.eventId }).union(queueUndecodedIds)
        let owned = bound.value != nil && bound.value == generation
        let unpublishedFirstIntent = generation == nil && rows.isEmpty
            && (pending.value.map { p in p.victims.allSatisfy { present.contains($0.eventId) } } ?? false)
        let nothingToOwn = rows.isEmpty && pending.value == nil && states.isEmpty
        if !snapshotWhole && ((!owned && !unpublishedFirstIntent && !nothingToOwn) || !siblingClaims.isEmpty || siblingsUnknown) {
            holdPartialSnapshot(bound.value)
            return
        }
        if bound.value == nil, !states.isEmpty, !queueIsResetLocked {
            if let g = generation { setDamagedLossAsideLocked(data, generation: g, &report) }
            else { noteUnboundDamageLocked(data, &report) }
            return
        }
        if !owned && !unpublishedFirstIntent && !nothingToOwn {
            let erased = Self.removeIfOwned(path, .notAQueue, owner: url.lastPathComponent, generation: generation)
            if erased == .removed || erased == .absent {
                report.lossDiscardedUnbound = true
            } else {
                lossBlocked = "a loss record that does not belong to this queue file could not be erased"
                lossBlockRetryable = true
                report.lossRecordError = lossBlocked
            }
            return
        }
        do { try carryQueueAttributesLocked(to: path) }
        catch {
            lossBlocked = "loss record attributes could not be reconciled: \(error)"
            lossBlockRetryable = true
            report.lossRecordError = lossBlocked
            return
        }
        lossRows = rows
        lossStates = states
        reclaimOnDisk = owned ? ReclaimIntent.decode(o["reclaim"]) : nil

        let imageProven: Bool = {
            guard owned, let p = pending.value, let ino = p.queueInode else { return false }
            var st = stat()
            return stat(url.path, &st) == 0 && UInt64(st.st_ino) == ino
        }()

        if let p = pending.value, queueUnidentifiedLines > 0, !imageProven {
            if p.victims.contains(where: { !present.contains($0.eventId) }) {
                lossBlocked = "queue holds \(queueUnidentifiedLines) line(s) this build cannot identify; "
                    + "a declared eviction could not be reconciled"
                boundLossLocked()
                report.lossRecovered = committedLossLocked()
                report.lossRecordError = lossBlocked
                return
            }
        }
        var mustRewrite = false
        var staleIfUnwritten = false
        var unsettledIfUnwritten: Set<String> = []
        if let p = pending.value {
            let gone = imageProven ? p.victims : p.victims.filter { !present.contains($0.eventId) }
            if !gone.isEmpty {
                if imageProven {
                    foldLossLocked(gone, reason: p.reason)
                    report.lossResolvedAtLoad = gone.count
                } else {
                    foldLossLocked(gone, reason: p.reason + Self.unconfirmedSuffix)
                    report.lossUnconfirmedAtLoad = gone.count
                }

                queueNameUnsynced = true
            }

            mustRewrite = true

            staleIfUnwritten = gone.count < p.victims.count

            unsettledIfUnwritten = Set(gone.map { $0.eventId })
        }

        if boundLossLocked() { mustRewrite = true }
        if boundLossStatesLocked() { mustRewrite = true }
        report.lossRecovered = committedLossLocked()
        if mustRewrite {
            do { try writeLossLocked(pendingReason: nil, pending: []) }
            catch {
                report.lossRecordError = pending.value != nil
                    ? "resolved in memory; rewrite failed"
                    : "session bound applied in memory; rewrite failed"
                if staleIfUnwritten { lossIntentStale = true }
                lossUnsettledIds = unsettledIfUnwritten
            }
        }
    }

    private func loadUnreadableLossLocked(_ data: Data, _ report: inout LoadReport) {
        func block(_ why: String) {
            lossBlocked = why
            lossBlockRetryable = true
            report.lossRecordError = why
        }
        let path = lossURL.path, base = url.lastPathComponent
        let (named, owner) = Self.lossNames(data)
        let ours = owner.map { Self.foldedName($0) == Self.foldedName(base) }
        if ours == false || (ours == nil && generation != nil && named != nil && named != generation
                             && !Self.settles(named, into: generation)) {
            return block("the loss record's path holds a record of another queue; preserved in place")
        }
        if let g = generation, named == nil || named == g || Self.settles(named, into: g) {
            return setDamagedLossAsideLocked(data, generation: g, readable: false, &report)
        }
        if generation == nil && !queueIsResetLocked { return noteUnboundDamageLocked(data, &report) }

        if ours == true || data.isEmpty {
            switch Self.unlinked(path, stillOurs: { if case .data(let now) = Self.readFile($0) { return now == data }; return false }) {
            case .removed, .absent: report.lossDiscardedUnbound = true
            case .foreign, .failed: block("a loss record that does not belong to this queue file could not be erased")
            }
            return
        }
        let aside = "\(path).unreadable-\(UInt32.random(in: 0...UInt32.max))"
        guard link(path, aside) == 0 else { return block("unreadable and could not be preserved, errno \(errno)") }
        guard case .data(let kept) = Self.readFile(aside), kept == data,
              Self.unlinked(path, stillOurs: { if case .data(let now) = Self.readFile($0) { return now == data }; return false }) == .removed
        else {
            unlink(aside)
            return block("the loss record's path changed while it was being preserved; nothing was moved")
        }
        report.lossRecordError = "unreadable; preserved as \((aside as NSString).lastPathComponent)"
    }

    private func setDamagedLossAsideLocked(_ data: Data, generation g: String, readable: Bool = true,
                                           _ report: inout LoadReport) {
        func block(_ why: String) {
            lossBlocked = why
            lossBlockRetryable = true
            report.lossRecordError = why
        }
        let path = lossURL.path
        do { try carryQueueAttributesLocked(to: path) }
        catch { return block("owned unreadable loss attributes could not be reconciled") }
        var aside = lossURL.deletingLastPathComponent().appendingPathComponent(
            "\(lossURL.lastPathComponent).unreadable-\(UInt32.random(in: 0...UInt32.max)).\(g)")

        beforeLossPreserveForTesting?(path)
        func holds(_ p: String) -> Bool {
            if case .data(let now) = Self.readFile(p) { return now == data }
            return false
        }
        var made = true
        if !readable {
            if let kept = Self.keptDamagedCopy(of: data, besideQueueAt: url, generation: g) { aside = kept; made = false } else {
                do {
                    let copy = try JSONSerialization.data(withJSONObject: [
                        "v": 0, "g": g, "owner": url.lastPathComponent, "rows": [Any](),
                        Self.unreadableBytesKey: data.base64EncodedString()] as [String: Any], options: [.sortedKeys])
                    let tmp = try stageLossLocked(copy)
                    guard link(tmp, aside.path) == 0 else {
                        let code = errno
                        unlink(tmp)
                        throw QueueError.writeFailed(code: code)
                    }

                    guard case .data(let now) = Self.readFile(aside.path), now == copy else {
                        unlink(aside.path)
                        throw QueueError.replaceFailed("its copy was replaced while it was made")
                    }
                    unlink(tmp)
                } catch { return block("unreadable and could not be preserved: \(error)") }
            }
        } else if link(path, aside.path) != 0 {
            return block("unreadable and could not be preserved, errno \(errno)")
        }
        guard readable ? holds(aside.path) : holds(path) else {
            if made { unlink(aside.path) }
            return block("the loss record's path changed while it was being preserved; nothing was moved")
        }
        stopForDamageLocked()
        do { try writeLossLocked(pendingReason: nil, pending: [], replacing: data) }
        catch {
            if made && holds(path) { unlink(aside.path) }
            return block("unreadable, and the record that replaces it could not be written: \(error)")
        }
        report.lossRecordError = "unreadable; preserved as \(aside.lastPathComponent)"
    }

    static let lossRecordUnreadable = "loss_record_unreadable"

    private func forgetSessionsLocked() {
        liveSessions = []
        stoppedByDamage = []
    }

    private func stopForDamageLocked() {
        lossStates = []
        stoppedByDamage.formUnion(liveSessions)
        for id in records.map({ $0.sessionId }) + liveSessions.sorted() {
            var st = lossStateLocked(id)
            st.disable(Self.lossRecordUnreadable)
            setLossStateLocked(id, st)
        }
    }

    static let queueLineUnreadable = "queue_line_unreadable"

    private func appendLineLocked(_ line: Data) throws {
        let carried = withheld.count
        do { try appendLineOnceLocked(line) }
        catch QueueError.writeFailed(let code) {
            guard Self.reclaimCodes.contains(code), withheld.count == carried, !appendOutcomeUnknown,
                  tornTailIsReclaimableLocked || !reclaimableWithheldLocked().isEmpty,
                  let owner = Self.decode(line)?.sessionId else { throw QueueError.writeFailed(code: code) }

            noteLiveLocked(owner)
            guard reclaimUnreadableLocked() else { throw QueueError.writeFailed(code: code) }
            try appendLineOnceLocked(line)
        }
    }

    static let reclaimCodes: Set<Int32> = [EFBIG, ENOSPC, EDQUOT]

    private func reclaimableWithheldLocked() -> [(before: Int, line: Data)] {
        withheld.filter { !Self.withheldLineIsNamed($0.line) }
    }

    static func withheldLineIsNamed(_ withheldLine: Data) -> Bool {
        let line = withheldLine.last == 0x0A ? Data(withheldLine.dropLast()) : withheldLine
        if decode(line) != nil { return true }
        func hasId(_ d: Data) -> Bool {
            guard let id = ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["eventId"] as? String
            else { return false }
            return !id.isEmpty
        }
        if let (whole, _, unknown) = salvageAll(line) {
            if !whole.isEmpty || unknown.contains(where: hasId) { return true }
        }
        if hasId(line) { return true }

        let key = [UInt8](#""eventId""#.utf8), b = [UInt8](line)
        func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A }
        var i = 0
        while i + key.count <= b.count {
            if b[i] == key[0], Array(b[i..<(i + key.count)]) == key {
                var j = i + key.count
                while j < b.count, isSpace(b[j]) { j += 1 }
                if j < b.count, b[j] == 0x3A {
                    j += 1
                    while j < b.count, isSpace(b[j]) { j += 1 }
                    if j + 1 < b.count, b[j] == 0x22, b[j + 1] != 0x22, Self.stringIsClosed(b, from: j + 1) { return true }
                }
            }
            i += 1
        }
        return false
    }

    private static func stringIsClosed(_ b: [UInt8], from i: Int) -> Bool {
        var k = i
        while k < b.count {
            if b[k] == 0x22 { return true }
            k += b[k] == 0x5C ? 2 : 1
        }
        return false
    }

    private var tornTailIsReclaimableLocked: Bool {
        guard let t = pendingTornTail, t.starts(with: Self.lineHead.prefix(3)) else { return false }
        return !Self.withheldLineIsNamed(t)
    }

    @discardableResult
    private func reclaimUnreadableLocked() -> Bool {
        guard tornTailIsReclaimableLocked || !reclaimableWithheldLocked().isEmpty,
              reclaimOnDisk == nil, queueReadAtLoad, queueFileKnown, !nameReserved,
              lossBlocked == nil, unboundDamage == nil, !lossIntentStale else { return false }

        if let t = pendingTornTail, tornTailIsReclaimableLocked || Self.withheldLineIsNamed(t) { withholdTerminatedTornTail() }

        if generation == nil {
            do { try rewriteLocked(records) } catch { return false }
        }
        guard let g = generation, let image = queueImage, case .data(let before) = Self.readFile(url.path),
              before == image, case let reclaimable = reclaimableWithheldLocked(), !reclaimable.isEmpty,
              let lines = Self.reclaimLines(before, reclaimable.map { $0.line }),
              let after = Self.removingLines(before, lines) else { return false }
        let intent = ReclaimIntent(beforeLength: before.count, beforeSHA256: ChunkBounds.sha256Hex(before),
                                   lines: lines, afterLength: after.count,
                                   afterSHA256: ChunkBounds.sha256Hex(after))
        let settled = Set(lossStates.filter { $0.state.acknowledgedTerminal }.map { $0.id })
        for id in records.map({ $0.sessionId }) + lossStates.map({ $0.id }) + liveSessions.sorted()
        where !settled.contains(id) {
            var st = lossStateLocked(id)
            st.disable(Self.queueLineUnreadable)
            setLossStateLocked(id, st)
        }
        do { try writeLossLocked(pendingReason: nil, pending: [], bind: g, reclaim: intent) }
        catch { return false }
        afterReclaimIntentForTesting?()
        let kept = withheld.filter { Self.withheldLineIsNamed($0.line) }
        do { try publishReclaimLocked(after, marker: g, keep: kept) }
        catch {
            do { try writeLossLocked(pendingReason: nil, pending: []) } catch { reclaimOnDisk = intent }
            return false
        }
        afterReclaimReplaceForTesting?()

        do { try writeLossLocked(pendingReason: nil, pending: []) } catch { reclaimOnDisk = intent; return false }
        return !queueNameUnsynced
    }

    private func resolveReclaimLocked() {
        guard let intent = reclaimOnDisk, queueReadAtLoad, queueFileKnown, !nameReserved, lossBlocked == nil,
              let g = generation, let current = queueImage else { return }
        if current.count == intent.beforeLength, ChunkBounds.sha256Hex(current) == intent.beforeSHA256,
           let after = Self.removingLines(current, intent.lines),
           after.count == intent.afterLength, ChunkBounds.sha256Hex(after) == intent.afterSHA256 {
            let named = intent.lines.contains { l in
                Self.withheldLineIsNamed(current.subdata(in: l.offset..<(l.offset + l.length)))
            }
            if named {
                do { try writeLossLocked(pendingReason: nil, pending: []); reclaimOnDisk = nil } catch {}
                return
            }
            guard (try? publishReclaimLocked(after, marker: g, keep: [])) != nil else { return }

            _ = loadLocked()
            return
        }
        do { try writeLossLocked(pendingReason: nil, pending: []); reclaimOnDisk = nil } catch {}
    }

    private func publishReclaimLocked(_ after: Data, marker: String, keep: [(before: Int, line: Data)]) throws {
        let (fd, tmp) = try openTempLocked(.ownQueueImage)
        var st = stat()
        let staged = (try? Self.writeAll(after, fd: fd)) != nil && fsync(fd) == 0 && fstat(fd, &st) == 0
        guard staged else {
            let code = errno
            close(fd)
            unlink(tmp)
            throw QueueError.writeFailed(code: code)
        }
        _ = flock(fd, LOCK_UN)
        let prepared = PreparedQueue(path: tmp, fd: fd, inode: UInt64(st.st_ino),
                                     device: UInt64(truncatingIfNeeded: st.st_dev), admissions: admissionReceipts,
                                     withheld: keep, bytes: after)

        let torn = (needsSeparator, unterminatedTail, pendingTornTail)
        do { _ = try publishQueueLocked(prepared, records, marker: marker) }
        catch { Self.discardPrepared(prepared); throw error }
        if let last = after.last, last != 0x0A { (needsSeparator, unterminatedTail, pendingTornTail) = torn }
    }

    static func reclaimLines(_ image: Data, _ wanted: [Data]) -> [ReclaimIntent.Line]? {
        let bytes = [UInt8](image)
        var out: [ReclaimIntent.Line] = [], w = 0, start = 0
        while start < bytes.count && w < wanted.count {
            let nl = bytes[start...].firstIndex(of: 0x0A)
            let end = nl.map { $0 + 1 } ?? bytes.count
            let segment = Data(bytes[start..<end])
            if segment == wanted[w] || (nl == nil && segment + Data([0x0A]) == wanted[w]) {
                out.append(ReclaimIntent.Line(offset: start, length: end - start))
                w += 1
            }
            start = end
        }
        return w == wanted.count ? out : nil
    }

    static func removingLines(_ image: Data, _ lines: [ReclaimIntent.Line]) -> Data? {
        let bytes = [UInt8](image)
        var out = [UInt8](), at = 0
        for l in lines {
            guard l.length > 0, l.offset >= at, l.offset <= bytes.count, l.length <= bytes.count - l.offset,
                  l.offset == 0 || bytes[l.offset - 1] == 0x0A,
                  bytes[l.offset + l.length - 1] == 0x0A || l.offset + l.length == bytes.count,
                  !bytes[l.offset..<(l.offset + l.length - 1)].contains(0x0A) else { return nil }
            out.append(contentsOf: bytes[at..<l.offset])
            at = l.offset + l.length
        }
        out.append(contentsOf: bytes[at...])
        return Data(out)
    }

    private func noteUnboundDamageLocked(_ data: Data, _ report: inout LoadReport) {
        unboundDamage = data
        stopForDamageLocked()
        report.lossRecordError = "unreadable; kept in place until the queue file carries its generation"
    }

    private func settleUnboundDamageLocked() {
        guard let data = unboundDamage, queueReadAtLoad, queueFileKnown, !nameReserved, lossBlocked == nil else { return }
        if generation == nil {
            guard unterminatedTail == nil, !needsSeparator, (try? rewriteLocked(records)) != nil else { return }
        }
        guard let g = generation else { return }
        unboundDamage = nil
        setDamagedLossAsideLocked(data, generation: g, readable: Self.looksLikeLoss(data), &_lastLoad)
    }

    private var queueIsResetLocked: Bool { generation == nil && records.isEmpty && withheld.isEmpty }

    private static func decodesAsLoss(_ data: Data) -> Bool {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = o["v"] as? NSNumber, !isJSONBool(version), version.doubleValue == 1,
              let rawRows = o["rows"] as? [[String: Any]], decodeLossRows(rawRows) != nil,
              decodeLossPending(o["pending"]) != nil, decodeLossGeneration(o["g"]) != nil,
              decodeLossStates(o["sessions"]) != nil else { return false }
        return true
    }

    private struct GenerationBox { let value: String? }
    private static func decodeLossGeneration(_ raw: Any?) -> GenerationBox? {
        guard let raw = raw else { return GenerationBox(value: nil) }

        guard let g = raw as? String, isGenerationText(g) else { return nil }
        return GenerationBox(value: g)
    }

    private enum FileRead {
        case absent, data(Data), failed(Int32)
        var queueImage: Bool {
            if case .data(let bytes) = self { return DurableEventQueue.looksLikeQueue(bytes) }
            return false
        }
    }

    private static func readFile(_ path: String) -> FileRead {
        let (read, hold) = readFileHolding(path)
        if hold >= 0 { close(hold) }
        return read
    }

    private static func readFileHolding(_ path: String, noFollow: Bool = false) -> (FileRead, Int32) {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0))
        guard fd >= 0 else { return (errno == ENOENT ? .absent : .failed(errno), -1) }
        let read = readOpenFile(fd)
        guard case .data = read else { close(fd); return (read, -1) }
        return (read, fd)
    }

    private static func readOpenFile(_ fd: Int32) -> FileRead {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return .failed(errno) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .failed(EINVAL) }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 { out.append(contentsOf: buf[0..<n]); continue }
            if n == 0 { return .data(out) }
            if errno == EINTR { continue }
            return .failed(errno)
        }
    }

    private static func decodeLossStates(_ raw: Any?) -> [(id: String, state: LossSessionState)]? {
        guard let raw = raw else { return [] }
        guard let list = raw as? [Any] else { return nil }
        var out: [(id: String, state: LossSessionState)] = [], seen: Set<String> = []
        for item in list {
            guard let (id, st) = LossSessionState.decode(item), seen.insert(id).inserted else { return nil }
            out.append((id, st))
        }
        return out
    }

    private static func decodeLossRows(_ raw: [[String: Any]]) -> [LossRow]? {
        var out: [LossRow] = []

        for o in raw {
            guard let t = o["t"] as? String, !t.isEmpty,
                  let r = o["r"] as? String, !r.isEmpty,
                  let num = o["n"] as? NSNumber, !isJSONBool(num),
                  case let n = num.intValue, n > 0, Double(n) == num.doubleValue
            else { return nil }
            if let s = o["s"] {
                guard let sid = s as? String, !sid.isEmpty else { return nil }
                out.append(LossRow(sessionId: sid, eventType: t, reason: r, count: n))
            } else {
                out.append(LossRow(sessionId: nil, eventType: t, reason: r, count: n))
            }
        }
        return out
    }

    private struct PendingIntent { let reason: String; let victims: [LossVictim]; let queueInode: UInt64? }
    private struct PendingBox { let value: PendingIntent? }
    private static func decodeLossPending(_ raw: Any?) -> PendingBox? {
        guard let raw = raw else { return PendingBox(value: nil) }
        guard let o = raw as? [String: Any],
              let r = o["r"] as? String, !r.isEmpty,
              let vs = o["victims"] as? [[String: Any]], !vs.isEmpty
        else { return nil }
        var out: [LossVictim] = []
        for v in vs {
            guard let e = v["e"] as? String, !e.isEmpty,
                  let t = v["t"] as? String, !t.isEmpty,
                  let s = v["s"] as? String, !s.isEmpty
            else { return nil }
            var seq: Int64?
            if let n = v["n"] {
                guard let text = n as? String, let k = Int64(text), String(k) == text else { return nil }
                seq = k
            }
            if let f = v["f"] { guard let f = f as? String, LossFamilies.isCanonical(f) else { return nil } }
            out.append(LossVictim(eventId: e, eventType: t, sessionId: s, sequence: seq, family: v["f"] as? String))
        }

        var ino: UInt64? = nil
        if let q = o["q"] {
            guard let text = q as? String, let n = UInt64(text) else { return nil }
            ino = n
        }
        return PendingBox(value: PendingIntent(reason: r, victims: out, queueInode: ino))
    }

    private static let lineHead = Data("{\"b64\":".utf8)
    private static func salvageAll(_ line: Data) -> (records: [QueuedRecord], fragments: Int, unknown: [Data])? {
        let raw = Array(line)
        var cursor = 0, torn = 0
        var out: [QueuedRecord] = [], unknown: [Data] = []
        while cursor < raw.count {
            while cursor < raw.count && [UInt8(0x20), 0x09, 0x0D].contains(raw[cursor]) { cursor += 1 }
            if cursor == raw.count { break }
            var depth = 0, quoted = false, escaped = false, end: Int?
            if raw[cursor] == 0x7B {
                for i in cursor..<raw.count {
                    let c = raw[i]
                    if quoted {
                        if escaped { escaped = false }
                        else if c == 0x5C { escaped = true }
                        else if c == 0x22 { quoted = false }
                    } else if c == 0x22 { quoted = true }
                    else if c == 0x7B { depth += 1 }
                    else if c == 0x7D {
                        depth -= 1
                        if depth == 0 { end = i + 1; break }
                    }
                }
            }
            if let limit = end {
                let object = Data(raw[cursor..<limit])
                if let r = decode(object) {
                    out.append(r); cursor = limit; continue
                }
                if (try? JSONSerialization.jsonObject(with: object)) is [String: Any] {
                    unknown.append(object); cursor = limit; continue
                }
            }

            torn += 1
            let tail = Data(raw[(cursor + 1)...])
            guard let head = tail.range(of: lineHead) else { break }
            cursor += 1 + head.lowerBound
        }
        return out.isEmpty ? nil : (out, torn, unknown)
    }

    private func reservedAdmitLocked() -> ((Int32) -> Bool)? {
        guard Self.isReservedName(url.lastPathComponent) else { return nil }
        return { [url] fd in Self.stillOwnedLocked(url, fd: fd) }
    }

    private struct ReservedRefusal: Error {}

    private static func isEmptyFile(_ fd: Int32) -> Bool {
        var st = stat()
        return fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_size == 0
    }

    static func exchangePaths(_ a: String, _ b: String) -> Bool {
        #if canImport(Darwin)
        return renamex_np(a, b, UInt32(RENAME_SWAP)) == 0
        #else
        typealias Renameat2 = @convention(c) (Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32) -> Int32
        guard let sym = dlsym(nil, "renameat2") else { errno = ENOSYS; return false }
        return unsafeBitCast(sym, to: Renameat2.self)(AT_FDCWD, a, AT_FDCWD, b, 2  ) == 0
        #endif
    }

    private static func stillOwnedLocked(_ url: URL, fd: Int32) -> Bool {
        var a = stat(), b = stat()
        guard fstat(fd, &a) == 0, (a.st_mode & S_IFMT) == S_IFREG, lstat(url.path, &b) == 0,
              a.st_ino == b.st_ino, a.st_dev == b.st_dev else { return false }
        return canOpenQueue(url, read: readFile(url.path))
    }

    private struct AppendNotRolledBack: Error {
        let write: Error

        let landed: Data?
    }

    struct CreatedUnheld: Error { let code: Int32 }

    static var afterCreatedUnheldForTesting: ((String) -> Void)?

    private static func appendLine(_ line: Data, toPath path: String,
                                   truncate: (Int32, off_t) -> Int32,
                                   failAfter: Int? = nil,
                                   failCode: Int32 = ENOSPC,
                                   admit: ((Int32) -> Bool)? = nil,
                                   created: ((Int32) -> Void)? = nil) throws {
        var fd: Int32 = -1
        if admit == nil && created != nil {
            for _ in 0..<3 where fd < 0 {
                fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                if fd >= 0 {
                    let hold = holdFailsForTesting ? -1 : holdDescriptor(fd)
                    guard hold >= 0 else {
                        let code = holdFailsForTesting ? EMFILE : errno

                        afterCreatedUnheldForTesting?(path)
                        close(fd)
                        throw CreatedUnheld(code: code)
                    }
                    created?(hold)
                    break
                }
                guard errno == EEXIST else { throw QueueError.openFailed(code: errno) }
                afterExclusiveCreateRefusedForTesting?(path)
                fd = open(path, O_WRONLY | O_APPEND | O_CLOEXEC)
                if fd < 0 && errno != ENOENT { throw QueueError.openFailed(code: errno) }
            }
            guard fd >= 0 else { throw QueueError.openFailed(code: ENOENT) }
        }
        if fd < 0 {
            fd = open(path, admit == nil ? O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC
                                         : O_WRONLY | O_APPEND | O_NONBLOCK | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            if admit != nil && errno == ENOENT { throw ReservedRefusal() }
            throw QueueError.openFailed(code: errno)
        }
        defer { close(fd) }
        if let admit = admit {
            guard flock(fd, LOCK_EX) == 0 else { throw QueueError.openFailed(code: errno) }
            guard admit(fd) else { throw ReservedRefusal() }
        }
        let before = lseek(fd, 0, SEEK_END)
        guard before >= 0 else { throw QueueError.writeFailed(code: errno) }
        do {
            if let n = failAfter {
                try writeAll(line.prefix(n), fd: fd)
                throw QueueError.writeFailed(code: failCode)
            }
            try writeAll(line, fd: fd)
        } catch {
            if truncate(fd, before) != 0 {
                throw AppendNotRolledBack(write: error,
                                          landed: readBack(path: path, from: before,
                                                           max: line.count + 1))
            }
            throw error
        }
    }

    private static func readBack(path: String, from offset: off_t, max: Int) -> Data? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: max)
        var got = 0
        while got < max {
            let n = buf.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress!.advanced(by: got), max - got, offset + off_t(got))
            }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            got += n
        }
        return Data(buf[0..<got])
    }

    private static func writeAll(_ data: Data, fd: Int32) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                #if canImport(Darwin)
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                #else
                let n = Glibc.write(fd, base.advanced(by: written), raw.count - written)
                #endif
                if n < 0 {
                    if errno == EINTR { continue }
                    throw QueueError.writeFailed(code: errno)
                }
                written += n
            }
        }
    }

    enum LegacyScrub: Equatable {
        case unchanged
        case scrubbed(QueuedRecord)

        case unscrubbable
    }

    static func legacyIncidentScrub(_ r: QueuedRecord) -> LegacyScrub {
        guard incidentTypes.contains(r.eventType) else {
            return wireTypesNameAnIncident([UInt8](r.bytes)) ? .unscrubbable : .unchanged
        }
        let threadKey = Array("\"threadName\"".utf8)
        let moduleKey = Array("\"module\"".utf8)

        guard sensitiveKeysAreUnambiguous([UInt8](r.bytes)) else { return .unscrubbable }

        guard let original = (try? JSONSerialization.jsonObject(with: r.bytes)) as? [String: Any]
        else { return .unscrubbable }

        var expected = original
        var touched = false
        if expected.removeValue(forKey: "threadName") != nil { touched = true }
        if var frames = original["frames"] as? [Any] {
            for (i, f) in frames.enumerated() {
                guard var obj = f as? [String: Any] else { continue }
                if let m = obj["module"] as? String, IncidentFrameModule.isPathBearing(m) {
                    obj.removeValue(forKey: "module"); frames[i] = obj; touched = true
                }
            }
            expected["frames"] = frames
        }
        guard touched else { return .unchanged }

        let b = [UInt8](r.bytes)
        guard let top = scanObject(b, at: 0), top.end == trailingStart(b) else { return .unscrubbable }
        var cuts: [Range<Int>] = []
        let topThread = top.members.indices.filter { top.members[$0].key == threadKey }
        guard topThread.count <= 1 else { return .unscrubbable }
        if let h = topThread.first {
            guard let c = cutRange(top.members, h) else { return .unscrubbable }
            cuts.append(c)
        }
        let topFrames = top.members.filter { $0.key == Array("\"frames\"".utf8) }
        guard topFrames.count <= 1 else { return .unscrubbable }
        if let fr = topFrames.first, b[fr.valueStart] == UInt8(ascii: "[") {
            guard let elements = scanArray(b, at: fr.valueStart) else { return .unscrubbable }
            for el in elements where b[el.lowerBound] == UInt8(ascii: "{") {
                guard let obj = scanObject(b, at: el.lowerBound) else { return .unscrubbable }
                let mods = obj.members.indices.filter { obj.members[$0].key == moduleKey }
                guard mods.count <= 1 else { return .unscrubbable }
                guard let mi = mods.first else { continue }
                let mm = obj.members[mi]
                let raw = Data(b[mm.valueStart..<mm.valueEnd])
                guard let value = try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)
                else { return .unscrubbable }
                guard let text = value as? String, IncidentFrameModule.isPathBearing(text) else { continue }
                guard let c = cutRange(obj.members, mi) else { return .unscrubbable }
                cuts.append(c)
            }
        }
        var out = b
        for c in cuts.sorted(by: { $0.lowerBound > $1.lowerBound }) { out.removeSubrange(c) }

        guard let after = try? JSONSerialization.jsonObject(with: Data(out)),
              let lhs = try? JSONSerialization.data(withJSONObject: after, options: [.sortedKeys]),
              let rhs = try? JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys]),
              lhs == rhs
        else { return .unscrubbable }
        return .scrubbed(QueuedRecord(eventId: r.eventId, eventType: r.eventType,
                                      sessionId: r.sessionId, sequence: r.sequence,
                                      monotonicNanos: r.monotonicNanos, bytes: Data(out)))
    }

    private static let incidentTypes: Set<String> = ["mobile_crash", "mobile_hang"]

    private static func decodedKey(_ raw: [UInt8]) -> String? {
        guard raw.count >= 2 else { return nil }
        if !raw.contains(0x5C) { return String(decoding: raw[1..<(raw.count - 1)], as: UTF8.self) }
        return (try? JSONSerialization.jsonObject(with: Data(raw), options: .fragmentsAllowed)) as? String
    }

    private static func wireTypesNameAnIncident(_ b: [UInt8]) -> Bool {
        guard let top = scanObject(b, at: 0), top.end == trailingStart(b) else {
            return b.contains(0x7B)
        }
        for m in top.members {
            guard m.key == Array("\"eventType\"".utf8) || m.key.contains(0x5C),
                  decodedKey(m.key) == "eventType" else { continue }
            let raw = Data(b[m.valueStart..<m.valueEnd])
            if let v = (try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)) as? String,
               incidentTypes.contains(v) { return true }
        }
        return false
    }

    private static func sensitiveKeysAreUnambiguous(_ b: [UInt8]) -> Bool {
        guard let top = scanObject(b, at: 0), top.end == trailingStart(b) else { return false }
        func names(_ members: [ScannedMember]) -> [String]? {
            var out: [String] = []
            for m in members {
                guard let k = decodedKey(m.key) else { return nil }
                out.append(k)
            }
            return out
        }
        guard let topNames = names(top.members),
              topNames.filter({ $0 == "threadName" }).count <= 1,
              topNames.filter({ $0 == "frames" }).count <= 1 else { return false }
        for (i, m) in top.members.enumerated() where topNames[i] == "frames" {
            guard b[m.valueStart] == UInt8(ascii: "[") else { continue }
            guard let elements = scanArray(b, at: m.valueStart) else { return false }
            for el in elements where b[el.lowerBound] == UInt8(ascii: "{") {
                guard let obj = scanObject(b, at: el.lowerBound), let n = names(obj.members),
                      n.filter({ $0 == "module" }).count <= 1 else { return false }
            }
        }
        return true
    }

    struct ScannedMember { let start: Int; let end: Int; let key: [UInt8]; let valueStart: Int; let valueEnd: Int }

    private static let ws: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]

    private static func trailingStart(_ b: [UInt8]) -> Int {
        var e = b.count
        while e > 0, ws.contains(b[e - 1]) { e -= 1 }
        return e
    }

    private static func skipWS(_ b: [UInt8], _ i: inout Int) { while i < b.count, ws.contains(b[i]) { i += 1 } }

    private static func skipString(_ b: [UInt8], _ i: Int) -> Int? {
        var j = i + 1
        while j < b.count {
            if b[j] == 0x5C { j += 2; continue }
            if b[j] == 0x22 { return j + 1 }
            j += 1
        }
        return nil
    }

    private static func skipValue(_ b: [UInt8], _ i: Int) -> Int? {
        var j = i
        skipWS(b, &j)
        guard j < b.count else { return nil }
        if b[j] == 0x22 { return skipString(b, j) }
        if b[j] == 0x7B || b[j] == 0x5B {
            var depth = 0
            while j < b.count {
                let c = b[j]
                if c == 0x22 { guard let n = skipString(b, j) else { return nil }; j = n; continue }
                if c == 0x7B || c == 0x5B { depth += 1 }
                if c == 0x7D || c == 0x5D { depth -= 1; if depth == 0 { return j + 1 } }
                j += 1
            }
            return nil
        }
        while j < b.count, ![0x2C, 0x7D, 0x5D, 0x20, 0x09, 0x0A, 0x0D].contains(b[j]) { j += 1 }
        return j
    }

    static func scanObject(_ b: [UInt8], at i0: Int) -> (members: [ScannedMember], end: Int)? {
        var i = i0
        skipWS(b, &i)
        guard i < b.count, b[i] == 0x7B else { return nil }
        i += 1
        var members: [ScannedMember] = []
        skipWS(b, &i)
        if i < b.count, b[i] == 0x7D { return (members, i + 1) }
        while i < b.count {
            skipWS(b, &i)
            let start = i
            guard i < b.count, b[i] == 0x22, let ke = skipString(b, i) else { return nil }
            let key = Array(b[i..<ke])
            i = ke
            skipWS(b, &i)
            guard i < b.count, b[i] == 0x3A else { return nil }
            i += 1
            skipWS(b, &i)
            let vs = i
            guard let ve = skipValue(b, i) else { return nil }
            i = ve
            members.append(ScannedMember(start: start, end: ve, key: key, valueStart: vs, valueEnd: ve))
            skipWS(b, &i)
            guard i < b.count else { return nil }
            if b[i] == 0x2C { i += 1; continue }
            if b[i] == 0x7D { return (members, i + 1) }
            return nil
        }
        return nil
    }

    private static func scanArray(_ b: [UInt8], at i0: Int) -> [Range<Int>]? {
        var i = i0
        guard i < b.count, b[i] == 0x5B else { return nil }
        i += 1
        var out: [Range<Int>] = []
        skipWS(b, &i)
        if i < b.count, b[i] == 0x5D { return out }
        while i < b.count {
            skipWS(b, &i)
            let s = i
            guard let e = skipValue(b, i) else { return nil }
            out.append(s..<e)
            i = e
            skipWS(b, &i)
            guard i < b.count else { return nil }
            if b[i] == 0x2C { i += 1; continue }
            if b[i] == 0x5D { return out }
            return nil
        }
        return nil
    }

    private static func cutRange(_ members: [ScannedMember], _ h: Int) -> Range<Int>? {
        if h + 1 < members.count { return members[h].start..<members[h + 1].start }
        if h > 0 { return members[h - 1].end..<members[h].end }
        return nil
    }

    private static func encode(_ r: QueuedRecord) throws -> Data {
        let obj: [String: Any] = [
            "eventId": r.eventId, "eventType": r.eventType, "sessionId": r.sessionId,
            "sequence": r.sequence, "monotonicNanos": r.monotonicNanos,
            "b64": r.bytes.base64EncodedString(),
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        else { throw QueueError.encodeFailed }
        return d + Data([0x0A])
    }

    private static func decode(_ line: Data) -> QueuedRecord? {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let eventId = o["eventId"] as? String, !eventId.isEmpty,
              let eventType = o["eventType"] as? String, !eventType.isEmpty,
              let sessionId = o["sessionId"] as? String, !sessionId.isEmpty,
              let seq = (o["sequence"] as? NSNumber)?.int64Value,
              let mono = o["monotonicNanos"] as? String, WireFormat.isCanonical(mono),
              let b64 = o["b64"] as? String,
              let bytes = Data(base64Encoded: b64)
        else { return nil }
        return QueuedRecord(eventId: eventId, eventType: eventType, sessionId: sessionId,
                            sequence: seq, monotonicNanos: mono, bytes: bytes)
    }
}

public struct QueueFileIdentity: Equatable, Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

final class QueueFileAttestation {
    let fd: Int32
    let identity: QueueFileIdentity

    init?(adopting fd: Int32) {
        var st = stat()
        guard fd >= 0 else { return nil }
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { close(fd); return nil }
        self.fd = fd
        self.identity = QueueFileIdentity(device: UInt64(truncatingIfNeeded: st.st_dev), inode: UInt64(st.st_ino))
    }

    var isLinked: Bool {
        var st = stat()
        return fstat(fd, &st) == 0 && st.st_nlink > 0
    }
    deinit { close(fd) }
}

extension DurableEventQueue {
    public var installedFileIdentity: QueueFileIdentity? {
        lock.lock(); defer { lock.unlock() }
        releaseErasedAttestationLocked()
        return attestation?.identity
    }

    public func attests(openFile fd: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        releaseErasedAttestationLocked()
        guard let mine = attestation?.identity else { return false }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return QueueFileIdentity(device: UInt64(truncatingIfNeeded: st.st_dev), inode: UInt64(st.st_ino)) == mine
    }

    static func holdDescriptor(_ fd: Int32) -> Int32 { fcntl(fd, F_DUPFD_CLOEXEC, 0) }

    private func releaseErasedAttestationLocked() {
        if let a = attestation, !a.isLinked { attestation = nil }
    }

    private func attestLoadedLocked(_ read: FileRead?, hold: Int32) {
        if let read = read, case .data = read, hold >= 0 {
            attestation = QueueFileAttestation(adopting: hold)
        } else {
            if hold >= 0 { close(hold) }
            attestation = nil
        }
    }

    private func attestCreatedLocked(_ fd: Int32) {
        attestation = QueueFileAttestation(adopting: fd)
    }

    private func installAttestedLocked(_ prepared: PreparedQueue) throws {
        let hold = Self.holdDescriptor(prepared.fd)
        do { try installPreparedLocked(prepared) } catch {
            if hold >= 0 { close(hold) }
            throw error
        }
        attestation = hold >= 0 ? QueueFileAttestation(adopting: hold) : nil
    }
}

struct ReclaimIntent: Equatable {
    struct Line: Equatable { let offset: Int; let length: Int }
    let beforeLength: Int
    let beforeSHA256: String
    let lines: [Line]
    let afterLength: Int
    let afterSHA256: String

    var stored: [String: Any] {
        ["bl": String(beforeLength), "bh": beforeSHA256,
         "l": lines.map { [String($0.offset), String($0.length)] },
         "al": String(afterLength), "ah": afterSHA256]
    }

    static func decode(_ raw: Any?) -> ReclaimIntent? {
        guard let o = raw as? [String: Any], o.count == 5,
              let bl = (o["bl"] as? String).flatMap(Int.init), bl >= 0,
              let al = (o["al"] as? String).flatMap(Int.init), al >= 0, al < bl,
              let bh = o["bh"] as? String, isDigest(bh), let ah = o["ah"] as? String, isDigest(ah),
              let raws = o["l"] as? [[String]], !raws.isEmpty, raws.count <= 4_096 else { return nil }

        var lines: [Line] = [], at = 0, removed = 0
        for r in raws {
            guard r.count == 2, let off = Int(r[0]), let len = Int(r[1]), off >= at, off <= bl,
                  len > 0, len <= bl - off else { return nil }
            lines.append(Line(offset: off, length: len))
            at = off + len
            removed += len
        }
        guard bl - removed == al else { return nil }
        return ReclaimIntent(beforeLength: bl, beforeSHA256: bh, lines: lines, afterLength: al, afterSHA256: ah)
    }

    private static func isDigest(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }
}

extension DurableEventQueue: HandoffRefuser {
    var eraseMark: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return completedErases
    }

    func noteNeverAppended(_ event: MobileEvent, refusedAt mark: UInt64) {
        lock.lock(); defer { lock.unlock() }
        recoverLocked()
        guard mark == completedErases, lossStates.contains(where: { $0.id == event.sessionId }) else { return }
        noteRefusedLocked(event)
    }
}
