import Foundation

public enum Identify {
    /// No `start()` has been made, or the session has already ended.
    public static let refusedNoSession = "no_session"

    public static let refusedBlank = "blank"

    public static let refusedTooLong = "too_long"

    public static let refusedNotAString = "not_a_string"

    public static let refusedInternalError = "internal_error"

    /// Outcome of an identity update.
    public enum Decision: Equatable {
        case applied(length: Int)

        /// No changes were applied. The reason contains a code without user data.
        case refused(reason: String)
    }

    public static func refusalWord(_ verdict: IdentityPolicy.Verdict) -> String? {
        switch verdict {
        case .blank: return refusedBlank
        case .tooLong: return refusedTooLong
        case .notAString: return refusedNotAString
        case .accepted: return nil
        }
    }
}
