import Foundation

/// A session event that can be encoded for delivery.
public struct MobileEvent: Encodable, Equatable {
    public let eventId: String
    public let eventType: EventType
    public let protocolVersion: String
    public let platform: String
    public let sdkFamily: String
    public let sdkVersion: String
    public let projectId: String
    public let sessionId: String
    public let anonymousId: String
    public let environment: String
    public let sequence: Int
    public let timestamp: Int64
    public let monotonicNanos: String
    public let privacyPosture: PrivacyPosture

    public let appVersion: String?
    public let buildNumber: String?
    public let release: String?
    public let device: DeviceInfo?
    public let appState: AppState?
    public let userId: String?

    public var buildIdentity: BuildIdentity? = nil

    public var screen: ScreenIdentity? = nil

    public var startReason: StartReason? = nil
    public var captureMode: CaptureMode? = nil

    public var appIdentifier: String? = nil

    public var transition: LifecycleTransition? = nil
    public var lifecycleDurationMs: Double? = nil
    public var orientation: Orientation? = nil
    public var availableMemoryMb: Double? = nil

    public var endReason: EndReason? = nil
    public var sessionDurationMs: Int64? = nil
    public var eventsEmitted: Int? = nil

    public var snapshotId: String? = nil

    public var webViewSegmentId: String? = nil

    public var webViewBrowserPrivacyStatus: String? = nil
    public var rootNodeId: Int? = nil
    public var nodeCount: Int? = nil
    public var captureDurationMs: Double? = nil
    public var degraded: Bool? = nil
    public var encoding: HierarchyEncoding? = nil
    public var nodes: [WireNode]? = nil

    public var snapshotReason: SnapshotReason? = nil
    public var wireframeNodeCount: Int? = nil
    public var blockedNodeCount: Int? = nil
    public var captureUnavailableReason: CaptureUnavailableReason? = nil

    public var mutationId: String? = nil
    public var added: [WireNode]? = nil
    public var removed: [Int]? = nil
    public var updated: [WireNode]? = nil
    public var scrolled: [ScrollPosition]? = nil

    public var navTransition: NavTransition? = nil
    public var fromScreenId: String? = nil
    public var toScreenId: String? = nil
    public var toScreenName: String? = nil
    public var navDurationMs: Double? = nil

    public var visualFrameId: String? = nil
    public var contentHash: String? = nil
    public var frameCaptureReason: FrameCaptureReason? = nil
    public var frameScope: FrameScope? = nil

    public var frameNodeId: Int? = nil
    public var frameWidth: Int? = nil
    public var frameHeight: Int? = nil
    public var frameByteSize: Int? = nil
    public var frameFormat: FrameFormat? = nil
    public var privacyState: FramePrivacyState? = nil
    public var compression: FrameCompression? = nil

    public var interactionKind: InteractionKind? = nil

    public var gestureId: String? = nil
    public var interactionPhase: InteractionPhase? = nil
    public var interactionX: Double? = nil
    public var interactionY: Double? = nil
    public var pointerCount: Int? = nil
    public var targetRole: String? = nil
    public var targetTestTag: String? = nil

    public var onRedactedTarget: Bool? = nil

    public var networkRequestId: String? = nil

    public var requestStartedWallTime: Int64? = nil

    public var requestStartedMonotonicNanos: String? = nil

    public var networkDurationMs: Int? = nil
    public var networkMethod: NetworkPolicy.Method? = nil
    public var networkScheme: NetworkPolicy.Scheme? = nil
    public var networkHost: String? = nil
    public var routeTemplate: String? = nil
    public var networkStatus: Int? = nil
    public var networkOutcome: NetworkPolicy.Outcome? = nil
    public var networkErrorClass: NetworkPolicy.ErrorClass? = nil

    public var requestBytes: Int? = nil
    public var responseBytes: Int? = nil
    public var networkSourceLayer: NetworkPolicy.SourceLayer? = nil
    public var protocolHint: NetworkPolicy.ProtocolHint? = nil

    public var errorId: String? = nil

    public var crashClass: String? = nil

    public var crashFatal: Bool? = nil

    public var crashType: String? = nil

    public var deliveredOnNextLaunch: Bool? = nil

    public var incidentThreadName: String? = nil

    public var incidentIsMainThread: Bool? = nil

    public var hangKind: String? = nil

    public var blockedMs: Double? = nil

    public var hangThresholdMs: Double? = nil

    public var hangRecovered: Bool? = nil

    public var perfMetric: String? = nil
    public var perfValue: Double? = nil
    public var perfUnit: String? = nil
    public var perfWindowMs: Int64? = nil

    public var perfScreenId: String? = nil

    public var incidentFrames: [IncidentFrame]? = nil

    public var customEventName: String? = nil

    public var logLevel: AppEventPolicy.LogLevel? = nil

    public var appMessage: String? = nil

    public var appAttributes: [String: AppEventPolicy.AttributeValue]? = nil

    public var handledErrorType: String? = nil

    public var handledSeverity: AppEventPolicy.Severity? = nil

    public var handledFrames: [AppEventPolicy.Frame]? = nil

    public enum InteractionKind: String, Encodable {
        case tap
        case swipe
    }

    public enum InteractionPhase: String, Encodable {
        case instant
        case begin
        case move
        case end
        case cancel
    }

    public var dropped: DroppedCounters? = nil

    public enum EventType: String, Encodable, CaseIterable {
        case sessionStart = "mobile_session_start"
        case lifecycle = "mobile_lifecycle"
        case sessionEnd = "mobile_session_end"
        case viewHierarchy = "mobile_view_hierarchy"
        case navigation = "mobile_navigation"
        case screenSnapshot = "mobile_screen_snapshot"
        case viewMutation = "mobile_view_mutation"

        case visualFrame = "mobile_visual_frame"

        case interaction = "mobile_interaction"

        case networkRequest = "mobile_network_request"

        case crash = "mobile_crash"

        case hang = "mobile_hang"

        case log = "mobile_log"

        case handledError = "mobile_handled_error"

        case performance = "mobile_performance"

        case customEvent = "mobile_custom_event"
    }

    public enum SnapshotReason: String, Encodable {
        case screenEntered = "screen_entered"
        case orientationChange = "orientation_change"
        case periodicKeyframe = "periodic_keyframe"
        case recoveryAfterGap = "recovery_after_gap"
        case webViewAttached = "webview_attached"
    }

    public enum CaptureUnavailableReason: String, Encodable {
        case routeSurfaceNotAttached = "route_surface_not_attached"
        case routeSurfaceNotReady = "route_surface_not_ready"
        case routeSurfaceCaptureEmpty = "route_surface_capture_empty"
    }

    public enum FrameCaptureReason: String, Encodable {
        case explicitAllow = "explicit_allow"
        case unsupportedSurfaceFallback = "unsupported_surface_fallback"
        case wireframeInsufficient = "wireframe_insufficient"
        case manualApi = "manual_api"
    }

    public enum FrameScope: String, Encodable { case node, screen }

    public enum FrameFormat: String, Encodable { case webp, avif, png, jpeg }

    public enum FramePrivacyState: String, Encodable {
        case maskedBeforeCapture = "masked_before_capture"
        case blurred
        case allowedExplicit = "allowed_explicit"
    }

    public enum StartReason: String, Encodable {
        case coldStart = "cold_start", warmStart = "warm_start", hotStart = "hot_start"
        case manual
        case resumedAfterProcessDeath = "resumed_after_process_death"
    }

    public enum CaptureMode: String, Encodable {
        case semantic, semanticWithFrames = "semantic_with_frames"
        case wireframeOnly = "wireframe_only", metadataOnly = "metadata_only"
    }

    public enum LifecycleTransition: String, Encodable {
        case coldStart = "cold_start", warmStart = "warm_start", hotStart = "hot_start"
        case foreground, background, inactive, terminate
        case memoryWarning = "memory_warning"
        case orientationChange = "orientation_change"
        case localeChange = "locale_change"
        case processDeathDetected = "process_death_detected"
    }

    public enum EndReason: String, Encodable {
        case inactivity, manual
        case maxDuration = "max_duration"
        case appTerminated = "app_terminated"
        case processDeathDetected = "process_death_detected"
    }

    public enum AppState: String, Encodable { case foreground, background, inactive, unknown }
    public enum Orientation: String, Encodable { case portrait, landscape, unknown }

    public enum NavTransition: String, Encodable {
        case push, pop, replace
        case tabChange = "tab_change"
        case modalPresent = "modal_present"
        case modalDismiss = "modal_dismiss"
        case deepLink = "deep_link"
        case initial
    }

    public enum HierarchyEncoding: String, Encodable {
        case json
        case jsonGzip = "json+gzip"
        case jsonZstd = "json+zstd"
    }

    public struct DroppedCounters: Encodable, Equatable {
        public enum Reason: String, Encodable {
            case cpuBudget = "cpu_budget"
            case queueFull = "queue_full"
            case storagePressure = "storage_pressure"
            case captureTimeout = "capture_timeout"
            case backgrounded
            case rateLimit = "rate_limit"
        }

        public var crashes: Int?
        public var hangs: Int?
        public var hierarchy: Int?
        public var interactions: Int?
        public var lifecycle: Int?
        public var mutations: Int?
        public var navigation: Int?
        public var network: Int?
        public var performance: Int?
        public var screenSnapshots: Int?
        public var sessionEvents: Int?
        public var visualFrames: Int?
        public var reason: Reason?

        public init() {}

    }

    public struct ScrollPosition: Encodable, Equatable {
        public let nodeId: Int
        public let scrollX: Double
        public let scrollY: Double
        public let contentWidth: Double
        public let contentHeight: Double
        public let maxScrollY: Double

        public init(nodeId: Int, scroll: WireNode.WireScroll, visibleHeight: Double) {
            self.nodeId = nodeId
            self.scrollX = scroll.scrollX
            self.scrollY = scroll.scrollY
            self.contentWidth = scroll.contentWidth
            self.contentHeight = scroll.contentHeight

            let derived = max(0, scroll.contentHeight - visibleHeight)
            self.maxScrollY = derived.isFinite ? derived : 0
        }
    }

    public struct ScreenIdentity: Encodable, Equatable {
        public enum Kind: String, Encodable {
            case activity, fragment
            case viewController = "view_controller"
            case composable, route, widget, unknown
        }
        public let screenId: String
        public let name: String?
        public let kind: Kind?

        public let navigationKey: String?

        public init(screenId: String, name: String? = nil,
                    kind: Kind? = .viewController, navigationKey: String? = nil) {
            self.screenId = screenId

            self.name = ScreenIdentity.identifier(name, max: 200, mustStartWithLetter: true)
            self.kind = kind
            self.navigationKey = ScreenIdentity.identifier(navigationKey, max: 200,
                                                           mustStartWithLetter: false)
        }

        /// False when `screenId` is empty, over the schema's 64-character
        /// bound, or carries anything outside the identifier class. The
        /// producers refuse such an event.
        public var isWellFormed: Bool {
            ScreenIdentity.identifier(screenId, max: 64, mustStartWithLetter: false) != nil
        }

        static func identifier(_ s: String?, max: Int,
                               mustStartWithLetter: Bool) -> String? {
            guard let s, !s.isEmpty, s.count <= max else { return nil }
            let allowed = Set(
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:-")
            guard s.allSatisfy({ allowed.contains($0) }) else { return nil }
            if mustStartWithLetter, let f = s.first, !(f.isLetter || f == "_") {
                return nil
            }
            return s
        }
    }

    private enum K: String, CodingKey {
        case eventId, eventType, protocolVersion, platform, sdkFamily, sdkVersion, projectId,
             sessionId, anonymousId, environment, sequence, timestamp, monotonicNanos,
             privacyPosture, appVersion, buildNumber, release, device, appState, userId,
             buildIdentity,
             screen, startReason, captureMode, appIdentifier,
             transition, durationMs, orientation,
             availableMemoryMb, reason, eventsEmitted,
             webViewSegmentId, webViewBrowserPrivacyStatus,
             snapshotId, rootNodeId, nodeCount, captureDurationMs, degraded, encoding, nodes,
             wireframeNodeCount, blockedNodeCount, captureUnavailableReason,
             mutationId, added, removed, updated, scrolled,
             fromScreenId, toScreenId, toScreenName, dropped,

             visualFrameId, contentHash, captureReason, scope, nodeId,
             width, height, byteSize, format, privacyState, compression,

             interaction, gestureId, phase, x, y,
             pointerCount, targetRole, targetTestTag, onRedactedTarget,

             networkRequestId, requestStartedWallTime, requestStartedMonotonicNanos,
             method, scheme, host, routeTemplate, status, outcome, errorClass,
             requestBytes, responseBytes, sourceLayer, protocolHint,

             errorId, crashClass, fatal, type, deliveredOnNextLaunch,
             threadName, isMainThread,
             hangKind, blockedMs, threshold, recovered, frames,

             level, message, attributes, severity,

             metric, value, unit, windowMs, screenId,

             name
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(eventId, forKey: .eventId)
        try c.encode(eventType, forKey: .eventType)
        try c.encode(protocolVersion, forKey: .protocolVersion)
        try c.encode(platform, forKey: .platform)
        try c.encode(sdkFamily, forKey: .sdkFamily)
        try c.encode(sdkVersion, forKey: .sdkVersion)
        try c.encode(projectId, forKey: .projectId)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(anonymousId, forKey: .anonymousId)
        try c.encode(environment, forKey: .environment)
        try c.encode(sequence, forKey: .sequence)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(monotonicNanos, forKey: .monotonicNanos)
        try c.encode(privacyPosture, forKey: .privacyPosture)
        try c.encodeIfPresent(appVersion, forKey: .appVersion)
        try c.encodeIfPresent(buildNumber, forKey: .buildNumber)
        try c.encodeIfPresent(release, forKey: .release)
        try c.encodeIfPresent(device, forKey: .device)
        try c.encodeIfPresent(appState, forKey: .appState)
        try c.encodeIfPresent(userId, forKey: .userId)
        try c.encodeIfPresent(buildIdentity, forKey: .buildIdentity)
        try c.encodeIfPresent(screen, forKey: .screen)

        if let seg = webViewSegmentId {
            try c.encode(seg, forKey: .webViewSegmentId)
            try c.encodeIfPresent(webViewBrowserPrivacyStatus, forKey: .webViewBrowserPrivacyStatus)
        }
        try c.encodeIfPresent(startReason, forKey: .startReason)
        try c.encodeIfPresent(captureMode, forKey: .captureMode)

        try c.encodeIfPresent(appIdentifier, forKey: .appIdentifier)

        try c.encodeIfPresent(transition, forKey: .transition)
        try c.encodeIfPresent(navTransition, forKey: .transition)

        try c.encodeIfPresent(lifecycleDurationMs, forKey: .durationMs)
        try c.encodeIfPresent(sessionDurationMs, forKey: .durationMs)
        try c.encodeIfPresent(navDurationMs, forKey: .durationMs)

        try c.encodeIfPresent(networkDurationMs, forKey: .durationMs)
        try c.encodeIfPresent(orientation, forKey: .orientation)
        try c.encodeIfPresent(availableMemoryMb, forKey: .availableMemoryMb)

        try c.encodeIfPresent(endReason, forKey: .reason)
        try c.encodeIfPresent(snapshotReason, forKey: .reason)
        try c.encodeIfPresent(eventsEmitted, forKey: .eventsEmitted)

        try c.encodeIfPresent(snapshotId, forKey: .snapshotId)
        try c.encodeIfPresent(rootNodeId, forKey: .rootNodeId)
        try c.encodeIfPresent(nodeCount, forKey: .nodeCount)
        try c.encodeIfPresent(captureDurationMs, forKey: .captureDurationMs)
        try c.encodeIfPresent(degraded, forKey: .degraded)
        try c.encodeIfPresent(encoding, forKey: .encoding)
        try c.encodeIfPresent(nodes, forKey: .nodes)

        try c.encodeIfPresent(wireframeNodeCount, forKey: .wireframeNodeCount)
        try c.encodeIfPresent(blockedNodeCount, forKey: .blockedNodeCount)
        try c.encodeIfPresent(captureUnavailableReason, forKey: .captureUnavailableReason)

        try c.encodeIfPresent(mutationId, forKey: .mutationId)
        try c.encodeIfPresent(added, forKey: .added)
        try c.encodeIfPresent(removed, forKey: .removed)
        try c.encodeIfPresent(updated, forKey: .updated)
        try c.encodeIfPresent(scrolled, forKey: .scrolled)

        try c.encodeIfPresent(fromScreenId, forKey: .fromScreenId)
        try c.encodeIfPresent(toScreenId, forKey: .toScreenId)
        try c.encodeIfPresent(toScreenName, forKey: .toScreenName)

        try c.encodeIfPresent(visualFrameId, forKey: .visualFrameId)
        try c.encodeIfPresent(contentHash, forKey: .contentHash)
        try c.encodeIfPresent(frameCaptureReason, forKey: .captureReason)
        try c.encodeIfPresent(frameScope, forKey: .scope)
        try c.encodeIfPresent(frameNodeId, forKey: .nodeId)
        try c.encodeIfPresent(frameWidth, forKey: .width)
        try c.encodeIfPresent(frameHeight, forKey: .height)
        try c.encodeIfPresent(frameByteSize, forKey: .byteSize)
        try c.encodeIfPresent(frameFormat, forKey: .format)
        try c.encodeIfPresent(privacyState, forKey: .privacyState)
        try c.encodeIfPresent(compression, forKey: .compression)

        try c.encodeIfPresent(interactionKind, forKey: .interaction)
        try c.encodeIfPresent(gestureId, forKey: .gestureId)
        try c.encodeIfPresent(interactionPhase, forKey: .phase)
        try c.encodeIfPresent(interactionX, forKey: .x)
        try c.encodeIfPresent(interactionY, forKey: .y)
        try c.encodeIfPresent(pointerCount, forKey: .pointerCount)
        try c.encodeIfPresent(targetRole, forKey: .targetRole)
        try c.encodeIfPresent(targetTestTag, forKey: .targetTestTag)
        try c.encodeIfPresent(onRedactedTarget, forKey: .onRedactedTarget)

        try c.encodeIfPresent(networkRequestId, forKey: .networkRequestId)
        try c.encodeIfPresent(requestStartedWallTime, forKey: .requestStartedWallTime)
        try c.encodeIfPresent(requestStartedMonotonicNanos,
                              forKey: .requestStartedMonotonicNanos)
        try c.encodeIfPresent(networkMethod, forKey: .method)
        try c.encodeIfPresent(networkScheme, forKey: .scheme)
        try c.encodeIfPresent(networkHost, forKey: .host)
        try c.encodeIfPresent(routeTemplate, forKey: .routeTemplate)
        try c.encodeIfPresent(networkStatus, forKey: .status)
        try c.encodeIfPresent(networkOutcome, forKey: .outcome)
        try c.encodeIfPresent(networkErrorClass, forKey: .errorClass)
        try c.encodeIfPresent(requestBytes, forKey: .requestBytes)
        try c.encodeIfPresent(responseBytes, forKey: .responseBytes)
        try c.encodeIfPresent(networkSourceLayer, forKey: .sourceLayer)
        try c.encodeIfPresent(protocolHint, forKey: .protocolHint)

        try c.encodeIfPresent(errorId, forKey: .errorId)
        try c.encodeIfPresent(crashClass, forKey: .crashClass)
        try c.encodeIfPresent(crashFatal, forKey: .fatal)
        try c.encodeIfPresent(crashType, forKey: .type)
        try c.encodeIfPresent(deliveredOnNextLaunch, forKey: .deliveredOnNextLaunch)
        try c.encodeIfPresent(incidentThreadName, forKey: .threadName)
        try c.encodeIfPresent(incidentIsMainThread, forKey: .isMainThread)
        try c.encodeIfPresent(hangKind, forKey: .hangKind)
        try c.encodeIfPresent(blockedMs, forKey: .blockedMs)
        try c.encodeIfPresent(hangThresholdMs, forKey: .threshold)
        try c.encodeIfPresent(hangRecovered, forKey: .recovered)
        try c.encodeIfPresent(incidentFrames, forKey: .frames)
        try c.encodeIfPresent(logLevel, forKey: .level)
        try c.encodeIfPresent(appMessage, forKey: .message)
        try c.encodeIfPresent(handledErrorType, forKey: .type)
        try c.encodeIfPresent(handledSeverity, forKey: .severity)
        try c.encodeIfPresent(handledFrames, forKey: .frames)
        try c.encodeIfPresent(customEventName, forKey: .name)
        try c.encodeIfPresent(appAttributes, forKey: .attributes)
        try c.encodeIfPresent(perfMetric, forKey: .metric)
        try c.encodeIfPresent(perfValue, forKey: .value)
        try c.encodeIfPresent(perfUnit, forKey: .unit)
        try c.encodeIfPresent(perfWindowMs, forKey: .windowMs)
        try c.encodeIfPresent(perfScreenId, forKey: .screenId)
        try c.encodeIfPresent(dropped, forKey: .dropped)
    }

    public func jsonData() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(self)
    }

    public struct FrameCompression: Encodable, Equatable {
        public let quality: Int?
        public let lossless: Bool?
        public let downscale: Double?
        public init(quality: Int? = nil, lossless: Bool? = nil, downscale: Double? = nil) {
            self.quality = quality; self.lossless = lossless; self.downscale = downscale
        }
        private enum CompressionKey: String, CodingKey { case quality, lossless, downscale }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CompressionKey.self)
            try c.encodeIfPresent(quality, forKey: .quality)
            try c.encodeIfPresent(lossless, forKey: .lossless)
            try c.encodeIfPresent(downscale, forKey: .downscale)
        }
    }

    public struct IncidentFrame: Encodable, Equatable {
        public let index: Int
        public let module: String?
        public let symbol: String?

        public let artifact: IncidentPolicy.FrameArtifact?

        public init(index: Int, module: String? = nil, symbol: String? = nil,
                    artifact: IncidentPolicy.FrameArtifact? = nil) {
            self.index = index
            self.module = IncidentFrameModule.isPathBearing(module)
                ? nil : IncidentPolicy.boundModule(module)
            self.symbol = IncidentPolicy.boundSymbol(symbol)
            self.artifact = artifact
        }

        private enum StackFrameKey: String, CodingKey {
            case index, module, symbol, offset, artifactKind, artifactIdentifier
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: StackFrameKey.self)
            try c.encode(index, forKey: .index)
            try c.encodeIfPresent(module, forKey: .module)
            try c.encodeIfPresent(symbol, forKey: .symbol)
            if let a = artifact {
                try c.encode(a.offset, forKey: .offset)
                try c.encode(a.kind, forKey: .artifactKind)
                try c.encode(a.identifier, forKey: .artifactIdentifier)
            }
        }
    }
}

public struct PrivacyPosture: Encodable, Equatable {
    public let level: PrivacyLevel
    public let maskText: Bool
    public let maskInputs: Bool
    public let maskAccessibilityLabels: Bool
    public let blockImages: Bool
    public let blockCameraSurfaces: Bool
    public let allowedViewCount: Int
    public let screenNeverRecord: Bool

    /// The default-on posture. Every mask on, nothing allow-listed.
    public static let strict = PrivacyPosture(level: .strict, maskText: true, maskInputs: true,
                                              maskAccessibilityLabels: true, blockImages: true,
                                              blockCameraSurfaces: true, allowedViewCount: 0,
                                              screenNeverRecord: false)

    public static let relaxed = PrivacyPosture(level: .relaxed, maskText: true, maskInputs: true,
                                               maskAccessibilityLabels: true, blockImages: true,
                                               blockCameraSurfaces: true, allowedViewCount: 0,
                                               screenNeverRecord: false)
}

public struct DeviceInfo: Encodable, Equatable {
    public let model: String?
    public let manufacturer: String?
    public let osName: String?
    public let osVersion: String?
    public let locale: String?
    public let timezone: String?
    public let screenWidth: Int?
    public let screenHeight: Int?
    public let pixelRatio: Double?
    public let orientation: MobileEvent.Orientation?
    public let isEmulator: Bool?
}

public enum ProtocolConstants {
    public static let version = "mobile-1.0.0"
    public static let platform = "ios"
    public static let sdkFamily = "tracescout-ios"

    /// Protocol compatibility identifier independent of the package release tag.
    /// From this one on, the position of a touch is a point in the window.
    public static let sdkVersion = "0.1.0-s2"
}
