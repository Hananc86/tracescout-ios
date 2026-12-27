import Foundation

public enum WebViewMessageAdmission {
    public static let helloKind = "ts_webview_hello"
    public static let postureKind = "ts_webview_posture"

    public static let allowedKinds: Set<String> = [helloKind, postureKind]

    public static let allowedBodyKeys: Set<String> = [
        "segmentId", "level", "maskText", "maskInputs", "browserPrivacyStatus",
    ]

    public struct SenderIdentity: Hashable, Sendable {
        private let value: ObjectIdentifier
        public init(_ object: AnyObject) { self.value = ObjectIdentifier(object) }
    }

    public enum AdmittedView: Equatable, Sendable {
        case none
        case bound(SenderIdentity)
        case boundButGone
    }

    public final class Binding {
        private var identity: SenderIdentity?
        private weak var view: AnyObject?

        public init() {}

        @discardableResult
        public func bind(_ object: AnyObject) -> Bool {
            let candidate = SenderIdentity(object)
            if let identity {
                return identity == candidate && view === object
            }
            identity = candidate
            view = object
            return true
        }

        public var isBound: Bool { identity != nil }

        public var state: AdmittedView {
            guard let identity else { return .none }
            guard view != nil else { return .boundButGone }
            return .bound(identity)
        }
    }

    /// Reason a WebView message was refused.
    public enum Refusal: String, Equatable, CaseIterable, Sendable {
        /// Unknown handler name.
        case kindUnsupported = "kind_unsupported"

        case bodyNotDictionary = "body_not_dictionary"

        case senderNotAdmitted = "sender_not_admitted"

        case bridgeNotBound = "bridge_not_bound"

        /// The page addressed a segment the native side never opened.
        case segmentNotOpened = "segment_not_opened"

        case vocabularyNotClosed = "vocabulary_not_closed"
    }

    public struct Admitted: Equatable, Sendable {
        public let segmentId: String
        public let level: PrivacyLevel
        public let browserPrivacyStatus: String?
    }

    public enum Verdict: Equatable, Sendable {
        case admit(Admitted)
        case refuse(Refusal)
    }

    public static func decide(kind: String,
                             body: Any?,
                             expectedSegmentId: String,
                             sender: SenderIdentity?,
                             admitted: AdmittedView) -> Verdict {
        guard allowedKinds.contains(kind) else { return .refuse(.kindUnsupported) }

        guard let dict = body as? [String: Any] else { return .refuse(.bodyNotDictionary) }

        guard let sender else { return .refuse(.senderNotAdmitted) }
        switch admitted {
        case .none: return .refuse(.bridgeNotBound)
        case .boundButGone: return .refuse(.senderNotAdmitted)
        case .bound(let bound) where bound != sender: return .refuse(.senderNotAdmitted)
        case .bound: break
        }

        guard let claimed = dict["segmentId"] as? String,
              claimed == expectedSegmentId else { return .refuse(.segmentNotOpened) }

        guard Set(dict.keys).isSubset(of: allowedBodyKeys) else {
            return .refuse(.vocabularyNotClosed)
        }

        let level = PrivacyLevel(rawValue: (dict["level"] as? String) ?? "") ?? .unknown

        return .admit(Admitted(segmentId: claimed,
                               level: level,
                               browserPrivacyStatus: dict["browserPrivacyStatus"] as? String))
    }
}
