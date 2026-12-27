import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum Identity {
    public static func newSessionId(wallMillis: Int64) -> String {
        "ts_\(wallMillis)_\(hex(randomBytes(6)))"
    }

    private static let crockford = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func newULID(wallMillis: Int64) -> String {
        var out = [Character](repeating: "0", count: 26)
        var t = UInt64(max(0, wallMillis)) & 0xFFFF_FFFF_FFFF
        for i in stride(from: 9, through: 0, by: -1) {
            out[i] = crockford[Int(t & 31)]
            t >>= 5
        }

        let r = randomBytes(10)
        var acc: UInt64 = 0
        var bits = 0
        var idx = 10
        for byte in r {
            acc = (acc << 8) | UInt64(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out[idx] = crockford[Int((acc >> UInt64(bits)) & 31)]
                idx += 1
            }
        }
        return String(out)
    }

    public static func newAnonymousId() -> String { UUID().uuidString.lowercased() }

    static func randomBytes(_ n: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: n)
        #if canImport(Security)
        if SecRandomCopyBytes(kSecRandomDefault, n, &b) == errSecSuccess { return b }
        #endif
        var g = SystemRandomNumberGenerator()
        for i in 0..<n { b[i] = UInt8.random(in: 0...255, using: &g) }
        return b
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// Storage used to retrieve and persist the anonymous identifier.
public protocol AnonymousIdStore {
    func load() -> String?
    func save(_ id: String)
}

public final class UserDefaultsAnonymousIdStore: AnonymousIdStore {
    public static let key = "com.tracescout.ios.anonymousId"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func load() -> String? {
        guard let v = defaults.string(forKey: Self.key), (1...64).contains(v.count) else { return nil }
        return v
    }
    public func save(_ id: String) { defaults.set(id, forKey: Self.key) }
}

public protocol CaptureClock {
    func wallMillis() -> Int64
    func monotonicNanos() -> Int64
}

public struct SystemCaptureClock: CaptureClock {
    public init() {}
    public func wallMillis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    public func monotonicNanos() -> Int64 {
        #if canImport(Darwin)
        return Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
        #else
        var ts = timespec()
        clock_gettime(CLOCK_BOOTTIME, &ts)
        return Int64(ts.tv_sec) * 1_000_000_000 + Int64(ts.tv_nsec)
        #endif
    }
}
