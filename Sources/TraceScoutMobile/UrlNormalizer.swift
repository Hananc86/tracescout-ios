import Foundation

public enum UrlNormalizer {
    public static let maxSegments = 10
    public static let maxSegmentLen = 48

    public struct Normalized: Equatable {
        public let host: String?
        public let routeTemplate: String?
        public let scheme: String?

        public var representable: Bool { host != nil }
        public static let none = Normalized(host: nil, routeTemplate: nil, scheme: nil)
    }

    private static func isHexString(_ s: String, min: Int) -> Bool {
        guard s.count >= min else { return false }
        return s.allSatisfy { $0.isHexDigit }
    }
    private static func isAllDigits(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isNumber && $0.isASCII }
    }
    private static func isUuid(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5 else { return false }
        let lens = [8, 4, 4, 4, 12]
        for (i, p) in parts.enumerated() where p.count != lens[i] || !p.allSatisfy({ $0.isHexDigit }) {
            return false
        }
        return true
    }

    private static func isName(_ s: String) -> Bool {
        guard let f = s.first, f.isLetter, f.isASCII else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
    }

    static func classify(_ seg: String) -> String? {
        if seg.isEmpty { return nil }

        if isUuid(seg) || isAllDigits(seg) || isHexString(seg, min: 24) { return ":id" }
        if seg.count > maxSegmentLen { return ":segment" }

        if seg.contains(where: { "@%=+;:".contains($0) }) { return ":segment" }
        if !isName(seg) { return ":segment" }

        let alnum = seg.filter { $0.isLetter || $0.isNumber }
        let digits = seg.filter { $0.isNumber }.count
        if alnum.count >= 4 && digits > 0 && digits * 2 >= alnum.count { return ":segment" }

        let dots = seg.split(separator: ".", omittingEmptySubsequences: false)
        if dots.count >= 3 && dots.allSatisfy({ $0.count >= 4 }) { return ":segment" }
        return seg
    }

    public static func normalize(_ raw: String?) -> Normalized {
        guard let raw = raw, !raw.isEmpty else { return .none }
        guard let schemeRange = raw.range(of: "://"),
              schemeRange.lowerBound != raw.startIndex else { return .none }
        let scheme = String(raw[raw.startIndex..<schemeRange.lowerBound]).lowercased()
        guard scheme == "http" || scheme == "https" else { return .none }

        var rest = String(raw[schemeRange.upperBound...])

        if let h = rest.firstIndex(of: "#") { rest = String(rest[rest.startIndex..<h]) }
        if let q = rest.firstIndex(of: "?") { rest = String(rest[rest.startIndex..<q]) }

        var authority = rest
        var path = "/"
        if let s = rest.firstIndex(of: "/") {
            authority = String(rest[rest.startIndex..<s])
            path = String(rest[s...])
        }

        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        let host = authority.lowercased()
        guard !host.isEmpty,
              host.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber
                                 || $0 == "." || $0 == "_" || $0 == ":" || $0 == "-")
              })
        else { return .none }

        let segs = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if segs.isEmpty { return Normalized(host: host, routeTemplate: "/", scheme: scheme) }
        if segs.count > maxSegments { return Normalized(host: host, routeTemplate: nil, scheme: scheme) }
        var out: [String] = []
        for s in segs {
            guard let c = classify(s) else {
                return Normalized(host: host, routeTemplate: nil, scheme: scheme)
            }
            out.append(c)
        }
        return Normalized(host: host, routeTemplate: "/" + out.joined(separator: "/"), scheme: scheme)
    }

    public static var longestPossibleRouteTemplate: Int { maxSegments * (1 + maxSegmentLen) }
}
