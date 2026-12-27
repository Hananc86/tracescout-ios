import Foundation

public struct InteractionGestureLifecycle {
    public enum SamplePhase: String, Equatable { case begin, move, end, cancel }

    public struct Sample: Equatable {
        public var phase: SamplePhase
        public var x: Double
        public var y: Double
        public var pointerCount: Int
        public var wallMillis: Int64
        public var monotonicNanos: Int64

        public var movedBeyondSlop: Bool

        public var screenId: String?
        public var screenNeverRecord: Bool
        public var textEntryActive: Bool
        public var fromContentWindow: Bool

        public var targetClass: InteractionPolicy.TargetClass
        public var positionTreatment: InteractionPolicy.PositionTreatment
        public var viewport: InteractionBounds.Viewport?
        public var targetRole: String?
        public var targetTestTag: String?

        public var onRedactedTarget: Bool

        public init(phase: SamplePhase,
                    x: Double = 0, y: Double = 0,
                    pointerCount: Int = 1,
                    wallMillis: Int64 = 0,
                    monotonicNanos: Int64 = 0,
                    movedBeyondSlop: Bool = false,
                    screenId: String? = nil,
                    screenNeverRecord: Bool = false,
                    textEntryActive: Bool = false,
                    fromContentWindow: Bool = false,
                    targetClass: InteractionPolicy.TargetClass = .unknown,
                    positionTreatment: InteractionPolicy.PositionTreatment = .redacted,
                    viewport: InteractionBounds.Viewport? = nil,
                    targetRole: String? = nil,
                    targetTestTag: String? = nil,
                    onRedactedTarget: Bool = true) {
            self.phase = phase
            self.x = x; self.y = y
            self.pointerCount = pointerCount
            self.wallMillis = wallMillis
            self.monotonicNanos = monotonicNanos
            self.movedBeyondSlop = movedBeyondSlop
            self.screenId = screenId
            self.screenNeverRecord = screenNeverRecord
            self.textEntryActive = textEntryActive
            self.fromContentWindow = fromContentWindow
            self.targetClass = targetClass
            self.positionTreatment = positionTreatment
            self.viewport = viewport
            self.targetRole = targetRole
            self.targetTestTag = targetTestTag
            self.onRedactedTarget = onRedactedTarget
        }
    }

    public struct Persist: Equatable {
        public let sample: Sample
        public let phase: MobileEvent.InteractionPhase

        public let gestureId: String
    }

    public enum Classification: String, Equatable { case tapCandidate, swipe, invalidated }

    public enum MoveSampling {
        public static let minIntervalMs: Int64 = 100
        public static let minDistancePoints: Double = 8

        public static func shouldPersist(sinceLastPersistedMs: Int64,
                                         distanceFromLastPersisted: Double) -> Bool {
            if sinceLastPersistedMs < 0 { return true }
            return sinceLastPersistedMs >= minIntervalMs
                || distanceFromLastPersisted >= minDistancePoints
        }
    }

    private struct Live {
        let gestureId: String
        let begin: Sample
        var classification: Classification

        var lastPersistedMs: Int64
        var lastPersistedX: Double
        var lastPersistedY: Double

        var coordinateAuthority: InteractionPolicy.PositionTreatment
    }

    private var live: Live?
    private let newGestureId: () -> String

    public init(newGestureId: @escaping () -> String = InteractionGestureLifecycle.defaultGestureId) {
        self.newGestureId = newGestureId
    }

    public static func defaultGestureId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    public var currentClassification: Classification? { live?.classification }
    public var currentGestureId: String? { live?.gestureId }

    private static func authority(_ s: Sample) -> String {
        [s.screenId ?? "",
         String(s.screenNeverRecord),
         String(s.textEntryActive),
         String(s.fromContentWindow)].joined(separator: "|")
    }

    private static func rank(_ t: InteractionPolicy.PositionTreatment) -> Int {
        switch t {
        case .allowed: return 0
        case .redacted: return 1
        case .blocked: return 2
        }
    }

    private static func strongest(_ a: InteractionPolicy.PositionTreatment,
                                  _ b: InteractionPolicy.PositionTreatment)
    -> InteractionPolicy.PositionTreatment {
        rank(a) >= rank(b) ? a : b
    }

    private static func withAuthority(_ s: Sample,
                                      _ a: InteractionPolicy.PositionTreatment) -> Sample {
        guard a != s.positionTreatment else { return s }
        var copy = s
        copy.positionTreatment = a
        return copy
    }

    private static func closing(_ s: Sample, _ l: Live,
                                _ a: InteractionPolicy.PositionTreatment) -> Sample {
        var copy = withAuthority(s, a)
        copy.pointerCount = l.begin.pointerCount
        return copy
    }

    private static func shouldPersistMove(_ s: Sample, _ l: Live) -> Bool {
        let dx = s.x - l.lastPersistedX, dy = s.y - l.lastPersistedY
        return MoveSampling.shouldPersist(
            sinceLastPersistedMs: l.lastPersistedMs < 0 ? -1 : s.wallMillis - l.lastPersistedMs,
            distanceFromLastPersisted: (dx * dx + dy * dy).squareRoot())
    }

    public mutating func observe(_ s: Sample) -> [Persist] {
        switch s.phase {
        case .begin:

            guard s.pointerCount == 1 else {
                guard var l = live else { return [] }
                let wasSwipe = l.classification == .swipe
                l.classification = .invalidated
                live = l
                guard wasSwipe, Self.authority(l.begin) == Self.authority(s) else { return [] }
                let a = Self.strongest(l.coordinateAuthority, s.positionTreatment)
                return [Persist(sample: Self.closing(s, l, a), phase: .cancel,
                                gestureId: l.gestureId)]
            }

            guard live?.classification != .swipe else { return [] }
            var l = Live(gestureId: newGestureId(), begin: s,
                         classification: .tapCandidate,
                         lastPersistedMs: -1, lastPersistedX: s.x, lastPersistedY: s.y,
                         coordinateAuthority: s.positionTreatment)

            guard s.movedBeyondSlop else {
                live = l

                return []
            }
            l.classification = .swipe

            l.lastPersistedMs = s.wallMillis
            l.lastPersistedX = s.x
            l.lastPersistedY = s.y
            live = l
            return [Persist(sample: Self.withAuthority(s, l.coordinateAuthority),
                            phase: .begin, gestureId: l.gestureId)]

        case .move:
            guard var l = live else { return [] }

            if s.pointerCount != 1 {
                let wasSwipe = l.classification == .swipe
                l.classification = .invalidated
                live = l
                guard wasSwipe, Self.authority(l.begin) == Self.authority(s) else { return [] }
                let a = Self.strongest(l.coordinateAuthority, s.positionTreatment)
                return [Persist(sample: Self.closing(s, l, a), phase: .cancel,
                                gestureId: l.gestureId)]
            }
            switch l.classification {
            case .invalidated:
                return []

            case .tapCandidate:

                guard Self.authority(l.begin) == Self.authority(s) else {
                    l.classification = .invalidated; live = l; return []
                }

                l.coordinateAuthority = Self.strongest(l.coordinateAuthority, s.positionTreatment)
                guard s.movedBeyondSlop else { live = l; return [] }
                l.classification = .swipe

                var out = [Persist(sample: Self.withAuthority(l.begin, l.coordinateAuthority),
                                   phase: .begin, gestureId: l.gestureId)]

                l.lastPersistedMs = l.begin.wallMillis
                l.lastPersistedX = l.begin.x
                l.lastPersistedY = l.begin.y
                l.coordinateAuthority = Self.strongest(l.coordinateAuthority, s.positionTreatment)
                if Self.shouldPersistMove(s, l) {
                    out.append(Persist(sample: Self.withAuthority(s, l.coordinateAuthority),
                                       phase: .move, gestureId: l.gestureId))
                    l.lastPersistedMs = s.wallMillis; l.lastPersistedX = s.x; l.lastPersistedY = s.y
                }
                live = l
                return out

            case .swipe:

                guard Self.authority(l.begin) == Self.authority(s) else {
                    l.classification = .invalidated; live = l; return []
                }
                l.coordinateAuthority = Self.strongest(l.coordinateAuthority, s.positionTreatment)
                guard Self.shouldPersistMove(s, l) else { live = l; return [] }
                l.lastPersistedMs = s.wallMillis; l.lastPersistedX = s.x; l.lastPersistedY = s.y
                live = l
                return [Persist(sample: Self.withAuthority(s, l.coordinateAuthority),
                                phase: .move, gestureId: l.gestureId)]
            }

        case .end, .cancel:
            guard let l = live else {
                return []
            }
            live = nil
            switch l.classification {
            case .invalidated:
                return []
            case .swipe:

                guard Self.authority(l.begin) == Self.authority(s) else { return [] }
                let a = Self.strongest(l.coordinateAuthority, s.positionTreatment)

                let wire: MobileEvent.InteractionPhase
                switch s.phase {
                case .end: wire = .end
                case .cancel: wire = .cancel

                case .begin, .move: return []
                }
                return [Persist(sample: Self.closing(s, l, a),
                                phase: wire,
                                gestureId: l.gestureId)]
            case .tapCandidate:

                return []
            }
        }
    }

    /// Drop any in-flight gesture. Used when the observer is detached or the
    /// surface remounts, so a new touch can never inherit a stale begin.
    public mutating func reset() { live = nil }
}
