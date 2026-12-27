import Foundation

public enum WireFormat {
    private static let canonical = try! NSRegularExpression(
        pattern: "^(0|[1-9][0-9]{0,19})$")

    public static func monotonicToWire(_ nanos: Int64) -> String {
        precondition(nanos >= 0, "monotonicNanos must be non-negative, got \(nanos)")
        return String(nanos)
    }

    /// Decodes a canonical Int64 value and rejects overflow.
    public static func monotonicFromWire(_ wire: String) -> Int64? {
        guard isCanonical(wire), let v = Int64(wire) else { return nil }
        return v
    }

    public static func isCanonical(_ wire: String) -> Bool {
        let range = NSRange(wire.startIndex..., in: wire)
        guard canonical.firstMatch(in: wire, range: range) != nil else { return false }

        return Int64(wire) != nil
    }
}
