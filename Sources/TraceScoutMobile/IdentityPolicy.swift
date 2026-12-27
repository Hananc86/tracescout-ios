import Foundation

public enum IdentityPolicy {
    public static let userIdMax = 256

    public enum Verdict: String {
        case accepted
        case blank
        case tooLong = "too_long"
        case notAString = "not_a_string"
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

    static let blankScalars: Set<UInt32> = [

        0x0009,
        0x000B,
        0x000C,
        0xFEFF,

        0x000A, 0x000D, 0x2028, 0x2029,

        0x0020, 0x00A0, 0x1680,
        0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005,
        0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
        0x202F, 0x205F, 0x3000,
    ]

    public static func isBlankIdentity(_ raw: String) -> Bool {
        for scalar in raw.unicodeScalars where !blankScalars.contains(scalar.value) {
            return false
        }
        return true
    }

    public static func userIdLength(_ raw: String) -> Int {
        raw.unicodeScalars.count
    }

    public static func classifyUserId(_ raw: String?) -> Decision {
        guard let raw else {
            return Decision(verdict: .notAString, value: nil, length: nil)
        }
        let length = userIdLength(raw)
        if isBlankIdentity(raw) {
            return Decision(verdict: .blank, value: nil, length: length)
        }
        if length > userIdMax {
            return Decision(verdict: .tooLong, value: nil, length: length)
        }
        return Decision(verdict: .accepted, value: raw, length: length)
    }

    /// Whether the user ID satisfies the identity policy.
    public static func userIdIsAcceptable(_ raw: String?) -> Bool {
        classifyUserId(raw).acceptable
    }
}
