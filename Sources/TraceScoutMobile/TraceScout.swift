import Foundation

#if canImport(os)
import os
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Session configuration. Supply a project UUID and choose capture options before starting the session.
public struct TraceScoutConfig: Equatable {
    public let projectId: String
    public let environment: String
    public let privacyPosture: PrivacyPosture
    public let inactivityTimeoutNanos: Int64
    public let appVersion: String?
    public let buildNumber: String?
    public let release: String?

    /// Defaults to metadata only. Use semanticWithFrames for visual capture.
    public let captureMode: MobileEvent.CaptureMode

    /// Enables host-reported interactions. Defaults to false.
    public let interactionCapture: Bool

    /// Allows the host to report completed requests. Defaults to false.
    public let networkCapture: Bool

    /// Enables reporting of observed incidents. Defaults to false.
    public let incidentCapture: Bool

    public let fatalCrashCapture: Bool

    /// Enables host-reported app events. Defaults to false.
    public let appEventCapture: Bool

    /// Allows host-supplied performance samples. Defaults to false.
    public let performanceCapture: Bool

    public enum ConfigError: Error, Equatable {
        case projectIdInvalid
        case environmentInvalid
        case inactivityTimeoutInvalid

        @available(*, deprecated,
                   message: "The semantic_with_frames mode is supported.")
        case captureModeNeedsFrameProducer

        case captureModeNeedsWireframeTextRule
    }

    public static let defaultInactivityTimeout: TimeInterval = 30 * 60

    public init(projectId: String,
                environment: String = "production",
                privacy: PrivacyLevel = .strict,
                inactivityTimeout: TimeInterval = TraceScoutConfig.defaultInactivityTimeout,
                appVersion: String? = TraceScoutConfig.bundleString("CFBundleShortVersionString"),
                buildNumber: String? = TraceScoutConfig.bundleString("CFBundleVersion"),
                release: String? = nil,
                captureMode: MobileEvent.CaptureMode = .metadataOnly,

                interactionCapture: Bool = false,

                networkCapture: Bool = false,

                incidentCapture: Bool = false,

                appEventCapture: Bool = false,

                performanceCapture: Bool = false,

                fatalCrashCapture: Bool = false) throws {
        guard UUID(uuidString: projectId) != nil, projectId.count == 36 else { throw ConfigError.projectIdInvalid }
        guard (1...64).contains(environment.count) else { throw ConfigError.environmentInvalid }

        let timeoutNanos = inactivityTimeout * 1_000_000_000
        guard inactivityTimeout.isFinite, timeoutNanos >= 1, timeoutNanos < Double(Int64.max) else {
            throw ConfigError.inactivityTimeoutInvalid
        }

        switch captureMode {
        case .wireframeOnly: throw ConfigError.captureModeNeedsWireframeTextRule

        case .semanticWithFrames, .semantic, .metadataOnly: break
        }
        self.projectId = projectId.lowercased()
        self.environment = environment

        self.privacyPosture = privacy == .relaxed ? .relaxed : .strict
        self.inactivityTimeoutNanos = Int64(timeoutNanos)
        self.appVersion = TraceScoutConfig.bounded(appVersion, 64)
        self.buildNumber = TraceScoutConfig.bounded(buildNumber, 64)

        self.release = ReleasePolicy.wireValue(release)
        self.captureMode = captureMode
        self.interactionCapture = interactionCapture
        self.networkCapture = networkCapture
        self.incidentCapture = incidentCapture
        self.appEventCapture = appEventCapture
        self.performanceCapture = performanceCapture
        self.fatalCrashCapture = fatalCrashCapture
    }

    public static func bundleString(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }

    static func bounded(_ s: String?, _ max: Int) -> String? {
        guard let s = s, !s.isEmpty else { return nil }
        return s.count <= max ? s : nil
    }

    static func truncated(_ s: String?, _ max: Int) -> String? {
        guard let s = s, !s.isEmpty, max > 0 else { return nil }
        if s.utf16.count <= max { return s }
        var out = ""
        var used = 0
        for ch in s {
            let w = String(ch).utf16.count
            if used + w > max { break }
            out.append(ch)
            used += w
        }

        return out.isEmpty ? nil : out
    }
}

/// Entry points for the active session. Start once with an event sink.
public enum TraceScout {
    private static let lock = OwnerAwareLock()
    private static var tracker: SessionTracker?

    private static let clockLock = NSLock()
    private static var callClock: CaptureClock?

    private static var callTracker: SessionTracker?

    private static func callTimeTracker() -> SessionTracker? {
        clockLock.lock(); let t = callTracker; clockLock.unlock()
        return t
    }

    private static func callTime() -> Int64? {
        clockLock.lock(); let c = callClock; clockLock.unlock()
        return c?.monotonicNanos()
    }

    private static func trackerRef() -> SessionTracker? {
        if lock.isHeldByCurrentThread { return tracker }
        lock.lock(); defer { lock.unlock() }
        return tracker
    }
    #if canImport(UIKit)
    private static var observer: UIKitLifecycleObserver?
    #endif

    private static var carriedDeclarations: SessionTracker.NeverRecordDeclarations?

    private struct UnsavedIdStore: AnonymousIdStore {
        let inner: AnonymousIdStore
        init(_ s: AnonymousIdStore) { inner = s }
        func load() -> String? { inner.load() }
        func save(_ id: String) {}
    }

    private static func declare(_ onTracker: (SessionTracker) -> Bool,
                                _ onCarried: (inout SessionTracker.NeverRecordDeclarations) -> Bool) -> Bool {
        var done: SessionTracker?, answer = false
        while true {
            let held = lock.isHeldByCurrentThread
            if !held { lock.lock() }
            let t = tracker
            if t == nil, var carried = carriedDeclarations {
                answer = onCarried(&carried)
                carriedDeclarations = carried
            }
            if !held { lock.unlock() }
            guard let t, t !== done else { return answer }
            answer = onTracker(t)
            done = t
        }
    }

    @discardableResult
    public static func start(_ config: TraceScoutConfig, sink: EventSink,
                             anonymousIdStore: AnonymousIdStore = UserDefaultsAnonymousIdStore(),
                             clock: CaptureClock = SystemCaptureClock()) -> SessionTracker {
        lock.lock(); defer { lock.unlock() }
        if let t = tracker {
            if !t.isRetired { return t }
            releaseTrackerLocked()
        }

        let domain = (sink as? GovernedEventSink)?.governedDomain
        if domain?.admitsCapture == false {
            let refused = SessionTracker(config: config, sink: sink, clock: clock,
                                         anonymousIdStore: UnsavedIdStore(anonymousIdStore), device: DeviceFacts.current(),
                                         appIdentifier: AppFacts.bundleIdentifier())
            refused.retireForGovernance()

            if carriedDeclarations == nil { carriedDeclarations = refused.neverRecordDeclarations }
            return refused
        }
        let t = SessionTracker(config: config, sink: sink, clock: clock,
                               anonymousIdStore: anonymousIdStore, device: DeviceFacts.current(),

                               appIdentifier: AppFacts.bundleIdentifier())

        if let carried = carriedDeclarations { t.adopt(carried); carriedDeclarations = nil }
        tracker = t
        clockLock.lock(); callClock = clock; callTracker = t; clockLock.unlock()
        t.start(launchDurationMs: ProcessLaunch.millisSinceProcessStart())
        if domain != nil && !t.isActive {
            t.retireForGovernance()
            releaseTrackerLocked()
            return t
        }
        #if canImport(UIKit)
        _ = ViewWalk.secretFieldWatch
        observer = UIKitLifecycleObserver(tracker: t)
        #endif
        return t
    }

    public static var currentSessionId: String? {
        let t = trackerRef()
        return t?.currentSessionId
    }

    @discardableResult
    public static func endSessionWithOutcome() -> SessionTracker.SessionEndEmission {
        guard let t = trackerRef() else { return .noSession }
        return t.endSessionWithOutcome()
    }

    public static func endSession() { trackerRef()?.endSession() }

    @discardableResult
    public static func endSessionNamed(_ sessionId: String) -> SessionTracker.SessionEndEmission {
        trackerRef()?.endSessionNamed(sessionId) ?? .noSession
    }

    public static var declaredCaptureMode: MobileEvent.CaptureMode? {
        let t = trackerRef()
        return t?.declaredCaptureMode
    }

    @discardableResult
    public static func navigate(_ transition: MobileEvent.NavTransition,
                                to screen: MobileEvent.ScreenIdentity,
                                from fromScreenId: String? = nil,
                                durationMs: Double? = nil) -> Bool {
        let t = trackerRef()
        return t?.navigate(transition, to: screen, from: fromScreenId,
                           durationMs: durationMs) ?? false
    }

    @discardableResult
    public static func markNeverRecord(screenId: String) -> Bool {
        declare({ $0.markNeverRecord(screenId: screenId) }, { $0.mark(screenId) })
    }

    @discardableResult
    public static func clearNeverRecord(screenId: String) -> Bool {
        declare({ $0.clearNeverRecord(screenId: screenId) }, { $0.clear(screenId) })
    }

    @discardableResult
    public static func identify(_ userId: String?) -> Identify.Decision {
        let t = trackerRef()

        guard let t else { return .refused(reason: Identify.refusedNoSession) }
        return t.identify(userId)
    }

    public static func governedDomain(for queue: DurableEventQueue) -> GovernedDomain {
        queue.governance
    }

    /// Stops recording and deletes every event and picture that was not sent yet.
    /// Nothing more is sent. A request already under way is not recalled. When the
    /// deletion could not finish, `domain.resetPending` is true and it is finished
    /// when the request ends, the queue is opened next or consent is asked next.
    public static func withdrawConsent(in domain: GovernedDomain) async -> GovernedDomain.ConsentOutcome {
        let outcome = domain.withdraw()
        releaseRetiredTracker()
        return outcome
    }

    /// Allows recording again after a withdrawal. `revision` must be the current
    /// `domain.revision`. Start a new session afterwards.
    public static func grantConsent(in domain: GovernedDomain, after revision: Int64) async -> GovernedDomain.ConsentOutcome {
        domain.grant(after: revision)
    }

    /// Clears local data under the domain barrier. A reset does not grant consent.
    public static func resetGoverned(in domain: GovernedDomain) async -> GovernedDomain.ResetOutcome {
        let outcome = domain.reset()
        releaseRetiredTracker()
        return outcome
    }

    private static func releaseRetiredTracker() {
        lock.lock(); defer { lock.unlock() }
        if tracker?.isRetired == true { releaseTrackerLocked() }
    }

    private static func releaseTrackerLocked() {
        if let t = tracker { carriedDeclarations = t.neverRecordDeclarations }
        #if canImport(UIKit)
        observer = nil
        #endif
        tracker = nil
        clockLock.lock(); callClock = nil; callTracker = nil; clockLock.unlock()
    }

    public static var currentUserId: String? {
        let t = trackerRef()
        return t?.currentUserId
    }

    public static func clockReadingNow() -> (wallMillis: Int64, monotonicNanos: Int64) {
        let t = trackerRef()
        guard let t else {
            let c = SystemCaptureClock()
            return (c.wallMillis(), c.monotonicNanos())
        }
        return t.clockReading
    }

    @discardableResult
    public static func recordNetworkRequest(
        url: String?,
        _ request: SessionTracker.HostReportedNetworkRequest,
        screen: MobileEvent.ScreenIdentity? = nil
    ) -> SessionTracker.NetworkOutcome {
        let t = trackerRef()
        guard let t else { return .refused("no_session") }
        return t.recordNetworkRequest(url: url, request, screen: screen)
    }

    @discardableResult
    public static func recordHandledException(
        _ exception: SessionTracker.HostReportedException,
        screen: MobileEvent.ScreenIdentity? = nil
    ) -> SessionTracker.IncidentOutcome {
        let t = trackerRef()
        guard let t else { return .refused("no_session") }
        return t.recordHandledException(exception, screen: screen)
    }

    @discardableResult
    public static func recordUncaughtException(
        _ exception: SessionTracker.HostUncaughtException
    ) -> SessionTracker.IncidentOutcome {
        if lock.isHeldByCurrentThread { return .refused("recorder_busy_on_this_thread") }
        guard lock.tryLock() else { return .refused("recorder_busy") }
        let t = tracker
        lock.unlock()
        guard let t else { return .refused("no_session") }
        return t.recordUncaughtException(exception)
    }

    @discardableResult
    public static func recordHang(
        _ hang: SessionTracker.HostReportedHang,
        screen: MobileEvent.ScreenIdentity? = nil
    ) -> SessionTracker.IncidentOutcome {
        let t = trackerRef()
        guard let t else { return .refused("no_session") }
        return t.recordHang(hang, screen: screen)
    }

    @discardableResult
    public static func recordLog(
        _ level: AppEventPolicy.LogLevel,
        _ message: String,
        attributes: [String: AppEventPolicy.AttributeValue]? = nil,
        screen: MobileEvent.ScreenIdentity? = nil
    ) -> SessionTracker.AppEventOutcome {
        let t = trackerRef()
        guard let t else { return .refused("no_session") }
        return t.recordLog(level, message, attributes: attributes, screen: screen)
    }

    @discardableResult
    public static func recordCustomEvent(
        _ name: String,
        attributes: [String: AppEventPolicy.AttributeValue]? = nil,
        screen: MobileEvent.ScreenIdentity? = nil
    ) -> SessionTracker.AppEventOutcome {
        recordCustomEvent(name, attributes: attributes, screen: screen, cordovaSession: nil)
    }

    @_spi(Cordova) public static func cordovaCustomEventSwitch(session: String, set: Bool?) -> Bool? {
        trackerRef()?.cordovaCustomEventSwitch(session: session, set: set)
    }

    @_spi(Cordova) public static func cordovaArrival() -> SessionTracker.CordovaArrival? {
        callTimeTracker()?.cordovaArrival()
    }

    @_spi(Cordova) public static func identify(_ userId: String?, reportedAt: Int64?) -> Identify.Decision {
        let t = trackerRef()
        guard let t else { return .refused(reason: Identify.refusedNoSession) }
        return t.identify(userId, reportedAt: reportedAt)
    }

    @_spi(Cordova) public static func recordCustomEvent(
        _ name: String, attributes: [String: AppEventPolicy.AttributeValue]?,
        screen: MobileEvent.ScreenIdentity?, cordovaSession: String?,
        arrival: SessionTracker.CordovaArrival? = nil
    ) -> SessionTracker.AppEventOutcome {
        let early = callTimeTracker()
        let callTime = early?.customEventCallTime(screen)
        let t = trackerRef()
        guard let t, let early, let callTime, t === early else { return .refused("no_session") }
        return t.recordCustomEvent(name, attributes: attributes, screen: screen, callTime: callTime,
                                   cordovaSession: cordovaSession, arrival: arrival)
    }

    @_spi(Cordova) public static func recordCordovaAppEvent(
        _ event: SessionTracker.CordovaAppEvent, attributes: [String: AppEventPolicy.AttributeValue]?,
        screen: MobileEvent.ScreenIdentity?, cordovaSession: String, enabled: Bool,
        arrival: SessionTracker.CordovaArrival? = nil
    ) -> SessionTracker.AppEventOutcome {
        let early = callTimeTracker()
        let callTime = early?.customEventCallTime(screen)
        let t = trackerRef()
        guard let t, let early, let callTime, t === early else { return .refused("no_session") }
        return t.recordCordovaAppEvent(event, attributes: attributes, screen: screen, callTime: callTime,
                                       cordovaSession: cordovaSession, enabled: enabled, arrival: arrival)
    }

    @discardableResult
    public static func recordHandledError(
        type: String,
        message: String? = nil,
        severity: AppEventPolicy.Severity? = nil,
        frames: [AppEventPolicy.Frame]? = nil,
        attributes: [String: AppEventPolicy.AttributeValue]? = nil,
        screen: MobileEvent.ScreenIdentity? = nil
    ) -> SessionTracker.AppEventOutcome {
        let t = trackerRef()
        guard let t else { return .refused("no_session") }
        return t.recordHandledError(type: type, message: message, severity: severity,
                                    frames: frames, attributes: attributes, screen: screen)
    }

    @discardableResult
    public static func recordPerformance(
        _ metric: PerformancePolicy.Metric,
        value: Double,
        windowMs: Int64? = nil,
        screen: MobileEvent.ScreenIdentity? = nil
    ) -> SessionTracker.PerformanceOutcome {
        let called = callTime()
        let t = trackerRef()
        guard let t, let called else { return .refused("no_session") }
        return t.recordPerformance(metric, value: value, windowMs: windowMs, screen: screen,
                                   calledMono: called)
    }

    @_spi(Cordova) public static func recordPerformance(
        _ metric: PerformancePolicy.Metric, value: Double, windowMs: Int64?,
        screen: MobileEvent.ScreenIdentity?, cordovaSession: String, calledMono: Int64? = nil
    ) -> SessionTracker.PerformanceOutcome {
        let called = calledMono ?? callTime()
        let t = trackerRef()
        guard let t, let called else { return .refused("no_session") }
        return t.recordPerformance(metric, value: value, windowMs: windowMs, screen: screen,
                                   calledMono: called, cordovaSession: cordovaSession)
    }

    #if canImport(UIKit)

    @discardableResult
    @MainActor
    public static func captureHierarchy(_ root: UIView,
                                        screen: MobileEvent.ScreenIdentity,
                                        reason: MobileEvent.SnapshotReason = .screenEntered,
                                        options: ViewWalk.Options = ViewWalk.Options(),
                                        webView: WebViewHandshake? = nil) -> Bool {
        captureHierarchy(root, screen: screen, reason: reason, options: options,
                         segment: { webView?.admittedSegment(in: root) })
    }

    @_spi(Cordova) @discardableResult
    @MainActor
    public static func captureHierarchy(_ root: UIView,
                                        screen: MobileEvent.ScreenIdentity,
                                        reason: MobileEvent.SnapshotReason,
                                        cordovaSegment: () -> (segmentId: String, sessionId: String)?) -> Bool {
        captureHierarchy(root, screen: screen, reason: reason, options: ViewWalk.Options(),
                         segment: {
                             cordovaSegment().flatMap {
                                 WebViewSegmentStamp(segmentId: $0.segmentId, nativeSessionId: $0.sessionId)
                             }
                         })
    }

    @MainActor
    private static func captureHierarchy(_ root: UIView,
                                         screen: MobileEvent.ScreenIdentity,
                                         reason: MobileEvent.SnapshotReason,
                                         options: ViewWalk.Options,
                                         segment: () -> WebViewSegmentStamp?) -> Bool {
        rememberRestrictiveClassDefaults(options.classDefaults)
        let t = trackerRef()
        guard let t else { return false }

        guard t.declaredCaptureMode != .metadataOnly else { return false }

        if t.isNeverRecord(screenId: screen.screenId) {
            return t.captureHierarchy(classified: [], screen: screen, reason: reason,
                                      captureDurationMs: 0,
                                      classDefaults: options.classDefaults)
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let snap = ViewWalk.snapshot(root, options: options, identity: nodeIdentity)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        return t.captureHierarchy(classified: snap.classified, screen: screen, reason: reason,
                                  captureDurationMs: elapsed,
                                  degraded: snap.degraded,
                                  classDefaults: options.classDefaults,
                                  webViewSegment: segment())
    }

    @discardableResult
    @MainActor
    public static func captureVisualFrame(
        _ root: UIView,
        screen: MobileEvent.ScreenIdentity,
        reason: MobileEvent.FrameCaptureReason = .explicitAllow,
        windowSecure: Bool = false,
        options: ViewWalk.Options = ViewWalk.Options()
    ) -> SessionTracker.FrameOutcome {
        let t = trackerRef()
        guard let t else { return .refused("no_session") }

        let owner = t.ownerAtCall

        guard t.declaredCaptureMode == .semanticWithFrames else {
            return .refused("capture_mode_disallows_frames")
        }

        if t.isNeverRecord(screenId: screen.screenId) {
            return .refused("screen_never_record")
        }

        let snap = ViewWalk.snapshot(root, options: options, identity: nodeIdentity)

        guard !snap.degraded else { return .refused("walk_truncated") }
        let first = frameCover(snap, options: options)
        guard let planned = first.cover else { return .refused(first.refusal) }

        let capturedAt = t.clockReading
        var jpeg: Data?
        let place = root.convert(root.bounds, to: nil)
        let shown = ShownGeometry(root: root)
        let result = VisualFrameCapturer.capture(
            encoded: { jpeg = $0 },
            root: root,
            nodes: planned.nodes,
            captureMode: t.declaredCaptureMode.rawValue,
            captureReason: reason.rawValue,
            windowSecure: windowSecure,
            extraMasks: planned.extraMasks,

            afterDrawing: {
                guard root.convert(root.bounds, to: nil) == place else { return (nil, "screen_changed") }
                guard shown.finish() else { return (nil, "content_moving") }
                let now = frameCover(ViewWalk.snapshot(root, options: options, identity: nodeIdentity,
                                                       shown: shown), options: options)

                if let c = now.cover, c.nodes.contains(where: {
                    $0.privacy != .allowed && ShownGeometry.isAnywhere($0.bounds.width) }) {
                    return (nil, "content_moving")
                }
                return now
            })
        switch result {
        case .refused(let why): return .refused(why)
        case .ok(let facts):
            let outcome = t.captureVisualFrame(facts, screen: screen, capturedAt: capturedAt, jpeg: jpeg,
                                               owner: owner)

            if case .emitted = outcome { rememberRestrictiveClassDefaults(options.classDefaults) }
            return outcome
        }
    }

    @MainActor
    private static func frameCover(_ snap: ViewWalk.Snapshot, options: ViewWalk.Options)
    -> (cover: VisualFrameCapturer.Cover?, refusal: String) {
        guard !snap.degraded else { return (nil, "walk_truncated") }
        let resolved = CanonicalHierarchy.resolve(snap.classified,
                                                  classDefaults: options.classDefaults)

        guard !resolved.nodes.isEmpty else { return (nil, "privacy_not_processed") }

        let painted = resolved.nodes.filter { $0.privacy != .allowed }.map {
            Bounds(x: $0.bounds.x, y: $0.bounds.y, w: $0.bounds.width, h: $0.bounds.height)
        }
        var emitted: [Int: Treatment] = [:]
        for n in resolved.nodes { emitted[n.id] = n.privacy }

        let pruned = snap.classified.compactMap { c -> Bounds? in
            guard emitted[c.node.nodeId] == nil,
                  let d = snap.drawnBounds[c.node.nodeId], d.w > 0, d.h > 0 else { return nil }
            return d
        }

        var emittedBounds: [Int: Bounds] = [:]
        for n in resolved.nodes {
            emittedBounds[n.id] = Bounds(x: n.bounds.x, y: n.bounds.y,
                                         w: n.bounds.width, h: n.bounds.height)
        }
        let grownBlocks = FrameCoverage.withheldExtents(
            emitted: emitted, emittedBounds: emittedBounds, fieldMargins: snap.fieldMargins)
        let withheldBlocks = Array(grownBlocks.values)

        let frameNodes = resolved.nodes.map { n -> WireNode in
            guard n.privacy == .blocked || n.privacy == .neverRecord,
                  let g = grownBlocks[n.id] else { return n }
            return n.replacingBounds(with: WireNode.WireBounds(x: g.x, y: g.y,
                                                              width: g.w, height: g.h))
        }
        let coverage = FrameCoverage.decide(droppedRegion: snap.droppedBounds, pruned: pruned,
                                            skipped: snap.skipped, emitted: emitted,
                                            painted: painted + withheldBlocks,
                                            overflow: snap.layerOverflow,
                                            placeholderOnly: snap.regionPlaceholders)
        switch coverage {
        case .refuse(let why): return (nil, why)
        case .paint(let masks): return (VisualFrameCapturer.Cover(nodes: frameNodes, extraMasks: masks), "")
        }
    }

    @discardableResult
    @MainActor
    public static func captureMutation(_ root: UIView,
                                       screen: MobileEvent.ScreenIdentity,
                                       options: ViewWalk.Options = ViewWalk.Options())
    -> SessionTracker.MutationOutcome {
        rememberRestrictiveClassDefaults(options.classDefaults)
        let t = trackerRef()
        guard let t else { return .refused }

        guard t.declaredCaptureMode != .metadataOnly else { return .refused }
        guard !t.isNeverRecord(screenId: screen.screenId) else { return .refused }
        let snap = ViewWalk.snapshot(root, options: options, identity: nodeIdentity)

        return t.captureMutation(classified: snap.classified, screen: screen,
                                 degraded: snap.degraded,
                                 classDefaults: options.classDefaults)
    }

    @MainActor
    private static let nodeIdentity = ViewWalk.NodeIdentity()

    private static let classDefaultsLock = NSLock()
    private static var rememberedClassDefaults: [String: Treatment] = [:]

    static var restrictiveClassDefaults: [String: Treatment] {
        classDefaultsLock.lock(); defer { classDefaultsLock.unlock() }
        return rememberedClassDefaults
    }

    static func rememberRestrictiveClassDefaults(_ defaults: [String: Treatment]) {
        classDefaultsLock.lock(); defer { classDefaultsLock.unlock() }
        for (cls, t) in SwiftUISurfacePolicy.sanitized(classDefaults: defaults) {
            switch t {
            case .neverRecord:
                rememberedClassDefaults[cls] = .neverRecord
            case .blocked:
                if rememberedClassDefaults[cls] != .neverRecord {
                    rememberedClassDefaults[cls] = .blocked
                }
            default: break
            }
        }
    }

    @MainActor
    static func targetFacts(for view: UIView, at point: CGPoint,
                            classDefaults: [String: Treatment]? = nil)
    -> (targetClass: InteractionPolicy.TargetClass,
        positionTreatment: InteractionPolicy.PositionTreatment,
        tags: Set<String>,
        contentAllowed: Bool) {
        let classDefaults = classDefaults ?? restrictiveClassDefaults
        let cls: InteractionPolicy.TargetClass
        if ViewWalk.isPlatformSecure(view) {
            cls = .secure
        } else if view is UITextField || view is UITextView || view is UISearchBar {
            cls = .editable
        } else {
            cls = .safe
        }
        let tags = ViewWalk.Tag.parse(view.accessibilityIdentifier)

        let treatment = InteractionPolicy.resolvePositionTreatment(
            declaredOnThisNode: tags.contains(ViewWalk.Tag.positionSafe),

            contentTreatment: (ViewWalk.isLocallyWithheld(
                secure: cls == .secure, tags: tags,
                platformBlocked: ViewWalk.isWebViewSurface(view))
                || ViewWalk.isWithheldByClassDefault(view, classDefaults: classDefaults))
                ? "blocked" : nil,

            inBlockedContext: tags.contains(ViewWalk.Tag.positionSafe)
                && (ViewWalk.isWithheldByAncestor(view, classDefaults: classDefaults)
                    || ViewWalk.isPointInsideSwiftUIWithholdingRegion(point, in: view)))

        let contentAllowed = tags.contains(ViewWalk.Tag.allow)
            && !(ViewWalk.isSwiftUIRendered(view) || ViewWalk.isWithinSwiftUI(view))
        return (cls, treatment, tags, contentAllowed)
    }

    @MainActor
    static func windowPosition(of point: CGPoint, in view: UIView)
    -> SessionTracker.WindowPosition {
        guard let window = view.window else {
            return SessionTracker.WindowPosition(x: nil, y: nil, viewport: nil)
        }
        let p = view.convert(point, to: window as UIView)
        return SessionTracker.WindowPosition(
            x: Double(p.x), y: Double(p.y),
            viewport: InteractionBounds.Viewport(width: Double(window.bounds.width),
                                                 height: Double(window.bounds.height)))
    }

    @discardableResult
    @MainActor
    @_spi(Cordova) public static func recordTouch(_ phase: InteractionGestureLifecycle.SamplePhase,
                                                  at point: CGPoint, in view: UIView,
                                                  movedBeyondSlop: Bool, pointerCount: Int,
                                                  screen: MobileEvent.ScreenIdentity?,
                                                  reportedAt: Int64?)
    -> [SessionTracker.InteractionOutcome] {
        let t = trackerRef()
        guard let t else { return [.refused("no_session")] }
        let facts = Self.targetFacts(for: view, at: point)
        let clock = t.captureClock
        var touch = SessionTracker.HostReportedTouch(
            phase: phase,

            x: Double(point.x - view.bounds.minX), y: Double(point.y - view.bounds.minY),
            viewport: InteractionBounds.Viewport(width: Double(view.bounds.width),
                                                 height: Double(view.bounds.height)),
            pointerCount: pointerCount,
            wallMillis: clock.wallMillis(),
            monotonicNanos: clock.monotonicNanos(),
            movedBeyondSlop: movedBeyondSlop,
            targetClass: facts.targetClass,
            positionTreatment: facts.positionTreatment,

            fromContentWindow: Self.isContentWindow(view.window),

            textEntryActive: Self.textEntryActive(in: view.window),
            targetRole: ViewWalk.roleOf(view).rawValue,
            targetTestTag: ViewWalk.Tag.userTag(view.accessibilityIdentifier),

            onRedactedTarget: !facts.contentAllowed)
        touch.windowPosition = Self.windowPosition(of: point, in: view)
        return t.recordTouch(touch, screen: screen, reportedAt: reportedAt)
    }

    @discardableResult
    @MainActor
    public static func recordTouch(_ phase: InteractionGestureLifecycle.SamplePhase,
                                   at point: CGPoint,
                                   in view: UIView,
                                   movedBeyondSlop: Bool = false,
                                   pointerCount: Int = 1,
                                   screen: MobileEvent.ScreenIdentity? = nil)
    -> [SessionTracker.InteractionOutcome] {
        recordTouch(phase, at: point, in: view, movedBeyondSlop: movedBeyondSlop,
                    pointerCount: pointerCount, screen: screen, reportedAt: nil)
    }

    @discardableResult
    @MainActor
    public static func recordSwipe(_ recognizer: UIPanGestureRecognizer,
                                   in view: UIView,
                                   screen: MobileEvent.ScreenIdentity? = nil)
    -> [SessionTracker.InteractionOutcome] {
        let phase: InteractionGestureLifecycle.SamplePhase
        switch recognizer.state {
        case .began:     phase = .begin
        case .changed:   phase = .move
        case .ended:     phase = .end
        case .cancelled, .failed: phase = .cancel

        default: return [.refused("gesture_state_not_observable")]
        }
        return Self.recordTouch(phase,
                                at: recognizer.location(in: view),
                                in: view,
                                movedBeyondSlop: Self.gestureRecognised(recognizer.state),
                                pointerCount: recognizer.numberOfTouches,
                                screen: screen)
    }

    public static func gestureRecognised(_ state: UIGestureRecognizer.State) -> Bool {
        switch state {
        case .began, .changed, .ended, .cancelled: return true
        default: return false
        }
    }

    @discardableResult
    @MainActor
    @_spi(Cordova) public static func recordTap(at point: CGPoint,
                                                in view: UIView,
                                                screen: MobileEvent.ScreenIdentity?,
                                                reportedAt: (wallMillis: Int64, monotonicNanos: Int64)?)
    -> SessionTracker.InteractionOutcome {
        let t = trackerRef()
        guard let t else { return .refused("no_session") }

        let resolved = Self.targetFacts(for: view, at: point)
        let cls = resolved.targetClass
        let tags = resolved.tags

        let treatment = resolved.positionTreatment
        var facts = SessionTracker.HostReportedTap(

            x: Double(point.x - view.bounds.minX), y: Double(point.y - view.bounds.minY),
            viewport: InteractionBounds.Viewport(width: Double(view.bounds.width),
                                                 height: Double(view.bounds.height)),
            pointerCount: 1,
            targetClass: cls,
            positionTreatment: treatment,

            fromContentWindow: Self.isContentWindow(view.window),
            textEntryActive: Self.textEntryActive(in: view.window),
            targetRole: ViewWalk.roleOf(view).rawValue,
            targetTestTag: ViewWalk.Tag.userTag(view.accessibilityIdentifier),

            onRedactedTarget: !resolved.contentAllowed)
        facts.windowPosition = Self.windowPosition(of: point, in: view)
        return t.recordTap(facts, screen: screen, reportedAt: reportedAt)
    }

    @discardableResult
    @MainActor
    public static func recordTap(at point: CGPoint,
                                 in view: UIView,
                                 screen: MobileEvent.ScreenIdentity? = nil)
    -> SessionTracker.InteractionOutcome {
        recordTap(at: point, in: view, screen: screen, reportedAt: nil)
    }

    static let nonContentWindowClassMarkers = ["UIRemoteKeyboardWindow", "UITextEffectsWindow"]

    @MainActor
    static func isContentWindow(_ window: UIWindow?) -> Bool {
        guard let window else { return false }
        return !nonContentWindowClassMarkers.contains(String(describing: type(of: window)))
    }

    @MainActor
    static func textEntryActive(in root: UIView?) -> Bool {
        guard let root else { return false }
        var queue: [UIView] = [root]
        var i = 0

        while i < queue.count && i < textEntryScanBudget {
            let v = queue[i]; i += 1
            if v.isFirstResponder && (v is UITextField || v is UITextView || v is UISearchBar) {
                return true
            }
            queue.append(contentsOf: v.subviews)
        }

        return !scanWasComplete(visited: i, discovered: queue.count)
    }
    #endif

    @_spi(Cordova) public static func cordovaIsNeverRecord(screenId: String) -> Bool {
        trackerRef()?.isNeverRecord(screenId: screenId) ?? false
    }

    @_spi(Cordova) public static func cordovaSignOutPending(session: String?, by view: AnyObject) {
        trackerRef()?.signOutPending(session: session, by: ObjectIdentifier(view))
    }

    static let textEntryScanBudget = 4000

    static func scanWasComplete(visited: Int, discovered: Int) -> Bool {
        visited >= discovered
    }

    static func resetForTesting() {
        lock.lock(); defer { lock.unlock() }
        #if canImport(UIKit)
        observer = nil
        #endif
        tracker = nil
        carriedDeclarations = nil
        clockLock.lock(); callClock = nil; callTracker = nil; clockLock.unlock()
        #if canImport(UIKit)
        classDefaultsLock.lock(); rememberedClassDefaults = [:]; classDefaultsLock.unlock()
        #endif
    }

    static func withFacadeLockForTesting(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        body()
    }
}

#if canImport(UIKit)

public final class UIKitLifecycleObserver {
    private var tokens: [NSObjectProtocol] = []

    private let center: NotificationCenter

    public init(tracker: SessionTracker, center: NotificationCenter = .default) {
        self.center = center
        let pairs: [(Notification.Name, () -> LifecycleSignal)] = [
            (UIApplication.willResignActiveNotification, { .willResignActive }),
            (UIApplication.didEnterBackgroundNotification, { .didEnterBackground }),
            (UIApplication.willEnterForegroundNotification, { .willEnterForeground }),
            (UIApplication.didBecomeActiveNotification, { .didBecomeActive }),
            (UIApplication.willTerminateNotification, { .willTerminate }),
            (UIApplication.didReceiveMemoryWarningNotification, { .memoryWarning(availableMemoryMb: ProcessLaunch.availableMemoryMb()) }),
        ]
        for (name, make) in pairs {
            tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak tracker] _ in
                tracker?.handle(make())
            })
        }
    }

    deinit { tokens.forEach { center.removeObserver($0) } }
}
#endif

enum DeviceFacts {
    static func current() -> DeviceInfo {
        var sys = utsname()
        uname(&sys)
        let machine = withUnsafeBytes(of: &sys.machine) { raw -> String in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        #if targetEnvironment(simulator)

        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
        #else
        let model = machine
        #endif
        let locale = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        #if canImport(UIKit)
        let bounds = UIScreen.main.bounds
        let scale = Double(UIScreen.main.scale)
        let osName = "iOS"
        let osVersion = UIDevice.current.systemVersion
        let orient: MobileEvent.Orientation = bounds.width > bounds.height ? .landscape : .portrait
        let w: Int? = Int(bounds.width), h: Int? = Int(bounds.height)
        #else
        let scale: Double? = nil
        let osName = "macOS"
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        let orient: MobileEvent.Orientation = .unknown
        let w: Int? = nil, h: Int? = nil
        #endif
        #if targetEnvironment(simulator)
        let emulator = true
        #else
        let emulator = false
        #endif
        return DeviceInfo(model: String(model.prefix(64)), manufacturer: "Apple",
                          osName: osName, osVersion: String(osVersion.prefix(32)),
                          locale: String(locale.prefix(35)),
                          timezone: String(TimeZone.current.identifier.prefix(64)),
                          screenWidth: w, screenHeight: h,
                          pixelRatio: scale, orientation: orient, isEmulator: emulator)
    }
}

enum AppFacts {
    static func bundleIdentifier() -> String? {
        TraceScoutConfig.bounded(TraceScoutConfig.bundleString("CFBundleIdentifier"), 200)
    }
}

enum ProcessLaunch {
    static func millisSinceProcessStart() -> Double? {
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        let started = Double(tv.tv_sec) * 1000 + Double(tv.tv_usec) / 1000
        let d = Date().timeIntervalSince1970 * 1000 - started
        return (d >= 0 && d < 600_000) ? d : nil
        #else

        guard let stat = try? String(contentsOfFile: "/proc/self/stat", encoding: .utf8),
              let afterComm = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: afterComm)...]
            .split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 20, let ticks = Double(fields[19]) else { return nil }
        let hz = Double(sysconf(Int32(_SC_CLK_TCK)))
        guard hz > 0 else { return nil }
        guard let uptimeText = try? String(contentsOfFile: "/proc/uptime", encoding: .utf8),
              let upSeconds = Double(uptimeText.split(separator: " ").first ?? "") else { return nil }
        let d = (upSeconds - ticks / hz) * 1000
        return (d >= 0 && d < 600_000) ? d : nil
        #endif
    }

    static func availableMemoryMb() -> Double? {
        #if os(iOS)
        if #available(iOS 13.0, *) {
            let b = os_proc_available_memory()
            return b > 0 ? Double(b) / 1_048_576 : nil
        }
        #endif
        return nil
    }
}
