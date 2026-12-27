import Foundation

public enum IncidentPolicy {
    public static let crashClasses: [String] = [
        "java_uncaught",
        "kotlin_uncaught",
        "objc_nsexception",
        "swift_fatal",
        "mach_exception",
        "cpp_exception",
        "ndk_signal",
        "js_uncaught",
        "dart_uncaught",
        "oom",
        "watchdog_termination",
        "unknown",
    ]

    public static let hangKinds: [String] = ["anr", "app_hang", "watchdog_warning", "slow_frame_burst"]

    public static let maxFrames = 128

    /// `frames[].symbol` max length, from the schema.
    public static let maxSymbol = 400

    /// `frames[].module` max length, from the schema.
    public static let maxModule = 200

    public static let maxErrorId = 64

    /// `mobile_crash.type` max length, from the schema.
    public static let maxType = 200

    public static let maxThreadName = 128

    public static let maxScreenId = 64

    public static func iosCrashClass(_ seam: String?) -> String {
        seam == "nsexception" ? "objc_nsexception" : "unknown"
    }

    /// Hang type for the specified platform.
    public static func hangKindFor(_ platform: String?) -> String {
        switch platform {
        case "android": return "anr"
        case "ios": return "app_hang"
        default: return "anr"
        }
    }

    public static func hangIsEmittable(blockedMs: Double, thresholdMs: Double) -> Bool {
        guard blockedMs.isFinite, blockedMs > 0 else { return false }
        guard thresholdMs.isFinite, thresholdMs > 0 else { return false }
        return blockedMs >= thresholdMs
    }

    private static func bound(_ s: String?, _ max: Int) -> String? {
        guard let s = s, !s.isEmpty else { return nil }
        let scalars = s.unicodeScalars
        guard scalars.count > max else { return s }
        return String(String.UnicodeScalarView(scalars.prefix(max)))
    }

    /// Bound one `frames[].symbol` to the schema length. Nil for absent/empty.
    public static func boundSymbol(_ s: String?) -> String? { bound(s, maxSymbol) }

    /// Bound one `frames[].module` to the schema length. Nil for absent/empty.
    public static func boundModule(_ s: String?) -> String? { bound(s, maxModule) }

    /// Bound `mobile_crash.type` to the schema length. Nil for absent/empty.
    public static func boundType(_ s: String?) -> String? { bound(s, maxType) }

    public static func boundThreadName(_ s: String?) -> String? { bound(s, maxThreadName) }

    /// `emitted` frames and how many were `dropped` by the cap.
    public struct FramePlan: Equatable {
        public let emitted: Int
        public let dropped: Int
        public init(emitted: Int, dropped: Int) {
            self.emitted = emitted
            self.dropped = dropped
        }
    }

    public static func framePlan(captured: Int) -> FramePlan {
        let total = captured > 0 ? captured : 0
        let emitted = total > maxFrames ? maxFrames : total
        return FramePlan(emitted: emitted, dropped: total - emitted)
    }

    public struct FrameArtifact: Equatable {
        public let offset: UInt64
        public let kind: String
        public let identifier: String
    }

    public static func frameArtifact(offset: UInt64?, dsymUUID: String?,
                                     declared: MobileEvent.BuildIdentity?,
                                     textVMSize: UInt64?) -> FrameArtifact? {
        guard let offset, let raw = dsymUUID, let declared, let size = textVMSize,
              offset < size else { return nil }
        guard let canon = canonicalDsymUUID(raw) else { return nil }
        let mine = declared.nativeArtifacts.filter { $0.kind == "dsym_uuid" }
        guard mine.count == 1, mine[0].identifier == canon else { return nil }
        return FrameArtifact(offset: offset, kind: "dsym_uuid", identifier: canon)
    }

    static func canonicalDsymUUID(_ s: String) -> String? {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12],
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isHexDigit } }) else { return nil }
        let up = s.uppercased()
        return up == "00000000-0000-0000-0000-000000000000" ? nil : up
    }

    public static func callStackFrame(_ line: String) -> (module: String?, symbol: String?) {
        func isAddress(_ f: String) -> Bool {
            f.hasPrefix("0x") && f.count > 2 && f.dropFirst(2).allSatisfy { $0.isHexDigit }
        }
        let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let ai = fields.firstIndex(where: isAddress), ai >= 2, ai + 1 < fields.count else {
            let kept = fields.filter { !isAddress($0) }.joined(separator: " ")
            return (nil, kept.isEmpty ? nil : kept)
        }
        let module = fields[1..<ai].joined(separator: " ")
        var symbol = fields[(ai + 1)...].filter { !isAddress($0) }.joined(separator: " ")
        if let plus = symbol.range(of: " + ", options: .backwards) {
            let tail = symbol[plus.upperBound...]
            if !tail.isEmpty, tail.allSatisfy({ $0.isNumber }) {
                symbol = String(symbol[symbol.startIndex..<plus.lowerBound])
            }
        }
        return (module.isEmpty ? nil : module, symbol.isEmpty ? nil : symbol)
    }

    public static func hasDigits(_ s: String, atLeast n: Int) -> Bool {
        var count = 0
        for c in s.unicodeScalars where c.value >= 48 && c.value <= 57 {
            count += 1
            if count >= n { return true }
        }
        return false
    }
}
