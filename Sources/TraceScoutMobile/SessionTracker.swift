import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum LifecycleSignal: Equatable {
    case willResignActive
    case didEnterBackground
    case willEnterForeground
    case didBecomeActive
    case willTerminate
    case memoryWarning(availableMemoryMb: Double?)
}

/// Receives emitted events. The host chooses how to store or forward them.
public protocol EventSink: AnyObject {
    func accept(_ event: MobileEvent)
}

public enum SinkReceipt: Equatable, Sendable {
    case stored

    case notWritten

    /// Storage status is unknown. Retrying a write could duplicate a record.
    case unknown
}

public protocol AcknowledgingEventSink: EventSink {
    func acceptWithReceipt(_ event: MobileEvent) -> SinkReceipt
}

extension SinkReceipt {
    public static func deliver(_ event: MobileEvent, to sink: EventSink) -> SinkReceipt {
        if let acknowledging = sink as? AcknowledgingEventSink {
            return acknowledging.acceptWithReceipt(event)
        }
        sink.accept(event)
        return .unknown
    }
}

public final class InMemoryEventSink: EventSink, AcknowledgingEventSink {
    private let lock = NSLock()
    private var _events: [MobileEvent] = []
    public init() {}
    public func accept(_ event: MobileEvent) { _ = acceptWithReceipt(event) }
    /// An encoding or open failure leaves no record. A failed write can leave a partial record.
    public func acceptWithReceipt(_ event: MobileEvent) -> SinkReceipt {
        lock.lock(); _events.append(event); lock.unlock()
        ReplayAvailability.noteLocalWrite(event)
        return .stored
    }
    public var events: [MobileEvent] { lock.lock(); defer { lock.unlock() }; return _events }
}

public final class JSONLinesEventSink: EventSink, AcknowledgingEventSink {
    private let url: URL
    private let lock = NSLock()

    public var onError: ((Error) -> Void)?

    public enum SinkError: Error, Equatable {
        case createFailed(path: String)
        case openFailed(code: Int32)
        case writeFailed(code: Int32)
    }

    public init(url: URL, onError: ((Error) -> Void)? = nil) {
        self.url = url
        self.onError = onError

        let existed = FileManager.default.fileExists(atPath: url.path)
        JSONLinesEventSink.afterInitExistenceCheckForTesting?(url.path)
        var created = false
        if !existed {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            if fd >= 0 {
                close(fd)
                created = true
            } else if errno == EEXIST {
                var lst = stat(), tst = stat()
                if lstat(url.path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFLNK,
                   stat(url.path, &tst) != 0, errno == ENOENT {
                    let through = open(url.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
                    if through >= 0 { close(through); created = true }
                    else {
                        if errno == EACCES { restricted = true; created = true }
                        onError?(SinkError.createFailed(path: url.path))
                    }
                } else {
                    created = true
                }
            } else {
                if errno == EACCES { restricted = true }
                onError?(SinkError.createFailed(path: url.path))
            }
        }
        seenLog = existed || created
    }

    nonisolated(unsafe) static var afterInitExistenceCheckForTesting: ((String) -> Void)?

    public func accept(_ event: MobileEvent) { _ = acceptWithReceipt(event) }

    public func acceptWithReceipt(_ event: MobileEvent) -> SinkReceipt {
        do {
            var data = try event.jsonData()
            data.append(0x0A)
            lock.lock(); defer { lock.unlock() }
            do {
                ownTail = try JSONLinesEventSink.append(data, toPath: url.path, ownTail: ownTail,
                                                        restricted: &restricted, seenLog: &seenLog,
                                                        hooks: Hooks(afterTailCheck: afterTailCheckForTesting,
                                                                     afterReadWriteRefused: afterReadWriteRefusedForTesting,
                                                                     beforeLock: beforeLockForTesting,
                                                                     afterLock: afterLockForTesting,
                                                                     afterWrite: afterWriteForTesting),
                                                        lockWait: lockWaitForTesting)
            } catch {
                ownTail = nil
                throw error
            }
            ReplayAvailability.noteLocalWrite(event)
            return .stored
        } catch SinkError.writeFailed(let code) {
            ReplayAvailability.noteLocalWrite(event)
            onError?(SinkError.writeFailed(code: code))
            return .unknown
        } catch {
            onError?(error)
            return .notWritten
        }
    }

    typealias Tail = (ino: UInt64, dev: UInt64, end: off_t)
    private var ownTail: Tail?

    var afterTailCheckForTesting: ((String) -> Void)?

    var afterReadWriteRefusedForTesting: ((String) -> Void)?

    var beforeLockForTesting: ((String) -> Void)?

    var afterLockForTesting: ((String) -> Void)?

    var afterWriteForTesting: ((String) -> Void)?

    var lockWaitForTesting: TimeInterval = JSONLinesEventSink.lockWait

    private var restricted = false

    private var seenLog = false

    static let lockWait: TimeInterval = 0.25

    struct Hooks {
        var afterTailCheck: ((String) -> Void)?
        var afterReadWriteRefused: ((String) -> Void)?
        var beforeLock: ((String) -> Void)?
        var afterLock: ((String) -> Void)?
        var afterWrite: ((String) -> Void)?
    }

    private static func identityAtPath(_ path: String) -> (dev: UInt64, ino: UInt64)? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return (UInt64(truncatingIfNeeded: st.st_dev), UInt64(st.st_ino))
    }

    private static func append(_ data: Data, toPath path: String, ownTail: Tail?,
                               restricted: inout Bool, seenLog: inout Bool, hooks: Hooks = Hooks(),
                               lockWait: TimeInterval = lockWait) throws -> Tail {
        var attempt = 0
        var createMode: mode_t? = (seenLog || restricted) ? nil : 0o644
        while true {
            attempt += 1
            let (fd, tailReadable) = try openForAppend(path, restricted: &restricted,
                                                       createMode: createMode, hooks: hooks)
            defer { close(fd) }
            seenLog = true
            createMode = nil
            hooks.beforeLock?(path)
            try lockExclusively(fd, wait: lockWait)
            defer { _ = flock(fd, LOCK_UN) }
            var st = stat()
            let described = fstat(fd, &st) == 0
            let current = described && st.st_nlink > 0
                && identityAtPath(path).map {
                    $0.dev == UInt64(truncatingIfNeeded: st.st_dev) && $0.ino == UInt64(st.st_ino)
                } == true
            guard current else {
                createMode = nil
                if attempt < 3 { continue }
                throw SinkError.openFailed(code: ESTALE)
            }
            hooks.afterLock?(path)
            let tail = try appendLocked(data, fd: fd, tailReadable: tailReadable, ownTail: ownTail,
                                        path: path, afterTailCheck: hooks.afterTailCheck)
            hooks.afterWrite?(path)
            var post = stat()
            guard fstat(fd, &post) == 0 else { throw SinkError.writeFailed(code: errno) }

            guard post.st_nlink > 0 else { throw SinkError.writeFailed(code: ESTALE) }
            return tail
        }
    }

    private static func lockExclusively(_ fd: Int32, wait: TimeInterval) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + wait
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let e = errno
            if e == EINTR { continue }
            guard e == EWOULDBLOCK || e == EAGAIN else { throw SinkError.openFailed(code: e) }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw SinkError.openFailed(code: EWOULDBLOCK)
            }
            usleep(1_000)
        }
    }

    private static func openForAppend(_ path: String, restricted: inout Bool,
                                      createMode: mode_t?, hooks: Hooks) throws -> (Int32, Bool) {
        var fd: Int32
        if !restricted, let mode = createMode {
            fd = open(path, O_RDWR | O_APPEND | O_CREAT, mode)
        } else {
            fd = open(path, O_RDWR | O_APPEND)
        }
        var tailReadable = true

        if fd < 0 && errno == EACCES {
            restricted = true
            hooks.afterReadWriteRefused?(path)
            fd = open(path, O_WRONLY | O_APPEND)
            tailReadable = false
        }
        guard fd >= 0 else { throw SinkError.openFailed(code: errno) }
        return (fd, tailReadable)
    }

    private static func appendLocked(_ data: Data, fd: Int32, tailReadable: Bool, ownTail: Tail?,
                                     path: String, afterTailCheck: ((String) -> Void)?) throws -> Tail {
        var data = data
        let end = lseek(fd, 0, SEEK_END)
        guard end >= 0 else { throw SinkError.openFailed(code: errno) }
        if end > 0 {
            if tailReadable {
                var last: UInt8 = 0
                guard pread(fd, &last, 1, end - 1) == 1 else { throw SinkError.openFailed(code: errno) }
                if last != 0x0A { data.insert(0x0A, at: data.startIndex) }
            } else {
                var st = stat()
                let same = fstat(fd, &st) == 0 && Int64(st.st_size) == Int64(end) && ownTail.map {
                    $0.ino == UInt64(st.st_ino) && $0.dev == UInt64(truncatingIfNeeded: st.st_dev) && $0.end == end
                } == true
                if !same { data.insert(0x0A, at: data.startIndex) }
            }
        }
        afterTailCheck?(path)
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
                    throw SinkError.writeFailed(code: errno)
                }
                written += n
            }
        }

        var st = stat()
        let after = lseek(fd, 0, SEEK_CUR)
        guard fstat(fd, &st) == 0, after >= 0, Int64(st.st_size) == Int64(after) else {
            return (0, 0, -1)
        }
        return (UInt64(st.st_ino), UInt64(truncatingIfNeeded: st.st_dev), after)
    }
}

/// Tracks session state and emits events through the supplied sink.
public final class SessionTracker {
    public let config: TraceScoutConfig
    private let sink: EventSink

    private let governance: GovernedDomain?

    private var replaySession: ReplayAvailability.LiveSession?

    private let retiredLock = NSLock()
    private var retiredFlag = false
    var isRetired: Bool { retiredLock.lock(); defer { retiredLock.unlock() }; return retiredFlag }

    func retireForGovernance() {
        lock.lock(); defer { lock.unlock() }
        retiredLock.lock(); retiredFlag = true; retiredLock.unlock()
        endLocked(reason: .manual, atMono: nil, atWall: nil)

        if let ev = heldEnd { noteEndOutcomeLocked(ev.sessionId, .unconfirmed) }
        heldEnd = nil
    }

    private let receiptSink: AcknowledgingEventSink?
    private var ungovernedPictures = 0
    private let clock: CaptureClock

    var clockReading: (wallMillis: Int64, monotonicNanos: Int64) {
        (clock.wallMillis(), clock.monotonicNanos())
    }
    private let device: DeviceInfo?

    private let appIdentifier: String?

    private let lock = OwnerAwareLock()

    private func readingGuardedState<T>(_ body: () -> T) -> T {
        if lock.isHeldByCurrentThread { return body() }
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var captureClock: CaptureClock { clock }

    public private(set) var anonymousId: String
    public private(set) var sessionId: String? {
        didSet { if oldValue != sessionId { bumpOwnerGenerationLocked() } }
    }
    public private(set) var appState: MobileEvent.AppState

    private var userId: String? {
        didSet { if oldValue != userId { bumpOwnerGenerationLocked() } }
    }

    private var ownerGeneration: UInt64 = 0 {
        didSet { publishCallTimeScreenMirror() }
    }
    private func bumpOwnerGenerationLocked() { ownerGeneration &+= 1 }

    var ownerAtCall: UInt64 {
        callTimeScreenLock.lock(); defer { callTimeScreenLock.unlock() }
        return callTimeOwnerGeneration
    }
    private var sequence = 0
    private var eventsInSession = 0
    private var sessionStartedMono: Int64 = 0

    private var identityReplacedMono: Int64 = Int64.min

    private var identityNamedMono: Int64 = Int64.min
    private var backgroundedAtMono: Int64?
    private var backgroundedAtWall: Int64?
    private var hasStartedInProcess = false

    private var lastSessionEnded = false

    private var lastEmittedMono: Int64 = 0

    private var currentScreen: MobileEvent.ScreenIdentity? {
        didSet { publishCallTimeScreenMirror() }
    }

    private var neverRecordScreens = Set<String>() {
        didSet { publishCallTimeScreenMirror() }
    }

    private let callTimeScreenLock = NSLock()
    private var callTimeScreen: MobileEvent.ScreenIdentity?
    private var callTimeNeverRecord = Set<String>()
    private var callTimeNeverRecordCleared: [String: Int64] = [:]
    private var callTimeOwnerGeneration: UInt64 = 0
    private func publishCallTimeScreenMirror() {
        callTimeScreenLock.lock(); defer { callTimeScreenLock.unlock() }
        callTimeScreen = currentScreen
        callTimeNeverRecord = neverRecordScreens
        callTimeNeverRecordCleared = neverRecordClearedMono
        callTimeOwnerGeneration = ownerGeneration
    }

    private var neverRecordClearedMono: [String: Int64] = [:] {
        didSet { publishCallTimeScreenMirror() }
    }

    struct NeverRecordDeclarations {
        var screens = Set<String>()
        var clearedMono: [String: Int64] = [:]
        let clock: CaptureClock

        mutating func mark(_ screenId: String) -> Bool {
            guard MobileEvent.ScreenIdentity(screenId: screenId).isWellFormed else { return false }
            screens.insert(screenId)
            clearedMono.removeValue(forKey: screenId)
            return true
        }
        mutating func clear(_ screenId: String) -> Bool {
            guard MobileEvent.ScreenIdentity(screenId: screenId).isWellFormed else { return false }
            if screens.remove(screenId) != nil { clearedMono[screenId] = clock.monotonicNanos() }
            return true
        }
    }

    var neverRecordDeclarations: NeverRecordDeclarations {
        callTimeScreenLock.lock(); defer { callTimeScreenLock.unlock() }
        return NeverRecordDeclarations(screens: callTimeNeverRecord,
                                       clearedMono: callTimeNeverRecordCleared, clock: clock)
    }

    func adopt(_ d: NeverRecordDeclarations) {
        lock.lock(); defer { lock.unlock() }
        neverRecordClearedMono = d.clearedMono
        neverRecordScreens = d.screens
    }

    private var gestureLifecycle = InteractionGestureLifecycle()

    private var baselineSnapshotId: String?
    private var baselineScreenId: String?
    private var baselineNodes: [Int: WireNode] = [:]

    lazy var incidentBuildIdentity: MobileEvent.BuildIdentity? = MachOBuildIdentity.processDeclaration

    lazy var incidentImageTextSize: UInt64? = MachOBuildIdentity.processIdentity?.textVMSize

    public init(config: TraceScoutConfig, sink: EventSink, clock: CaptureClock = SystemCaptureClock(),
                anonymousIdStore: AnonymousIdStore, device: DeviceInfo? = nil,
                appIdentifier: String? = nil,
                initialAppState: MobileEvent.AppState = .foreground) {
        self.config = config
        self.sink = sink
        self.receiptSink = sink as? AcknowledgingEventSink
        self.governance = (sink as? GovernedEventSink)?.governedDomain
        self.clock = clock
        self.device = device

        self.appIdentifier = TraceScoutConfig.bounded(appIdentifier, 200)
        self.appState = initialAppState
        if let existing = anonymousIdStore.load() {
            anonymousId = existing
        } else {
            let fresh = Identity.newAnonymousId()
            anonymousIdStore.save(fresh)
            anonymousId = fresh
        }
        governance?.register(self)
    }

    public var isActive: Bool { readingGuardedState { sessionId != nil } }

    /// The current session identifier, if any.
    public var currentSessionId: String? { readingGuardedState { sessionId } }

    @discardableResult
    public func start(reason: MobileEvent.StartReason? = nil, launchDurationMs: Double? = nil) -> String {
        lock.lock(); defer { lock.unlock() }
        endPendingSignOutLocked()
        if let sid = sessionId { return sid }
        let r = reason ?? (hasStartedInProcess ? .manual : .coldStart)
        beginLocked(reason: r, launchDurationMs: launchDurationMs)

        if sessionId != nil { hasStartedInProcess = true }
        return sessionId ?? ""
    }

    public enum SessionEndEmission: String {
        case emitted

        case alreadyEmitted = "already_emitted"

        case noSession = "no_session"

        case refused
    }

    /// Forwards the event to the sink. A custom EventSink without receipts returns an unknown storage outcome.
    @discardableResult
    public func endSessionWithOutcome() -> SessionEndEmission {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else {
            if heldEnd != nil {
                switch offerHeldEndLocked() {
                case .stored: return .emitted
                case .notWritten, .unknown: return .refused
                }
            }
            return lastSessionEnded ? .alreadyEmitted : .noSession
        }
        switch endLocked(reason: .manual, atMono: nil, atWall: nil, holdEndIfNotWritten: true) {
        case .stored: return .emitted
        case .notWritten, .unknown: return .refused
        }
    }

    @discardableResult
    public func endSessionNamed(_ sessionId: String) -> SessionEndEmission {
        lock.lock(); defer { lock.unlock() }
        if !sessionId.isEmpty, self.sessionId == sessionId {
            switch endLocked(reason: .manual, atMono: nil, atWall: nil, holdEndIfNotWritten: true) {
            case .stored: return .emitted
            case .notWritten, .unknown: return .refused
            }
        }
        if !sessionId.isEmpty, heldEnd?.sessionId == sessionId {
            switch offerHeldEndLocked() {
            case .stored: return .emitted
            case .notWritten, .unknown: return .refused
            }
        }
        switch endOutcomes.first(where: { $0.sessionId == sessionId })?.state {
        case .stored?: return .alreadyEmitted
        case .held?, .unconfirmed?: return .refused
        case nil: return .noSession
        }
    }

    private var pendingSignOuts: [ObjectIdentifier: String] = [:]

    func signOutPending(session: String?, by view: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        pendingSignOuts[view] = session == sessionId ? session : nil
    }

    private func endPendingSignOutLocked() {
        guard let s = sessionId, pendingSignOuts.values.contains(s) else { return }
        endLocked(reason: .manual, atMono: nil, atWall: nil, holdEndIfNotWritten: true)
    }

    private enum EndState { case stored, held, unconfirmed }
    private var endOutcomes: [(sessionId: String, state: EndState)] = []
    static let endOutcomeBound = 16

    private func noteEndOutcomeLocked(_ sid: String, _ state: EndState) {
        if let i = endOutcomes.firstIndex(where: { $0.sessionId == sid }) {
            endOutcomes[i].state = state
            return
        }
        endOutcomes.append((sid, state))
        if endOutcomes.count > Self.endOutcomeBound {
            endOutcomes.removeFirst(endOutcomes.count - Self.endOutcomeBound)
        }
    }

    private var heldEnd: MobileEvent?

    @discardableResult
    private func offerHeldEndLocked() -> SinkReceipt {
        guard let ev = heldEnd else { return .unknown }
        let receipt: SinkReceipt
        if let receiptSink { receipt = receiptSink.acceptWithReceipt(ev) } else { sink.accept(ev); receipt = .unknown }
        if receipt != .notWritten {
            heldEnd = nil
            noteEndOutcomeLocked(ev.sessionId, receipt == .stored ? .stored : .unconfirmed)
        }
        return receipt
    }

    private func settleHeldEndLocked() {
        guard let ev = heldEnd else { return }
        offerHeldEndLocked()
        if heldEnd != nil { noteEndOutcomeLocked(ev.sessionId, .unconfirmed) }
        heldEnd = nil
    }

    public func endSession() {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { settleHeldEndLocked(); return }
        endLocked(reason: .manual, atMono: nil, atWall: nil)
    }

    @discardableResult
    public func identify(_ candidate: String?) -> Identify.Decision {
        identify(candidate, reportedAt: nil)
    }

    func identify(_ candidate: String?, reportedAt: Int64?) -> Identify.Decision {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else {
            return .refused(reason: Identify.refusedNoSession)
        }
        let decision = IdentityPolicy.classifyUserId(candidate)
        guard let accepted = decision.value, let length = decision.length else {
            return .refused(reason: Identify.refusalWord(decision.verdict)
                            ?? Identify.refusedInternalError)
        }

        endPendingSignOutLocked()
        guard sessionId != nil else { return .refused(reason: Identify.refusedNoSession) }
        let now = clock.monotonicNanos()
        let named = min(reportedAt ?? now, now)

        if reportedAt != nil, named < sessionStartedMono { return .refused(reason: "session_changed") }
        if reportedAt != nil, named <= identityNamedMono, userId != accepted {
            return .refused(reason: "session_owner_changed")
        }
        if let previous = userId, previous != accepted {
            identityReplacedMono = named

            gestureLifecycle.reset()
        }
        identityNamedMono = max(identityNamedMono, named)
        userId = accepted
        return .applied(length: length)
    }

    public var currentUserId: String? {
        readingGuardedState { userId }
    }

    public func handle(_ signal: LifecycleSignal) {
        lock.lock(); defer { lock.unlock() }

        guard sessionId != nil else {
            if case .willTerminate = signal { settleHeldEndLocked() }
            trackWhileIdleLocked(signal)
            return
        }
        switch signal {
        case .willResignActive:
            guard appState == .foreground else { return }
            appState = .inactive
            emitLifecycleLocked(.inactive)
        case .didEnterBackground:
            guard appState != .background else { return }
            appState = .background
            backgroundedAtMono = clock.monotonicNanos()
            backgroundedAtWall = clock.wallMillis()

            emitLifecycleLocked(.background, mono: backgroundedAtMono, wall: backgroundedAtWall)
        case .willEnterForeground:
            guard appState == .background else { return }
            let now = clock.monotonicNanos()
            let away = backgroundedAtMono.map { now - $0 } ?? 0
            if away >= config.inactivityTimeoutNanos {
                endLocked(reason: .inactivity, atMono: backgroundedAtMono, atWall: backgroundedAtWall)
                appState = .foreground
                beginLocked(reason: .warmStart, launchDurationMs: nil)
            } else {
                appState = .foreground
                emitLifecycleLocked(.foreground)
            }
            backgroundedAtMono = nil
            backgroundedAtWall = nil
        case .didBecomeActive:

            if appState == .inactive {
                appState = .foreground
                emitLifecycleLocked(.foreground)
            } else {
                appState = .foreground
            }
        case .willTerminate:
            emitLifecycleLocked(.terminate)
            endLocked(reason: .appTerminated, atMono: nil, atWall: nil)
        case .memoryWarning(let mb):
            var ev = baseLocked(.lifecycle)
            ev.transition = .memoryWarning
            if let mb = mb, mb.isFinite, mb >= 0 { ev.availableMemoryMb = mb }
            emitLocked(ev)
        }
    }

    private func trackWhileIdleLocked(_ signal: LifecycleSignal) {
        switch signal {
        case .willResignActive:      if appState == .foreground { appState = .inactive }
        case .didEnterBackground:    appState = .background
        case .willEnterForeground,
             .didBecomeActive:       appState = .foreground
        case .willTerminate,
             .memoryWarning:         break
        }
    }

    private func permitsReplayLocked(_ family: ReplayAvailability.Family, eventID: String? = nil) -> Bool {
        guard let governance else { return true }
        guard !isRetired, governance.admitsCapture, let revision = governance.revision else { return false }
        return governance.replayAvailability.allows(family, project: config.projectId, revision: revision, eventID: eventID)
    }

    private func emitReplayLocked(_ event: MobileEvent, family: ReplayAvailability.Family,
                                  previousMono: Int64) -> Bool {
        guard !isRetired, permitsReplayLocked(family, eventID: event.eventId) else {
            lastEmittedMono = previousMono
            return false
        }
        let observed = ReplayAvailability.observeHandoff(event.eventId) { deliverLocked(event) }
        let durable = governance?.replayAvailability.finish(event.eventId)
        let emitted: Bool
        if governance != nil {
            emitted = durable != nil && durable != .notWritten
        } else {
            emitted = observed.local || observed.accepted
        }
        let used = emitted || observed.local || durable != nil
        if used { sequence += 1 }

        ReplayAvailability.settleHandoff(observed.handoff, event, used: used)
        if emitted { eventsInSession += 1 }
        if !emitted && !observed.local { lastEmittedMono = previousMono }
        return emitted
    }

    private func beginLocked(reason: MobileEvent.StartReason, launchDurationMs: Double?) {
        if isRetired || governance?.admitsCapture == false { return }

        settleHeldEndLocked()
        sessionId = Identity.newSessionId(wallMillis: clock.wallMillis())

        if config.interactionCapture || config.networkCapture {
            let family: ReplayAvailability.Family = config.interactionCapture ? .interaction : .network
            replaySession = governance?.replayAvailability.sessionBegan(project: config.projectId, family: family)
            _ = permitsReplayLocked(family)
        }
        lastSessionEnded = false
        cordovaCustomEvents = nil
        sequence = 0
        eventsInSession = 0
        sessionStartedMono = clock.monotonicNanos()

        identityReplacedMono = Int64.min
        identityNamedMono = Int64.min

        userId = nil

        clearMutationBaselineLocked()

        gestureLifecycle.reset()
        var start = baseLocked(.sessionStart)
        start.startReason = reason

        start.captureMode = config.captureMode

        start.appIdentifier = appIdentifier
        emitLocked(start)
        var lc = baseLocked(.lifecycle)
        switch reason {
        case .coldStart, .resumedAfterProcessDeath: lc.transition = .coldStart
        case .warmStart: lc.transition = .warmStart
        case .hotStart, .manual: lc.transition = .hotStart
        }
        if let d = launchDurationMs, d.isFinite, d >= 0 { lc.lifecycleDurationMs = d }
        emitLocked(lc)
    }

    @discardableResult
    private func endLocked(reason: MobileEvent.EndReason, atMono: Int64?, atWall: Int64?,
                           holdEndIfNotWritten: Bool = false) -> SinkReceipt {
        guard sessionId != nil else { return .unknown }
        var ev = baseLocked(.sessionEnd, mono: atMono, wall: atWall)
        ev.endReason = reason
        let endMono = atMono ?? clock.monotonicNanos()
        ev.sessionDurationMs = max(0, (endMono - sessionStartedMono) / 1_000_000)
        ev.eventsEmitted = eventsInSession
        let receipt = emitLocked(ev)
        if holdEndIfNotWritten && receipt == .notWritten {
            if let older = heldEnd { noteEndOutcomeLocked(older.sessionId, .unconfirmed) }
            heldEnd = ev
            noteEndOutcomeLocked(ev.sessionId, .held)
        } else {
            noteEndOutcomeLocked(ev.sessionId, receipt == .stored ? .stored : .unconfirmed)
        }
        sessionId = nil
        replaySession = nil
        pendingSignOuts = [:]
        lastSessionEnded = true

        userId = nil

        backgroundedAtMono = nil
        backgroundedAtWall = nil
        clearMutationBaselineLocked()

        gestureLifecycle.reset()
        return receipt
    }

    private func clearMutationBaselineLocked() {
        baselineSnapshotId = nil
        baselineScreenId = nil
        baselineNodes = [:]
    }

    private func emitLifecycleLocked(_ t: MobileEvent.LifecycleTransition,
                                     mono: Int64? = nil, wall: Int64? = nil) {
        var ev = baseLocked(.lifecycle, mono: mono, wall: wall)
        ev.transition = t
        emitLocked(ev)
    }

    @discardableResult
    public func markNeverRecord(screenId: String) -> Bool {
        guard MobileEvent.ScreenIdentity(screenId: screenId).isWellFormed else {
            return false
        }
        lock.lock(); defer { lock.unlock() }
        neverRecordScreens.insert(screenId)

        neverRecordClearedMono.removeValue(forKey: screenId)
        return true
    }

    @discardableResult
    public func clearNeverRecord(screenId: String) -> Bool {
        guard MobileEvent.ScreenIdentity(screenId: screenId).isWellFormed else {
            return false
        }
        lock.lock(); defer { lock.unlock() }

        if neverRecordScreens.contains(screenId) {
            neverRecordClearedMono[screenId] = clock.monotonicNanos()
            neverRecordScreens.remove(screenId)
        }
        return true
    }

    public func isNeverRecord(screenId: String) -> Bool {
        readingGuardedState { neverRecordScreens.contains(screenId) }
    }

    /// Capture mode declared at the start of the session.
    public var declaredCaptureMode: MobileEvent.CaptureMode { config.captureMode }

    @discardableResult
    public func navigate(_ transition: MobileEvent.NavTransition,
                         to screen: MobileEvent.ScreenIdentity,
                         from fromScreenId: String? = nil,
                         durationMs: Double? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return false }

        guard screen.isWellFormed else { return false }

        if let given = fromScreenId,
           MobileEvent.ScreenIdentity.identifier(given, max: 64,
                                                 mustStartWithLetter: false) == nil {
            return false
        }
        let previous = fromScreenId ?? currentScreen?.screenId

        if transition == .initial { currentScreen = screen }
        var ev = baseLocked(.navigation)
        ev.navTransition = transition

        ev.fromScreenId = transition == .initial ? nil : previous
        ev.toScreenId = screen.screenId
        ev.toScreenName = screen.name

        if let d = durationMs, d.isFinite, d >= 0 { ev.navDurationMs = d }

        let receipt = emitLocked(ev)
        currentScreen = screen

        return receipt != .notWritten
    }

    @discardableResult
    public func captureHierarchy(classified: [CanonicalHierarchy.Classified],
                                 screen: MobileEvent.ScreenIdentity,
                                 reason: MobileEvent.SnapshotReason = .screenEntered,
                                 captureDurationMs: Double? = nil,
                                 degraded: Bool = false,
                                 classDefaults: [String: Treatment] = [:],
                                 webViewSegment: WebViewSegmentStamp? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return false }

        guard config.captureMode != .metadataOnly else { return false }
        guard screen.isWellFormed else { return false }
        currentScreen = screen

        let snapshotId = Identity.newULID(wallMillis: clock.wallMillis())

        if neverRecordScreens.contains(screen.screenId) {
            let evidence = CapturePrivacyEvidence.nonHierarchy(screenNeverRecord: true)
            emitSnapshotMarkerLocked(snapshotId: snapshotId, reason: reason,
                                     captureMode: .metadataOnly, evidence: evidence,
                                     content: .neverRecorded)

            clearMutationBaselineLocked()
            var ev = baseLocked(.viewHierarchy, evidence: evidence)
            ev.snapshotId = snapshotId

            ev.rootNodeId = 0
            ev.nodeCount = 0
            ev.nodes = []
            ev.captureDurationMs = 0
            ev.encoding = .json
            return emitLocked(ev) != .notWritten
        }

        let result = CanonicalHierarchy.resolve(classified, classDefaults: classDefaults)

        if result.nodes.isEmpty {
            emitSnapshotMarkerLocked(snapshotId: snapshotId, reason: reason,
                                     captureMode: .metadataOnly,
                                     evidence: .nonHierarchy(screenNeverRecord: false),
                                     content: .unavailable(.routeSurfaceCaptureEmpty))

            clearMutationBaselineLocked()
            return false
        }

        let evidence = CapturePrivacyEvidence.forHierarchy(result, screenNeverRecord: false)

        emitSnapshotMarkerLocked(snapshotId: snapshotId, reason: reason,
                                 captureMode: config.captureMode,
                                 evidence: .nonHierarchy(screenNeverRecord: false),

                                 content: .walked(wireframe: 0,
                                                  blocked: result.blockedCount))
        var ev = baseLocked(.viewHierarchy, evidence: evidence)

        ev.snapshotId = snapshotId
        ev.rootNodeId = result.rootNodeId ?? 0
        ev.nodeCount = result.nodeCount
        ev.nodes = result.nodes

        if let d = captureDurationMs, d.isFinite, d >= 0 { ev.captureDurationMs = d }
        ev.degraded = degraded ? true : nil
        ev.encoding = .json

        if let seg = webViewSegment, seg.nativeSessionId == sessionId {
            ev.webViewSegmentId = seg.segmentId
            ev.webViewBrowserPrivacyStatus = seg.browserPrivacyStatus
        }

        if emitLocked(ev) == .notWritten {
            clearMutationBaselineLocked()
            return false
        }

        guard !degraded else {
            clearMutationBaselineLocked()
            return true
        }

        baselineSnapshotId = snapshotId
        baselineScreenId = screen.screenId
        baselineNodes = Dictionary(result.nodes.map { ($0.id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        return true
    }

    private enum MarkerContent {
        /// Counters for the completed view hierarchy traversal.
        case walked(wireframe: Int, blocked: Int)

        case neverRecorded

        /// Traversal failed before any counters could be collected.
        case unavailable(MobileEvent.CaptureUnavailableReason)
    }

    private func emitSnapshotMarkerLocked(snapshotId: String,
                                          reason: MobileEvent.SnapshotReason,
                                          captureMode: MobileEvent.CaptureMode,
                                          evidence: CapturePrivacyEvidence,
                                          content: MarkerContent) {
        var ev = baseLocked(.screenSnapshot, evidence: evidence)
        ev.snapshotId = snapshotId

        ev.snapshotReason = reason

        ev.captureMode = captureMode
        switch content {
        case .walked(let wireframe, let blocked):
            ev.wireframeNodeCount = wireframe
            ev.blockedNodeCount = blocked
        case .neverRecorded:
            break
        case .unavailable(let why):
            ev.captureUnavailableReason = why
        }

        emitLocked(ev)
    }

    @discardableResult
    public func captureMutation(classified: [CanonicalHierarchy.Classified],
                                screen: MobileEvent.ScreenIdentity,
                                degraded: Bool = false,
                                classDefaults: [String: Treatment] = [:]) -> MutationOutcome {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return .refused }

        guard config.captureMode != .metadataOnly else { return .refused }
        guard screen.isWellFormed else { return .refused }

        guard !neverRecordScreens.contains(screen.screenId) else { return .refused }

        guard !degraded else { return .walkTruncated }
        guard let baseId = baselineSnapshotId, let baseScreen = baselineScreenId else {
            return .noBaseline
        }

        guard baseScreen == screen.screenId else { return .screenChanged }

        let result = CanonicalHierarchy.resolve(classified, classDefaults: classDefaults)

        if result.nodes.isEmpty { return .captureEmpty }

        var added: [WireNode] = []
        var updated: [WireNode] = []
        var scrolled: [MobileEvent.ScrollPosition] = []
        var seen = Set<Int>()
        for n in result.nodes {
            seen.insert(n.id)
            guard let old = baselineNodes[n.id] else { added.append(n); continue }

            let scrollChanged = (old.scroll != n.scroll)
            if scrollChanged, let s = n.scroll {
                scrolled.append(MobileEvent.ScrollPosition(nodeId: n.id, scroll: s,
                                                           visibleHeight: n.bounds.height))
            }
            let nonScrollChanged = (old.replacingScroll(with: n.scroll) != n)

            if nonScrollChanged || (scrollChanged && n.scroll == nil) {
                updated.append(n)
            }
        }
        let removed = baselineNodes.keys.filter { !seen.contains($0) }.sorted()

        if added.isEmpty && updated.isEmpty && removed.isEmpty && scrolled.isEmpty {
            return .noChange
        }

        let cap = 20_000
        let scrollCap = 2_000
        guard added.count <= cap, updated.count <= cap, removed.count <= cap,
              scrolled.count <= scrollCap else {
            return .tooLarge
        }

        var ev = baseLocked(.viewMutation,
                            evidence: .forMutation(added: added, updated: updated))

        ev.snapshotId = baseId
        ev.mutationId = Identity.newULID(wallMillis: clock.wallMillis())

        if !added.isEmpty { ev.added = added }
        if !updated.isEmpty { ev.updated = updated }
        if !removed.isEmpty { ev.removed = removed }
        if !scrolled.isEmpty { ev.scrolled = scrolled }
        emitLocked(ev)

        baselineNodes = Dictionary(result.nodes.map { ($0.id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        return .emitted
    }

    public enum MutationOutcome: String, Equatable {
        case emitted
        case noChange = "no_change"

        case captureEmpty = "capture_empty"
        case noBaseline = "no_baseline"
        case screenChanged = "screen_changed"
        case tooLarge = "too_large"

        case walkTruncated = "walk_truncated"
        case refused
    }

    public enum FrameOutcome: Equatable {
        case emitted(String)
        case refused(String)
    }

    func captureVisualFrame(_ facts: VisualFrameFacts,
                            screen: MobileEvent.ScreenIdentity?,
                            capturedAt: (wallMillis: Int64, monotonicNanos: Int64)?,
                            jpeg: Data?, owner: UInt64? = nil) -> FrameOutcome {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return .refused("no_session") }
        if let owner, owner != ownerGeneration { return .refused("session_owner_changed") }

        guard config.captureMode == .semanticWithFrames else {
            return .refused("capture_mode_disallows_frames")
        }

        if let s = screen, !s.isWellFormed {
            return .refused("screen_identity_invalid")
        }
        let target = screen ?? currentScreen
        if let s = target, neverRecordScreens.contains(s.screenId) {
            return .refused("screen_never_record")
        }

        guard facts.privacyState == FrameBudgets.privacyState else {
            return .refused("privacy_state_not_producible")
        }
        guard let reason = MobileEvent.FrameCaptureReason(rawValue: facts.captureReason),
              let scope = MobileEvent.FrameScope(rawValue: facts.scope),
              let format = MobileEvent.FrameFormat(rawValue: facts.format),
              let state = MobileEvent.FramePrivacyState(rawValue: facts.privacyState) else {
            return .refused("frame_vocabulary_invalid")
        }

        let verdict = FrameEncoding.validate(width: facts.width, height: facts.height,
                                             declaredByteSize: facts.byteSize,
                                             actualByteSize: facts.byteSize,
                                             declaredFormat: facts.format,
                                             sniffedFormat: facts.format)
        guard verdict.ok else { return .refused(verdict.code ?? "frame_invalid") }

        guard facts.downscale.isFinite,
              facts.downscale >= FrameProtocolCaps.minDownscale,
              facts.downscale <= FrameProtocolCaps.maxDownscale,
              facts.quality >= FrameProtocolCaps.minQuality,
              facts.quality <= FrameProtocolCaps.maxQuality else {
            return .refused("frame_compression_invalid")
        }
        guard facts.contentHash.count == 64,
              facts.contentHash.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            return .refused("content_hash_invalid")
        }
        guard !facts.visualFrameId.isEmpty, facts.visualFrameId.count <= 64 else {
            return .refused("visual_frame_id_invalid")
        }

        var captureMono: Int64?
        var captureWall: Int64?
        if let at = capturedAt, at.monotonicNanos > 0, at.wallMillis > 0,
           at.monotonicNanos <= clock.monotonicNanos() {
            captureMono = at.monotonicNanos
            captureWall = at.wallMillis
        }
        var ev = baseLocked(.visualFrame, mono: captureMono, wall: captureWall,
                            evidence: .nonHierarchy(screenNeverRecord: false))
        ev.screen = target
        ev.visualFrameId = facts.visualFrameId
        ev.contentHash = facts.contentHash
        ev.frameCaptureReason = reason
        ev.frameScope = scope
        ev.frameWidth = facts.width
        ev.frameHeight = facts.height
        ev.frameByteSize = facts.byteSize
        ev.frameFormat = format
        ev.privacyState = state
        ev.compression = MobileEvent.FrameCompression(quality: facts.quality,
                                                      lossless: false,
                                                      downscale: facts.downscale)
        var draft: PictureStore.Draft?
        if let jpeg {
            if let store = governance?.pictures {
                draft = store.prepare(jpeg, facts: facts, projectId: ev.projectId, sessionId: ev.sessionId,
                                      sequence: Int64(ev.sequence), screenId: target?.screenId)
            } else { ungovernedPictures += 1 }
        }
        let receipt = emitLocked(ev)
        if let draft, let store = governance?.pictures {
            if receipt == .notWritten { store.discard(draft) } else { store.commit(draft) }
        }
        return .emitted(facts.visualFrameId)
    }

    /// Pictures taken while the sink had no durable queue. They are not kept or sent.
    public var picturesWithoutQueue: Int {
        readingGuardedState { ungovernedPictures }
    }

    @discardableResult
    public func captureVisualFrame(_ facts: VisualFrameFacts,
                                   screen: MobileEvent.ScreenIdentity? = nil,
                                   capturedAt: (wallMillis: Int64, monotonicNanos: Int64)? = nil)
    -> FrameOutcome {
        captureVisualFrame(facts, screen: screen, capturedAt: capturedAt, jpeg: nil)
    }

    struct WindowPosition: Equatable {
        var x: Double?
        var y: Double?
        var viewport: InteractionBounds.Viewport?

        var isUsable: Bool {
            InteractionBounds.validate(x: x, y: y, viewport: viewport).valid
        }
    }

    public struct HostReportedTap: Equatable {
        public var x: Double?
        public var y: Double?

        public var viewport: InteractionBounds.Viewport?

        var windowPosition: WindowPosition?
        public var pointerCount: Int
        public var targetClass: InteractionPolicy.TargetClass
        public var positionTreatment: InteractionPolicy.PositionTreatment
        public var fromContentWindow: Bool
        public var textEntryActive: Bool
        public var targetRole: String?
        public var targetTestTag: String?

        public var onRedactedTarget: Bool

        public init(x: Double? = nil, y: Double? = nil,
                    viewport: InteractionBounds.Viewport? = nil,
                    pointerCount: Int = 1,
                    targetClass: InteractionPolicy.TargetClass = .unknown,
                    positionTreatment: InteractionPolicy.PositionTreatment = .redacted,
                    fromContentWindow: Bool = false,
                    textEntryActive: Bool = false,
                    targetRole: String? = nil,
                    targetTestTag: String? = nil,
                    onRedactedTarget: Bool = true) {
            self.x = x; self.y = y; self.viewport = viewport
            self.pointerCount = pointerCount
            self.targetClass = targetClass
            self.positionTreatment = positionTreatment
            self.fromContentWindow = fromContentWindow
            self.textEntryActive = textEntryActive
            self.targetRole = targetRole
            self.targetTestTag = targetTestTag
            self.onRedactedTarget = onRedactedTarget
        }
    }

    public enum InteractionOutcome: Equatable {
        case emitted(String, String)
        case refused(String)
    }

    @discardableResult
    public func recordTap(_ tap: HostReportedTap,
                          screen: MobileEvent.ScreenIdentity? = nil) -> InteractionOutcome {
        recordTap(tap, screen: screen, reportedAt: nil)
    }

    func recordTap(_ tap: HostReportedTap, screen: MobileEvent.ScreenIdentity?,
                   reportedAt: (wallMillis: Int64, monotonicNanos: Int64)?) -> InteractionOutcome {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return .refused("no_session") }

        guard config.interactionCapture else {
            return .refused("host_interactions_not_enabled")
        }

        if let s = screen, !s.isWellFormed {
            return .refused("screen_identity_invalid")
        }
        let target = screen ?? currentScreen
        guard let target, !target.screenId.isEmpty else { return .refused("no_route") }
        var tapMono: Int64?
        var tapWall: Int64?
        if let at = reportedAt, at.monotonicNanos > 0, at.wallMillis > 0,
           at.monotonicNanos <= clock.monotonicNanos() {
            tapMono = at.monotonicNanos
            tapWall = at.wallMillis
        }
        let withdrawnSince = tapMono.map {
            startedUnderWithdrawnDeclarationLocked(target.screenId, startedMono: $0)
        } ?? false

        let inView = InteractionBounds.validate(x: tap.x, y: tap.y, viewport: tap.viewport)
        let unplaceable = inView.valid && tap.windowPosition?.isUsable == false
        let decision = InteractionPolicy.decide(InteractionPolicy.Context(
            fromContentWindow: tap.fromContentWindow,
            screenNeverRecord: neverRecordScreens.contains(target.screenId) || withdrawnSince,
            textEntryActive: tap.textEntryActive,
            targetClass: tap.targetClass,
            isTap: true,
            pointerCount: tap.pointerCount,
            positionTreatment: unplaceable && tap.positionTreatment == .allowed
                ? .redacted : tap.positionTreatment,

            isSwipe: false))
        if decision.outcome == .suppress {
            return .refused(decision.reason ?? "suppressed")
        }

        if let tapMono, tapMono <= identityReplacedMono {
            return .refused("session_owner_changed")
        }

        var x: Double? = nil
        var y: Double? = nil
        if decision.includeCoordinates {
            guard inView.valid else { return .refused(inView.reason ?? "coordinate_invalid") }
            if let window = tap.windowPosition {
                x = window.x; y = window.y
            } else {
                x = tap.x; y = tap.y
            }
        }
        let previousMono = lastEmittedMono
        var ev = baseLocked(.interaction, mono: tapMono, wall: tapWall)
        ev.screen = target
        ev.interactionKind = .tap
        ev.interactionPhase = .instant

        let gesture = "g_" + ev.eventId
        ev.gestureId = gesture
        ev.onRedactedTarget = tap.onRedactedTarget

        if decision.outcome == .emitPositional {
            ev.interactionX = x
            ev.interactionY = y
            ev.pointerCount = tap.pointerCount

            ev.targetRole = TraceScoutConfig.truncated(tap.targetRole, 32)
            ev.targetTestTag = TraceScoutConfig.truncated(tap.targetTestTag, 128)
        }
        guard emitReplayLocked(ev, family: .interaction, previousMono: previousMono) else {
            return .refused("interaction_unavailable")
        }
        return .emitted(ev.eventId, gesture)
    }

    public struct HostReportedNetworkRequest: Equatable {
        public var startedWallTime: Int64

        public var startedMonotonicNanos: Int64
        public var durationMs: Int
        public var method: NetworkPolicy.Method

        public var completion: NetworkPolicy.Completion
        public var sourceLayer: NetworkPolicy.SourceLayer

        public var networkRequestId: String?

        public var requestBytes: Int?
        public var responseBytes: Int?
        public var protocolHint: NetworkPolicy.ProtocolHint?

        public init(startedWallTime: Int64,
                    startedMonotonicNanos: Int64,
                    durationMs: Int,
                    method: NetworkPolicy.Method,
                    completion: NetworkPolicy.Completion,
                    sourceLayer: NetworkPolicy.SourceLayer = .urlsession,
                    networkRequestId: String? = nil,
                    requestBytes: Int? = nil,
                    responseBytes: Int? = nil,
                    protocolHint: NetworkPolicy.ProtocolHint? = nil) {
            self.startedWallTime = startedWallTime
            self.startedMonotonicNanos = startedMonotonicNanos
            self.durationMs = durationMs
            self.method = method
            self.completion = completion
            self.sourceLayer = sourceLayer
            self.networkRequestId = networkRequestId
            self.requestBytes = requestBytes
            self.responseBytes = responseBytes
            self.protocolHint = protocolHint
        }
    }

    public enum NetworkOutcome: Equatable {
        case emitted(String, String)
        case refused(String)
    }

    @discardableResult
    public func recordNetworkRequest(url: String?,
                                     _ req: HostReportedNetworkRequest,
                                     screen: MobileEvent.ScreenIdentity? = nil) -> NetworkOutcome {
        let reportedNanos = clock.monotonicNanos()
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return .refused("no_session") }

        guard config.networkCapture else {
            return .refused("host_network_not_enabled")
        }
        if let s = screen, !s.isWellFormed {
            return .refused("screen_identity_invalid")
        }

        guard req.startedWallTime > 0 else { return .refused("started_wall_time_invalid") }

        guard req.startedMonotonicNanos >= 0,
              req.startedMonotonicNanos <= reportedNanos else {
            return .refused("started_monotonic_nanos_invalid")
        }

        guard req.startedMonotonicNanos >= sessionStartedMono else {
            return .refused("started_before_session")
        }
        guard req.durationMs >= 0, req.durationMs <= NetworkPolicy.durationMsMax else {
            return .refused("duration_out_of_range")
        }
        if let b = req.requestBytes, b < 0 { return .refused("request_bytes_negative") }
        if let b = req.responseBytes, b < 0 { return .refused("response_bytes_negative") }

        guard let classified = NetworkPolicy.classify(req.completion) else {
            return .refused("status_out_of_range")
        }

        var suppliedId: String? = nil
        if let raw = req.networkRequestId {
            guard let ok = MobileEvent.ScreenIdentity.identifier(
                    raw, max: NetworkPolicy.idMax, mustStartWithLetter: false) else {
                return .refused("network_request_id_invalid")
            }
            suppliedId = ok
        }

        let normalized = UrlNormalizer.normalize(url)
        guard let host = normalized.host else { return .refused("url_not_representable") }
        guard host.count <= NetworkPolicy.hostMax else { return .refused("host_too_long") }

        let elapsedNanos = max(0, reportedNanos &- req.startedMonotonicNanos)
        let elapsedMs = elapsedNanos / 1_000_000 + (elapsedNanos % 1_000_000 == 0 ? 0 : 1)
        if Int64(req.durationMs) > elapsedMs + Int64(NetworkPolicy.nativeIntervalSlackMs) {
            return .refused(NetworkPolicy.durationExceedsNativeInterval)
        }

        let previousMono = lastEmittedMono
        var ev = baseLocked(.networkRequest,
                            mono: req.startedMonotonicNanos,
                            wall: req.startedWallTime)
        let id = suppliedId ?? ("nrq_" + ev.eventId)
        ev.networkRequestId = id
        ev.requestStartedWallTime = req.startedWallTime
        ev.requestStartedMonotonicNanos =
            WireFormat.monotonicToWire(req.startedMonotonicNanos)
        ev.networkDurationMs = req.durationMs
        ev.networkMethod = req.method
        ev.networkScheme = normalized.scheme.flatMap(NetworkPolicy.Scheme.init(rawValue:))
        ev.networkHost = host

        ev.routeTemplate = normalized.routeTemplate
        ev.networkStatus = classified.status
        ev.networkOutcome = classified.outcome
        ev.networkErrorClass = classified.errorClass
        ev.requestBytes = req.requestBytes
        ev.responseBytes = req.responseBytes
        ev.networkSourceLayer = req.sourceLayer
        ev.protocolHint = req.protocolHint

        attributeScreenLocked(&ev, screen, startedMono: req.startedMonotonicNanos)
        guard emitReplayLocked(ev, family: .network, previousMono: previousMono) else {
            return .refused("network_unavailable")
        }
        return .emitted(ev.eventId, id)
    }

    private func startedUnderWithdrawnDeclarationLocked(
        _ screenId: String, startedMono: Int64) -> Bool {
        guard let clearedAt = neverRecordClearedMono[screenId] else { return false }
        return startedMono <= clearedAt
    }

    public struct HostReportedStackFrame: Equatable {
        /// Binary image. Bounded to 200 code points by `IncidentFrame`'s init.
        public var module: String?

        /// Symbol name, limited to 400 code points.
        public var symbol: String?

        public var imageOffset: UInt64?

        public var imageDsymUUID: String?
        public init(module: String? = nil, symbol: String? = nil,
                    imageOffset: UInt64? = nil, imageDsymUUID: String? = nil) {
            self.module = module
            self.symbol = symbol
            self.imageOffset = imageOffset
            self.imageDsymUUID = imageDsymUUID
        }
    }

    public struct HostReportedException: Equatable {
        public enum ObservedSeam: String, Equatable {
            case nsexception
        }
        public var seam: ObservedSeam?

        public var type: String?

        public var frames: [HostReportedStackFrame]

        /// Host-minted idempotency id, or `nil` to derive one from the event id.
        public var errorId: String?

        public init(seam: ObservedSeam? = nil,
                    type: String? = nil,
                    frames: [HostReportedStackFrame] = [],
                    errorId: String? = nil) {
            self.seam = seam
            self.type = type
            self.frames = frames
            self.errorId = errorId
        }

        public init(catching error: Error,
                    frames: [HostReportedStackFrame] = [],
                    errorId: String? = nil) {
            self.seam = nil

            let reflected = String(reflecting: Swift.type(of: error))
            let qualifiedSurvives = MobileEvent.ScreenIdentity.identifier(
                reflected, max: IncidentPolicy.maxType, mustStartWithLetter: true) != nil
            self.type = qualifiedSurvives
                ? reflected
                : String(describing: Swift.type(of: error))
            self.frames = frames
            self.errorId = errorId
        }
    }

    public struct HostReportedHang: Equatable {
        public var blockedMs: Double

        public var thresholdMs: Double
        public var frames: [HostReportedStackFrame]
        public var errorId: String?

        public init(blockedMs: Double,
                    thresholdMs: Double,
                    frames: [HostReportedStackFrame] = [],
                    errorId: String? = nil) {
            self.blockedMs = blockedMs
            self.thresholdMs = thresholdMs
            self.frames = frames
            self.errorId = errorId
        }
    }

    public enum IncidentOutcome: Equatable {
        case emitted(String, String, Int)
        case refused(String)
    }

    @discardableResult
    public func recordHandledException(_ ex: HostReportedException,
                                       screen: MobileEvent.ScreenIdentity? = nil) -> IncidentOutcome {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return .refused("no_session") }

        guard config.incidentCapture else {
            return .refused("host_incident_not_enabled")
        }
        if let s = screen, !s.isWellFormed {
            return .refused("screen_identity_invalid")
        }
        guard let supplied = validatedErrorIdLocked(ex.errorId) else {
            return .refused("error_id_invalid")
        }

        var ev = baseLocked(.crash)
        let id = supplied ?? ("err_" + ev.eventId)
        ev.errorId = id

        ev.crashClass = IncidentPolicy.iosCrashClass(ex.seam?.rawValue)
        ev.crashFatal = false
        ev.deliveredOnNextLaunch = false

        if let raw = ex.type,
           let shaped = MobileEvent.ScreenIdentity.identifier(
               raw, max: IncidentPolicy.maxType, mustStartWithLetter: true) {
            ev.crashType = IncidentPolicy.boundType(shaped)
        } else {
            ev.crashType = nil
        }

        ev.incidentIsMainThread = Thread.isMainThread

        ev.incidentThreadName = nil
        let plan = applyFramesLocked(ex.frames, to: &ev, resolvable: true)
        attributeScreenLocked(&ev, screen)
        ev.buildIdentity = incidentBuildIdentity
        emitLocked(ev)
        return .emitted(ev.eventId, id, plan.dropped)
    }

    public struct HostUncaughtException: Equatable {
        public var name: String?

        public var callStackSymbols: [String]
        public init(name: String?, callStackSymbols: [String] = []) {
            self.name = name
            self.callStackSymbols = callStackSymbols
        }

    }

    @discardableResult
    public func recordUncaughtException(_ ex: HostUncaughtException) -> IncidentOutcome {
        let (entryScreen, entryProtected, entryOwner): (MobileEvent.ScreenIdentity?, Bool, UInt64) = {
            callTimeScreenLock.lock(); defer { callTimeScreenLock.unlock() }
            let s = callTimeScreen
            return (s, s.map { callTimeNeverRecord.contains($0.screenId) } ?? false,
                    callTimeOwnerGeneration)
        }()
        uncaughtAfterCallTimeReadForTesting?()
        if lock.isHeldByCurrentThread { return .refused("recorder_busy_on_this_thread") }
        guard lock.lock(before: Date(timeIntervalSinceNow: 1)) else {
            return .refused("recorder_busy")
        }
        defer { lock.unlock() }
        guard sessionId != nil else { return .refused("no_session") }
        guard config.incidentCapture else {
            return .refused("host_incident_not_enabled")
        }
        guard config.fatalCrashCapture else {
            return .refused("host_fatal_crash_not_enabled")
        }
        if ownerGeneration != entryOwner { return .refused("session_owner_changed") }
        var ev = baseLocked(.crash)
        let id = "err_" + ev.eventId
        ev.errorId = id
        ev.crashClass = IncidentPolicy.iosCrashClass("nsexception")
        ev.crashFatal = true
        ev.deliveredOnNextLaunch = true

        if let raw = ex.name,
           !IncidentPolicy.hasDigits(raw, atLeast: 6),
           let shaped = MobileEvent.ScreenIdentity.identifier(
               raw, max: IncidentPolicy.maxType, mustStartWithLetter: true) {
            ev.crashType = IncidentPolicy.boundType(shaped)
        } else {
            ev.crashType = nil
        }
        ev.incidentIsMainThread = Thread.isMainThread
        ev.incidentThreadName = nil

        let frames = ex.callStackSymbols.lazy.map { line -> HostReportedStackFrame in
            let f = IncidentPolicy.callStackFrame(line)
            return HostReportedStackFrame(module: f.module, symbol: f.symbol)
        }

        let plan = applyFramesLocked(frames, to: &ev, resolvable: false)

        attributeScreenLocked(&ev, entryProtected ? nil : entryScreen, inheritCurrent: false)
        ev.buildIdentity = incidentBuildIdentity
        switch emitLocked(ev) {
        case .notWritten: return .refused("not_written")
        case .stored, .unknown: return .emitted(ev.eventId, id, plan.dropped)
        }
    }

    @discardableResult
    public func recordHang(_ hang: HostReportedHang,
                           screen: MobileEvent.ScreenIdentity? = nil) -> IncidentOutcome {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return .refused("no_session") }
        guard config.incidentCapture else {
            return .refused("host_incident_not_enabled")
        }
        if let s = screen, !s.isWellFormed {
            return .refused("screen_identity_invalid")
        }

        guard IncidentPolicy.hangIsEmittable(blockedMs: hang.blockedMs,
                                             thresholdMs: hang.thresholdMs) else {
            return .refused("hang_not_emittable")
        }
        guard let supplied = validatedErrorIdLocked(hang.errorId) else {
            return .refused("error_id_invalid")
        }

        var ev = baseLocked(.hang)
        let id = supplied ?? ("err_" + ev.eventId)
        ev.errorId = id
        ev.hangKind = IncidentPolicy.hangKindFor(ProtocolConstants.platform)
        ev.blockedMs = hang.blockedMs
        ev.hangThresholdMs = hang.thresholdMs
        ev.hangRecovered = true
        ev.deliveredOnNextLaunch = false

        let plan = applyFramesLocked(hang.frames, to: &ev, resolvable: false)
        attributeScreenLocked(&ev, screen)
        ev.buildIdentity = incidentBuildIdentity
        emitLocked(ev)
        return .emitted(ev.eventId, id, plan.dropped)
    }

    public enum AppEventOutcome: Equatable {
        case emitted(String)
        case refused(String)
    }

    private var cordovaCustomEvents: Bool?

    func cordovaCustomEventSwitch(session: String, set: Bool?) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard sessionId == session else { return nil }
        if let set { cordovaCustomEvents = set }
        return cordovaCustomEvents ?? config.appEventCapture
    }

    private func appEventGateLocked(_ screen: MobileEvent.ScreenIdentity?,
                                    inheritCurrent: Bool = true,
                                    enabled: Bool? = nil) -> String? {
        guard sessionId != nil else { return "no_session" }
        guard enabled ?? config.appEventCapture else { return "host_app_events_not_enabled" }
        let now = clock.monotonicNanos()
        if appState == .background, let left = backgroundedAtMono,
           now - left >= config.inactivityTimeoutNanos {
            return "session_idle"
        }
        if let s = screen, !s.isWellFormed { return "screen_identity_invalid" }

        if [screen, currentScreen].contains(where: { $0.map { neverRecordScreens.contains($0.screenId) } ?? false }) {
            return "screen_never_record"
        }
        if let target = screen ?? (inheritCurrent ? currentScreen : nil), !target.screenId.isEmpty,
           let r = AppEventPolicy.screenRefusal(target) {
            return r.description
        }
        return nil
    }

    @discardableResult
    public func recordLog(_ level: AppEventPolicy.LogLevel,
                          _ message: String,
                          attributes: [String: AppEventPolicy.AttributeValue]? = nil,
                          screen: MobileEvent.ScreenIdentity? = nil) -> AppEventOutcome {
        let policy = AppEventPolicy.refusal(level: level, message: message, attributes: attributes)
        lock.lock(); defer { lock.unlock() }
        if let why = appEventGateLocked(screen) { return .refused(why) }
        if let r = policy { return .refused(r.description) }
        var ev = baseLocked(.log)
        ev.logLevel = level
        ev.appMessage = message
        ev.appAttributes = attributes
        attributeScreenLocked(&ev, screen)
        emitLocked(ev)
        return .emitted(ev.eventId)
    }

    @_spi(Cordova) public enum CordovaAppEvent: Equatable {
        case log(AppEventPolicy.LogLevel, String)
        case handledError(type: String, message: String?, severity: AppEventPolicy.Severity?)
    }

    func recordCordovaAppEvent(_ event: CordovaAppEvent,
                               attributes: [String: AppEventPolicy.AttributeValue]?,
                               screen: MobileEvent.ScreenIdentity?,
                               callTime: CustomEventCallTime, cordovaSession: String,
                               enabled: Bool, arrival: CordovaArrival? = nil) -> AppEventOutcome {
        let policy: AppEventPolicy.Refusal?
        switch event {
        case .log(let level, let message):
            policy = AppEventPolicy.refusal(level: level, message: message, attributes: attributes)
        case .handledError(let type, let message, let severity):
            policy = AppEventPolicy.refusal(type: type, message: message, severity: severity,
                                            frames: nil, attributes: attributes)
        }
        lock.lock(); defer { lock.unlock() }
        let target = screen ?? callTime.screen
        if sessionId != cordovaSession { return .refused(sessionId == nil ? "no_session" : "session_owner_changed") }
        if let why = appEventGateLocked(target, inheritCurrent: false, enabled: enabled) { return .refused(why) }
        if ownerGeneration != callTime.owner { return .refused("session_owner_changed") }
        if callTime.isProtected { return .refused("screen_never_record") }
        if let arrival, let why = arrivalRefusalLocked(arrival, [target, currentScreen]) { return .refused(why) }
        if let r = policy { return .refused(r.description) }
        var ev: MobileEvent
        switch event {
        case .log(let level, let message):
            ev = baseLocked(.log)
            ev.logLevel = level
            ev.appMessage = message
        case .handledError(let type, let message, let severity):
            ev = baseLocked(.handledError)
            ev.handledErrorType = type
            ev.appMessage = message
            ev.handledSeverity = severity
        }
        ev.appAttributes = attributes
        attributeScreenLocked(&ev, target, inheritCurrent: false)

        switch emitLocked(ev) {
        case .notWritten: return .refused("not_written")
        case .stored, .unknown: return .emitted(ev.eventId)
        }
    }

    @discardableResult
    public func recordHandledError(type: String,
                                   message: String? = nil,
                                   severity: AppEventPolicy.Severity? = nil,
                                   frames: [AppEventPolicy.Frame]? = nil,
                                   attributes: [String: AppEventPolicy.AttributeValue]? = nil,
                                   screen: MobileEvent.ScreenIdentity? = nil) -> AppEventOutcome {
        let policy = AppEventPolicy.refusal(type: type, message: message, severity: severity,
                                            frames: frames, attributes: attributes)
        lock.lock(); defer { lock.unlock() }
        if let why = appEventGateLocked(screen) { return .refused(why) }
        if let r = policy { return .refused(r.description) }
        var ev = baseLocked(.handledError)
        ev.handledErrorType = type
        ev.appMessage = message
        ev.handledSeverity = severity
        ev.handledFrames = frames
        ev.appAttributes = attributes
        attributeScreenLocked(&ev, screen)
        emitLocked(ev)
        return .emitted(ev.eventId)
    }

    var customEventAfterCallTimeReadForTesting: (() -> Void)?

    var uncaughtAfterCallTimeReadForTesting: (() -> Void)?

    @discardableResult
    public func recordCustomEvent(_ name: String,
                                  attributes: [String: AppEventPolicy.AttributeValue]? = nil,
                                  screen: MobileEvent.ScreenIdentity? = nil) -> AppEventOutcome {
        recordCustomEvent(name, attributes: attributes, screen: screen,
                          callTime: customEventCallTime(screen))
    }

    struct CustomEventCallTime {
        let screen: MobileEvent.ScreenIdentity?
        let isProtected: Bool
        let owner: UInt64
    }

    func customEventCallTime(_ screen: MobileEvent.ScreenIdentity?) -> CustomEventCallTime {
        let snapshot: CustomEventCallTime = {
            callTimeScreenLock.lock(); defer { callTimeScreenLock.unlock() }
            let nr = callTimeNeverRecord
            return CustomEventCallTime(
                screen: callTimeScreen,
                isProtected: [screen, callTimeScreen].contains { s in
                    s.map { nr.contains($0.screenId) } ?? false },
                owner: callTimeOwnerGeneration)
        }()
        customEventAfterCallTimeReadForTesting?()
        return snapshot
    }

    @_spi(Cordova) public struct CordovaArrival {
        public let wallMillis: Int64
        public let monotonicNanos: Int64

        /// The screen is excluded from recording.
        public var onProtectedScreen: Bool

        public var screenId: String?

        public init(wallMillis: Int64, monotonicNanos: Int64, onProtectedScreen: Bool, screenId: String?) {
            self.screenId = screenId
            self.wallMillis = wallMillis; self.monotonicNanos = monotonicNanos
            self.onProtectedScreen = onProtectedScreen
        }
    }

    func cordovaArrival() -> CordovaArrival {
        let at = clockReading
        callTimeScreenLock.lock(); defer { callTimeScreenLock.unlock() }
        return CordovaArrival(
            wallMillis: at.wallMillis, monotonicNanos: at.monotonicNanos,
            onProtectedScreen: callTimeScreen.map { callTimeNeverRecord.contains($0.screenId) } ?? false,
            screenId: callTimeScreen?.screenId)
    }

    private func arrivalRefusalLocked(_ a: CordovaArrival, _ screens: [MobileEvent.ScreenIdentity?]) -> String? {
        if a.monotonicNanos <= identityReplacedMono { return "session_owner_changed" }
        if a.onProtectedScreen || (screens.map { $0?.screenId } + [a.screenId]).contains(where: {
            $0.map { startedUnderWithdrawnDeclarationLocked($0, startedMono: a.monotonicNanos) } ?? false
        }) { return "screen_never_record" }
        return nil
    }

    func recordCustomEvent(_ name: String,
                           attributes: [String: AppEventPolicy.AttributeValue]?,
                           screen: MobileEvent.ScreenIdentity?,
                           callTime: CustomEventCallTime, cordovaSession: String? = nil,
                           arrival: CordovaArrival? = nil) -> AppEventOutcome {
        let (entryScreen, entryProtected, entryOwner) =
            (callTime.screen, callTime.isProtected, callTime.owner)

        let policy = AppEventPolicy.refusal(name: name, attributes: attributes)
        lock.lock(); defer { lock.unlock() }
        let target = screen ?? entryScreen

        if let cordovaSession, sessionId != cordovaSession { return .refused("session_owner_changed") }
        let enabled = cordovaSession == nil
            ? config.appEventCapture && cordovaCustomEvents != false
            : cordovaCustomEvents ?? config.appEventCapture
        if let why = appEventGateLocked(target, inheritCurrent: false, enabled: enabled) { return .refused(why) }
        if ownerGeneration != entryOwner { return .refused("session_owner_changed") }
        if entryProtected { return .refused("screen_never_record") }
        if let arrival, let why = arrivalRefusalLocked(arrival, [target, currentScreen]) { return .refused(why) }
        if let r = policy { return .refused(r.description) }

        var ev = baseLocked(.customEvent)
        ev.customEventName = name
        ev.appAttributes = attributes
        attributeScreenLocked(&ev, target, inheritCurrent: false)
        emitLocked(ev)
        return .emitted(ev.eventId)
    }

    public enum PerformanceOutcome: Equatable {
        case emitted(String)
        case refused(String)
    }

    @discardableResult
    public func recordPerformance(_ metric: PerformancePolicy.Metric,
                                  value: Double,
                                  windowMs: Int64? = nil,
                                  screen: MobileEvent.ScreenIdentity? = nil) -> PerformanceOutcome {
        recordPerformance(metric, value: value, windowMs: windowMs, screen: screen,
                          calledMono: clock.monotonicNanos())
    }

    func recordPerformance(_ metric: PerformancePolicy.Metric,
                           value: Double,
                           windowMs: Int64?,
                           screen: MobileEvent.ScreenIdentity?,
                           calledMono: Int64,
                           cordovaSession: String? = nil) -> PerformanceOutcome {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { return .refused("no_session") }

        if let cordovaSession, sessionId != cordovaSession { return .refused("session_owner_changed") }
        guard config.performanceCapture else {
            return .refused("host_performance_not_enabled")
        }
        let now = clock.monotonicNanos()
        if appState == .background, let left = backgroundedAtMono,
           now - left >= config.inactivityTimeoutNanos {
            return .refused("session_idle")
        }
        if let s = screen, !s.isWellFormed {
            return .refused("screen_identity_invalid")
        }
        if let why = PerformancePolicy.refusal(for: metric, value: value) {
            return .refused(why)
        }

        var windowStart = calledMono
        if let w = windowMs {
            guard w >= 0, w <= PerformancePolicy.windowMsMax else {
                return .refused("window_invalid")
            }
            let (span, overflow) = w.multipliedReportingOverflow(by: 1_000_000)
            guard !overflow else { return .refused("window_before_session") }
            windowStart = calledMono - span
        }

        guard windowStart >= sessionStartedMono else {
            return .refused("window_before_session")
        }

        guard windowStart >= identityReplacedMono else {
            return .refused("window_before_identity_change")
        }

        var ev = baseLocked(.performance)
        ev.perfMetric = metric.rawValue
        ev.perfValue = value
        ev.perfUnit = metric.rule.unit.rawValue
        ev.perfWindowMs = windowMs

        attributeScreenLocked(&ev, screen, startedMono: Int64.min)
        ev.perfScreenId = ev.screen?.screenId
        emitLocked(ev)
        return .emitted(ev.eventId)
    }

    private func validatedErrorIdLocked(_ raw: String?) -> String?? {
        guard let raw else { return .some(nil) }
        guard let ok = MobileEvent.ScreenIdentity.identifier(
                raw, max: IncidentPolicy.maxErrorId, mustStartWithLetter: false) else {
            return nil
        }
        return .some(ok)
    }

    private func applyFramesLocked<Frames: Collection>(_ frames: Frames,
                                                       to ev: inout MobileEvent,
                                                       resolvable: Bool) -> IncidentPolicy.FramePlan
    where Frames.Element == HostReportedStackFrame {
        let plan = IncidentPolicy.framePlan(captured: frames.count)
        guard plan.emitted > 0 else { return plan }
        let declared = incidentBuildIdentity
        let textSize = incidentImageTextSize
        ev.incidentFrames = frames.prefix(plan.emitted).enumerated().map {
            MobileEvent.IncidentFrame(
                index: $0.offset, module: $0.element.module, symbol: $0.element.symbol,
                artifact: !resolvable ? nil : IncidentPolicy.frameArtifact(offset: $0.element.imageOffset,
                                                       dsymUUID: $0.element.imageDsymUUID,
                                                       declared: declared,
                                                       textVMSize: textSize))
        }
        return plan
    }

    private func attributeScreenLocked(_ ev: inout MobileEvent,
                                       _ screen: MobileEvent.ScreenIdentity?,
                                       startedMono: Int64? = nil,
                                       inheritCurrent: Bool = true) {
        let target = screen ?? (inheritCurrent ? currentScreen : nil)
        if let target, !target.screenId.isEmpty,
           !neverRecordScreens.contains(target.screenId),
           !(startedMono.map {
               startedUnderWithdrawnDeclarationLocked(target.screenId, startedMono: $0)
           } ?? false) {
            ev.screen = target
        } else {
            ev.screen = nil
        }
    }

    public struct HostReportedTouch: Equatable {
        public var phase: InteractionGestureLifecycle.SamplePhase

        public var x: Double
        public var y: Double
        public var viewport: InteractionBounds.Viewport?

        var windowPosition: WindowPosition?
        public var pointerCount: Int
        public var wallMillis: Int64
        public var monotonicNanos: Int64

        public var movedBeyondSlop: Bool
        public var targetClass: InteractionPolicy.TargetClass
        public var positionTreatment: InteractionPolicy.PositionTreatment
        public var fromContentWindow: Bool
        public var textEntryActive: Bool
        public var targetRole: String?
        public var targetTestTag: String?
        public var onRedactedTarget: Bool

        public init(phase: InteractionGestureLifecycle.SamplePhase,
                    x: Double = 0, y: Double = 0,
                    viewport: InteractionBounds.Viewport? = nil,
                    pointerCount: Int = 1,
                    wallMillis: Int64 = 0,
                    monotonicNanos: Int64 = 0,
                    movedBeyondSlop: Bool = false,
                    targetClass: InteractionPolicy.TargetClass = .unknown,
                    positionTreatment: InteractionPolicy.PositionTreatment = .redacted,
                    fromContentWindow: Bool = false,
                    textEntryActive: Bool = false,
                    targetRole: String? = nil,
                    targetTestTag: String? = nil,
                    onRedactedTarget: Bool = true) {
            self.phase = phase
            self.x = x; self.y = y
            self.viewport = viewport
            self.pointerCount = pointerCount
            self.wallMillis = wallMillis
            self.monotonicNanos = monotonicNanos
            self.movedBeyondSlop = movedBeyondSlop
            self.targetClass = targetClass
            self.positionTreatment = positionTreatment
            self.fromContentWindow = fromContentWindow
            self.textEntryActive = textEntryActive
            self.targetRole = targetRole
            self.targetTestTag = targetTestTag
            self.onRedactedTarget = onRedactedTarget
        }
    }

    @discardableResult
    public func recordTouch(_ touch: HostReportedTouch,
                            screen: MobileEvent.ScreenIdentity? = nil) -> [InteractionOutcome] {
        recordTouch(touch, screen: screen, reportedAt: nil)
    }

    func recordTouch(_ touch: HostReportedTouch, screen: MobileEvent.ScreenIdentity?,
                     reportedAt: Int64?) -> [InteractionOutcome] {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil else { gestureLifecycle.reset(); return [.refused("no_session")] }
        guard config.interactionCapture else {
            gestureLifecycle.reset()
            return [.refused("host_interactions_not_enabled")]
        }
        guard permitsReplayLocked(.interaction) else {
            gestureLifecycle.reset()
            return [.refused("interaction_unavailable")]
        }

        if let s = screen, !s.isWellFormed {
            gestureLifecycle.reset()
            return [.refused("screen_identity_invalid")]
        }
        let target = screen ?? currentScreen
        guard let target, !target.screenId.isEmpty else {
            gestureLifecycle.reset()
            return [.refused("no_route")]
        }
        if let at = reportedAt {
            if at <= identityReplacedMono {
                gestureLifecycle.reset()
                return [.refused("session_owner_changed")]
            }
            if startedUnderWithdrawnDeclarationLocked(target.screenId, startedMono: at) {
                gestureLifecycle.reset()
                return [.refused("never_record")]
            }
        }

        let inView = InteractionBounds.validate(
            x: touch.x, y: touch.y, viewport: touch.viewport)
        let offView = inView.reason == InteractionBounds.outOfBounds

        let unplaceable = inView.valid && touch.windowPosition?.isUsable == false
        let effectiveTreatment = offView || unplaceable
            ? InteractionPolicy.PositionTreatment.redacted
            : touch.positionTreatment

        var sent = (x: touch.x, y: touch.y, viewport: touch.viewport)
        if inView.valid || offView, let window = touch.windowPosition,
           let wx = window.x, let wy = window.y, wx.isFinite, wy.isFinite {
            sent = (wx, wy, window.viewport)
        }

        let sample = InteractionGestureLifecycle.Sample(
            phase: touch.phase,
            x: sent.x, y: sent.y,
            pointerCount: touch.pointerCount,
            wallMillis: touch.wallMillis,
            monotonicNanos: touch.monotonicNanos,
            movedBeyondSlop: touch.movedBeyondSlop,
            screenId: target.screenId,
            screenNeverRecord: neverRecordScreens.contains(target.screenId),
            textEntryActive: touch.textEntryActive,
            fromContentWindow: touch.fromContentWindow,
            targetClass: touch.targetClass,

            positionTreatment: effectiveTreatment,
            viewport: sent.viewport,
            targetRole: touch.targetRole,
            targetTestTag: touch.targetTestTag,
            onRedactedTarget: touch.onRedactedTarget)

        var outcomes: [InteractionOutcome] = []
        for persist in gestureLifecycle.observe(sample) {
            let outcome = emitSwipeRowLocked(persist, screen: target)
            outcomes.append(outcome)

            if persist.phase == .begin, case .refused = outcome {
                gestureLifecycle.reset()
                return outcomes
            }
        }
        return outcomes
    }

    public func resetGestureLifecycle() {
        lock.lock(); defer { lock.unlock() }
        gestureLifecycle.reset()
    }

    private func emitSwipeRowLocked(_ persist: InteractionGestureLifecycle.Persist,
                                    screen: MobileEvent.ScreenIdentity) -> InteractionOutcome {
        let s = persist.sample
        let decision = InteractionPolicy.decide(InteractionPolicy.Context(
            fromContentWindow: s.fromContentWindow,
            screenNeverRecord: s.screenNeverRecord,
            textEntryActive: s.textEntryActive,
            targetClass: s.targetClass,
            isTap: false,
            pointerCount: s.pointerCount,
            positionTreatment: s.positionTreatment,
            isSwipe: true))
        if decision.outcome == .suppress {
            return .refused(decision.reason ?? "suppressed")
        }

        var x: Double? = nil
        var y: Double? = nil

        var positional = decision.outcome == .emitPositional
        if decision.includeCoordinates {
            let verdict = InteractionBounds.validate(x: s.x, y: s.y, viewport: s.viewport)
            if !verdict.valid {
                guard verdict.reason == InteractionBounds.outOfBounds else {
                    return .refused(verdict.reason ?? "coordinate_invalid")
                }

                positional = false
            } else {
                x = s.x; y = s.y
            }
        }

        let nowMono = clock.monotonicNanos()
        let hostMono: Int64? = (s.monotonicNanos > 0 && s.monotonicNanos <= nowMono)
            ? s.monotonicNanos : nil
        let previousMono = lastEmittedMono
        var ev = baseLocked(.interaction, mono: hostMono,
                            wall: s.wallMillis > 0 ? s.wallMillis : nil)
        ev.screen = screen
        ev.interactionKind = .swipe
        ev.interactionPhase = persist.phase

        ev.gestureId = persist.gestureId
        ev.onRedactedTarget = s.onRedactedTarget

        if positional {
            ev.interactionX = x
            ev.interactionY = y
            ev.pointerCount = s.pointerCount
            ev.targetRole = TraceScoutConfig.truncated(s.targetRole, 32)
            ev.targetTestTag = TraceScoutConfig.truncated(s.targetTestTag, 128)
        }
        guard emitReplayLocked(ev, family: .interaction, previousMono: previousMono) else {
            return .refused("interaction_unavailable")
        }
        return .emitted(ev.eventId, persist.gestureId)
    }

    private func baseLocked(_ type: MobileEvent.EventType, mono: Int64? = nil, wall: Int64? = nil,
                            evidence: CapturePrivacyEvidence = .nonHierarchy()) -> MobileEvent {
        let w = wall ?? clock.wallMillis()

        let m = max(mono ?? clock.monotonicNanos(), lastEmittedMono)
        lastEmittedMono = m
        var ev = MobileEvent(
            eventId: Identity.newULID(wallMillis: w),
            eventType: type,
            protocolVersion: ProtocolConstants.version,
            platform: ProtocolConstants.platform,
            sdkFamily: ProtocolConstants.sdkFamily,
            sdkVersion: ProtocolConstants.sdkVersion,
            projectId: config.projectId,
            sessionId: sessionId!,
            anonymousId: anonymousId,
            environment: config.environment,
            sequence: sequence,
            timestamp: max(0, w),
            monotonicNanos: WireFormat.monotonicToWire(max(0, m)),
            privacyPosture: config.privacyPosture.withEvidence(evidence),
            appVersion: config.appVersion,
            buildNumber: config.buildNumber,
            release: config.release,
            device: device,
            appState: appState,

            userId: userId)
        ev.screen = currentScreen
        return ev
    }

    @discardableResult
    private func emitLocked(_ ev: MobileEvent) -> SinkReceipt {
        if isRetired { return .notWritten }
        sequence += 1
        eventsInSession += 1
        return deliverLocked(ev)
    }

    private func deliverLocked(_ ev: MobileEvent) -> SinkReceipt {
        if let receiptSink { return receiptSink.acceptWithReceipt(ev) }
        sink.accept(ev)
        return .unknown
    }
}
