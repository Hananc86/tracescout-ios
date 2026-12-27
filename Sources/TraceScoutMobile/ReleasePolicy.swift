import Foundation

public enum ReleasePolicy {
    public static let releaseMax = 200

    public enum Verdict: String {
        case accepted
        case blank
        case tooLong = "too_long"
        case absent

        case notStorable = "not_storable"
    }

    public struct Decision: Equatable {
        public let verdict: Verdict
        public let value: String?
        public let length: Int?
        public var acceptable: Bool { verdict == .accepted }

        public init(verdict: Verdict, value: String?, length: Int?) {
            self.verdict = verdict
            self.value = value
            self.length = length
        }
    }

    public static func releaseLength(_ raw: String) -> Int {
        raw.unicodeScalars.count
    }

    public static func classify(_ candidate: String?) -> Decision {
        guard let candidate else { return Decision(verdict: .absent, value: nil, length: nil) }
        let length = releaseLength(candidate)

        if IdentityPolicy.isBlankIdentity(candidate) {
            return Decision(verdict: .blank, value: nil, length: length)
        }
        if length > releaseMax {
            return Decision(verdict: .tooLong, value: candidate, length: length)
        }
        if candidate.unicodeScalars.contains(where: { $0.value == 0 }) {
            return Decision(verdict: .notStorable, value: candidate, length: length)
        }
        return Decision(verdict: .accepted, value: candidate, length: length)
    }

    public static func wireValue(_ candidate: String?) -> String? {
        let d = classify(candidate)
        return d.acceptable ? d.value : nil
    }
}
