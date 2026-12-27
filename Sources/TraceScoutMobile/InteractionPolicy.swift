import Foundation

public enum InteractionPolicy {
    public enum TargetClass: String, CaseIterable {
        case safe, redacted, editable, secure, unknown
    }

    public enum PositionTreatment: String {
        case blocked, redacted, allowed
    }

    public enum Outcome: String {
        case emitPositional = "emit_positional"
        case emitRedacted   = "emit_redacted"
        case suppress
    }

    public static let coordinateSpace = "logical_viewport"

    public static let positionToken = "ts-position-safe"

    public static func parseDeclarationTokens(_ identifier: String?) -> Set<String> {
        Set((identifier ?? "")
            .split(whereSeparator: { $0 == " " || $0 == "," })
            .map(String.init))
    }

    public static let positionalFields = ["interaction", "gestureId", "phase", "x", "y",
                                          "pointerCount", "targetRole", "targetTestTag",
                                          "onRedactedTarget"]
    public static let redactedFields = ["interaction", "gestureId", "phase", "onRedactedTarget"]

    public static let forbiddenFields = ["text", "value", "targetText", "targetValue", "label",
                                         "contentDescription", "keyCode", "key", "character",
                                         "inputText"]

    public static let suppressReasons = ["not_content_window", "never_record",
                                         "text_entry_active", "editable_target",
                                         "secure_target", "unsupported_gesture"]

    public struct Context {
        public var fromContentWindow: Bool
        public var screenNeverRecord: Bool
        public var textEntryActive: Bool
        public var targetClass: TargetClass
        public var isTap: Bool
        public var pointerCount: Int
        public var positionTreatment: PositionTreatment

        public var isSwipe: Bool

        public init(fromContentWindow: Bool = false,
                    screenNeverRecord: Bool = false,
                    textEntryActive: Bool = false,
                    targetClass: TargetClass = .unknown,
                    isTap: Bool = false,
                    pointerCount: Int = 0,
                    positionTreatment: PositionTreatment = .redacted,
                    isSwipe: Bool = false) {
            self.isSwipe = isSwipe
            self.fromContentWindow = fromContentWindow
            self.screenNeverRecord = screenNeverRecord
            self.textEntryActive = textEntryActive
            self.targetClass = targetClass
            self.isTap = isTap
            self.pointerCount = pointerCount
            self.positionTreatment = positionTreatment
        }
    }

    public struct Decision: Equatable {
        public let outcome: Outcome
        public let reason: String?
        public let fields: [String]
        public let includeCoordinates: Bool
        public let coordinateSpace: String?
    }

    private static func none(_ reason: String) -> Decision {
        Decision(outcome: .suppress, reason: reason, fields: [],
                 includeCoordinates: false, coordinateSpace: nil)
    }

    public static func isPositionDeclared(_ identifier: String?) -> Bool {
        guard let s = identifier, !s.isEmpty else { return false }
        return parseDeclarationTokens(s).contains(positionToken)
    }

    public static func resolvePositionTreatment(declaredOnThisNode: Bool,
                                                contentTreatment: String?,
                                                inBlockedContext: Bool) -> PositionTreatment {
        if inBlockedContext { return .blocked }
        if contentTreatment == "blocked" { return .blocked }
        return declaredOnThisNode ? .allowed : .redacted
    }

    public static func decide(_ c: Context) -> Decision {
        if c.fromContentWindow != true { return none("not_content_window") }
        if c.screenNeverRecord == true { return none("never_record") }

        if c.textEntryActive == true { return none("text_entry_active") }
        if c.targetClass == .secure { return none("secure_target") }
        if c.targetClass == .editable { return none("editable_target") }

        let classes = (c.isTap ? 1 : 0) + (c.isSwipe ? 1 : 0)
        if classes != 1 || c.pointerCount != 1 { return none("unsupported_gesture") }

        if c.positionTreatment == .allowed {
            return Decision(outcome: .emitPositional, reason: nil,
                            fields: positionalFields,
                            includeCoordinates: true, coordinateSpace: coordinateSpace)
        }

        return Decision(outcome: .emitRedacted, reason: nil,
                        fields: redactedFields,
                        includeCoordinates: false, coordinateSpace: nil)
    }

    public static func mayRenderPulse(onRedactedTarget: Bool, x: Double?, y: Double?) -> Bool {
        if onRedactedTarget { return false }
        guard let x, let y else { return false }
        return x.isFinite && y.isFinite
    }
}
