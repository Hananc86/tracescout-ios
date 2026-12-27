import Foundation

public enum AppEventPolicy {
    public enum Bounds {
        public static let attributeMaxKeys = 20
        public static let nameMax = 64
        public static let attributeKeyMax = 64
        public static let attributeStringMax = 256
        public static let messageMax = 1024
        public static let errorTypeMax = 128
        public static let framesMax = 50
        public static let frameModuleMax = 128
        public static let frameSymbolMax = 256
        public static let frameFileMax = 128
        public static let artifactIdMax = 128
        public static let intMax = 2_147_483_647
        public static let eventBytesMax = 8192
    }

    /// Supported log levels.
    public enum LogLevel: String, CaseIterable, Encodable {
        case debug, info, warn, error
    }

    /// Supported error severities.
    public enum Severity: String, CaseIterable, Encodable {
        case warning, error
    }

    /// The closed `artifactKind` vocabulary of a frame.
    public enum ArtifactKind: String, CaseIterable, Encodable {
        case dsymUuid = "dsym_uuid"
        case r8MappingSha256 = "r8_mapping_sha256"
        case ndkBuildId = "ndk_build_id"
        case dartSymbolSha256 = "dart_symbol_sha256"
        case jsBundleDebugId = "js_bundle_debug_id"
    }

    public enum AttributeValue: Equatable, Encodable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case null

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .string(let s): try c.encode(s)
            case .number(let n): try c.encode(n)
            case .bool(let b): try c.encode(b)
            case .null: try c.encodeNil()
            }
        }
    }

    public struct Frame: Equatable, Encodable {
        public var index: Int
        public var module: String?
        public var symbol: String?
        public var address: String?
        public var offset: Int?
        public var file: String?
        public var line: Int?
        public var column: Int?
        public var artifactKind: ArtifactKind?
        public var artifactIdentifier: String?

        public init(index: Int, module: String? = nil, symbol: String? = nil,
                    address: String? = nil, offset: Int? = nil, file: String? = nil,
                    line: Int? = nil, column: Int? = nil,
                    artifactKind: ArtifactKind? = nil, artifactIdentifier: String? = nil) {
            self.index = index
            self.module = module
            self.symbol = symbol
            self.address = address
            self.offset = offset
            self.file = file
            self.line = line
            self.column = column
            self.artifactKind = artifactKind
            self.artifactIdentifier = artifactIdentifier
        }

        private enum K: String, CodingKey {
            case index, module, symbol, address, offset, file, line, column,
                 artifactKind, artifactIdentifier
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: K.self)
            try c.encode(index, forKey: .index)
            try c.encodeIfPresent(module, forKey: .module)
            try c.encodeIfPresent(symbol, forKey: .symbol)
            try c.encodeIfPresent(address, forKey: .address)
            try c.encodeIfPresent(offset, forKey: .offset)
            try c.encodeIfPresent(file, forKey: .file)
            try c.encodeIfPresent(line, forKey: .line)
            try c.encodeIfPresent(column, forKey: .column)
            try c.encodeIfPresent(artifactKind, forKey: .artifactKind)
            try c.encodeIfPresent(artifactIdentifier, forKey: .artifactIdentifier)
        }
    }

    public struct Refusal: Equatable, CustomStringConvertible {
        public let code: String
        public let field: String
        public var description: String { "\(code)(\(field))" }
    }

    public static func refusal(name: String,
                               attributes: [String: AttributeValue]?) -> Refusal? {
        if let r = checkAttributes(attributes) { return r }
        if !isEventName(name) { return Refusal(code: "custom_event_name_invalid", field: "name") }

        if textForbidden(name) { return Refusal(code: "app_event_text_forbidden", field: "name") }
        return sizeRefusal(CustomEventFields(name: name, attributes: attributes))
    }

    static func isEventName(_ s: String) -> Bool {
        func alpha(_ c: UInt16) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
        var n = 0
        for c in s.utf16 {
            n += 1
            if n > Bounds.nameMax { return false }
            let ok = n == 1 ? alpha(c)
                : alpha(c) || (c >= 0x30 && c <= 0x39) || c == 0x5F || c == 0x2E || c == 0x2D
            if !ok { return false }
        }
        return n > 0
    }

    /// Returns nil when the log fields are valid.
    public static func refusal(level: LogLevel, message: String,
                               attributes: [String: AttributeValue]?) -> Refusal? {
        if let r = checkAttributes(attributes) { return r }
        if let r = checkText(message, max: Bounds.messageMax, field: "message", singleLine: false) {
            return r
        }
        return sizeRefusal(LogFields(level: level, message: message, attributes: attributes))
    }

    /// Returns nil when the handled error fields are valid.
    public static func refusal(type: String, message: String?, severity: Severity?,
                               frames: [Frame]?,
                               attributes: [String: AttributeValue]?) -> Refusal? {
        if let r = checkAttributes(attributes) { return r }
        if !isErrorType(type) { return Refusal(code: "handled_error_type_invalid", field: "type") }

        if textForbidden(type) { return Refusal(code: "app_event_text_forbidden", field: "type") }
        if let m = message,
           let r = checkText(m, max: Bounds.messageMax, field: "message", singleLine: false) {
            return r
        }
        if let r = checkFrames(frames) { return r }
        return sizeRefusal(HandledErrorFields(type: type, message: message, severity: severity,
                                              frames: frames, attributes: attributes))
    }

    public static func screenRefusal(_ s: MobileEvent.ScreenIdentity) -> Refusal? {
        if s.screenId.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return Refusal(code: "app_event_text_invalid", field: "screen.screenId")
        }
        for (k, v) in [("screenId", s.screenId), ("name", s.name), ("navigationKey", s.navigationKey)] {
            if let v, textForbidden(v) {
                return Refusal(code: "app_event_text_forbidden", field: "screen.\(k)")
            }
        }
        return nil
    }

    struct CustomEventFields: Encodable {
        let name: String
        let attributes: [String: AttributeValue]?
        private enum K: String, CodingKey { case name, attributes }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: K.self)
            try c.encode(name, forKey: .name)
            try c.encodeIfPresent(attributes, forKey: .attributes)
        }
    }

    struct LogFields: Encodable {
        let level: LogLevel
        let message: String
        let attributes: [String: AttributeValue]?
        private enum K: String, CodingKey { case level, message, attributes }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: K.self)
            try c.encode(level, forKey: .level)
            try c.encode(message, forKey: .message)
            try c.encodeIfPresent(attributes, forKey: .attributes)
        }
    }

    struct HandledErrorFields: Encodable {
        let type: String
        let message: String?
        let severity: Severity?
        let frames: [Frame]?
        let attributes: [String: AttributeValue]?
        private enum K: String, CodingKey { case type, message, severity, frames, attributes }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: K.self)
            try c.encode(type, forKey: .type)
            try c.encodeIfPresent(message, forKey: .message)
            try c.encodeIfPresent(severity, forKey: .severity)
            try c.encodeIfPresent(frames, forKey: .frames)
            try c.encodeIfPresent(attributes, forKey: .attributes)
        }
    }

    static func sizeRefusal<T: Encodable>(_ fields: T) -> Refusal? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? enc.encode(fields), data.count <= Bounds.eventBytesMax else {
            return Refusal(code: "app_event_too_large", field: "event")
        }
        return nil
    }

    static func fitsLength(_ s: String, _ max: Int) -> Bool {
        var cp = 0
        var supp = 0
        for u in s.unicodeScalars {
            cp += 1
            if u.value > 0xFFFF { supp += 1 }
        }
        if supp == 0 { return cp <= max }
        if supp <= 16 { return cp <= max - 16 }
        return cp <= max / 2
    }

    static func hasControl(_ s: String, singleLine: Bool) -> Bool {
        for u in s.unicodeScalars {
            let v = u.value
            if v == 0x7F { return true }
            if v < 0x20 {
                if !singleLine, v == 0x09 || v == 0x0A { continue }
                return true
            }
        }
        return false
    }

    static func checkText(_ s: String, max: Int, field: String, singleLine: Bool) -> Refusal? {
        if s.isEmpty || !fitsLength(s, max) || hasControl(s, singleLine: singleLine) {
            return Refusal(code: "app_event_text_invalid", field: field)
        }
        if textForbidden(s) { return Refusal(code: "app_event_text_forbidden", field: field) }
        return nil
    }

    static let privacyRules: [(String, NSRegularExpression)] = {
        let wb = "(?<![A-Za-z0-9_])"
        let src: [(String, String)] = [
            ("email", "[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}"),

            ("emailAnyScript",
             "[^\\s@<>()\\[\\]{}\"'`,;:]+@[\\p{L}\\p{M}\\p{N}\\u200C\\u200D-]+(?:\\.[\\p{L}\\p{M}\\p{N}\\u200C\\u200D-]+)*\\.\\p{L}[\\p{L}\\p{M}\\u200C\\u200D]+"),
            ("jwt", wb + "eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\."),
            ("fileOrContentUrl", wb + "(?:[Ff][Ii][Ll][Ee]|[Cc][Oo][Nn][Tt][Ee][Nn][Tt])://"),
            ("urlWithQuery", wb + "[A-Za-z][A-Za-z0-9+.-]*://[^\\s?#]*\\?\\S"),
            ("opaqueUrlWithQuery", wb + "[A-Za-z][A-Za-z0-9+.-]*:[^\\s?#]*\\?\\S"),
            ("relativeUrlWithQuery", "\\?[^\\s#?]*=|/[^\\s?#]*\\?[^\\s#]|(?:^|\\s)\\?[^\\s?#]"),
            ("filesystemPath",
             "(?:^|[^A-Za-z0-9_.~/-])(?:/(?:Users|home|var|private|data|storage|sdcard|mnt|tmp|root|System|Library|Applications|opt|etc|Volumes)/|[A-Za-z]:[\\\\/])|\\\\\\\\[^\\\\\\s]+\\\\"),
        ]

        return src.map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }
    }()

    static func matchingRules(_ s: String) -> [String] {
        let r = NSRange(s.startIndex..., in: s)
        return privacyRules.filter { $0.1.firstMatch(in: s, range: r) != nil }.map { $0.0 }
    }

    static let producerOnlyRules: [(String, NSRegularExpression)] = {
        let wb = "(?<![A-Za-z0-9_])"
        let label = "[\\p{L}\\p{M}\\p{N}\\u200C\\u200D-]+"
        let dot = "[.\\u3002\\uFF0E\\uFF61]"

        let q = "(?:\\\\?[\"'`])?"

        let credStart = "(?:\\\\?[\"'`](?:\\\\/|[A-Za-z0-9._~+/=-])|\\\\/|[^\\s\"'`\\\\])"
        let src: [(String, String)] = [
            ("urlWithUserinfo", wb + "[A-Za-z][A-Za-z0-9+.-]*://[^\\s/?#@]+@"),
            ("fileUrlSingleSlash", wb + "[Ff][Ii][Ll][Ee]:/"),
            ("authorizationHeader",
             "(?i)" + wb + "(?:proxy-)?authorization" + q + "\\s*[:=]\\s*" + q + "(?:(?:bearer|basic|digest|token|bot|hawk|negotiate|ntlm|apikey|aws4-hmac-sha256)\\s+" + credStart + "\\S*|(?:[A-Za-z0-9._~+/=-]|\\\\/){16,})"),
            ("bearerCredential", "(?i)" + wb + "bearer\\s+" + q + "(?:[A-Za-z0-9._~+/-]|\\\\/){8,}=*"),
            ("emailAnyDot",
             "[^\\s@<>()\\[\\]{}\"'`,;:]+@" + label + "(?:" + dot + label + ")*"
                + dot + "\\p{L}[\\p{L}\\p{M}\\u200C\\u200D]+"),
        ]
        return src.map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }
    }()

    static func matchingProducerRules(_ s: String) -> [String] {
        let r = NSRange(s.startIndex..., in: s)
        return producerOnlyRules.filter { $0.1.firstMatch(in: s, range: r) != nil }.map { $0.0 }
    }

    public static func textForbidden(_ s: String) -> Bool {
        !matchingRules(s).isEmpty || !matchingProducerRules(s).isEmpty
    }

    static let forbiddenKeyParts = [
        "password", "passwd", "passcode", "secret", "token", "authorization", "cookie",
        "apikey", "accesskey", "privatekey", "ssn", "creditcard", "cardnumber", "cvv",
        "pwd", "passphrase", "jwt", "bearer", "credential", "sessionkey", "refreshkey", "signingkey",
    ]
    static let forbiddenKeyTokens: Set<String> = ["pin", "otp", "totp", "mfa", "cvc", "pass"]
    static let reservedKeyPrefixes = ["_ts", "tracescout"]

    static func isAsciiLetter(_ u: Unicode.Scalar) -> Bool {
        (u.value >= 0x41 && u.value <= 0x5A) || (u.value >= 0x61 && u.value <= 0x7A)
    }
    static func isAsciiDigit(_ u: Unicode.Scalar) -> Bool { u.value >= 0x30 && u.value <= 0x39 }
    static func isAsciiUpper(_ u: Unicode.Scalar) -> Bool { u.value >= 0x41 && u.value <= 0x5A }
    static func isAsciiLower(_ u: Unicode.Scalar) -> Bool { u.value >= 0x61 && u.value <= 0x7A }

    static func isAttributeKey(_ k: String) -> Bool {
        let s = Array(k.unicodeScalars)
        guard let f = s.first, isAsciiLetter(f) else { return false }
        return s.dropFirst().allSatisfy { isAsciiLetter($0) || isAsciiDigit($0) || "_.-".unicodeScalars.contains($0) }
    }

    static func keyForbidden(_ k: String) -> Bool {
        let lower = k.lowercased()
        let flat = lower.filter { $0 != "-" && $0 != "_" && $0 != "." }
        if forbiddenKeyParts.contains(where: { flat.contains($0) }) { return true }
        if keyTokens(k).contains(where: { forbiddenKeyTokens.contains($0) }) { return true }
        return reservedKeyPrefixes.contains(where: { lower.hasPrefix($0) })
    }

    static func keyTokens(_ k: String) -> [String] {
        func replace(_ s: String, _ p: String) -> String {
            let re = try! NSRegularExpression(pattern: p)
            return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                               withTemplate: "$1 $2")
        }
        let spaced = replace(replace(k, "([A-Z]+)([A-Z][a-z])"), "([a-z0-9])([A-Z])")
        return spaced.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" || $0 == "." })
            .map(String.init)
    }

    static func checkAttributes(_ raw: [String: AttributeValue]?) -> Refusal? {
        guard let raw else { return nil }
        if raw.count > Bounds.attributeMaxKeys {
            return Refusal(code: "app_event_attributes_too_many", field: "attributes")
        }

        for k in raw.keys.sorted() {
            if k.unicodeScalars.count > Bounds.attributeKeyMax || !isAttributeKey(k) {
                return Refusal(code: "app_event_attribute_key_invalid", field: "attributes")
            }

            if keyForbidden(k) || textForbidden(k) {
                return Refusal(code: "app_event_attribute_key_forbidden", field: "attributes")
            }
            switch raw[k]! {
            case .null, .bool:
                continue
            case .number(let n):
                if !n.isFinite {
                    return Refusal(code: "app_event_attribute_value_invalid", field: "attributes.\(k)")
                }
            case .string(let s):
                if s.isEmpty { continue }
                if let r = checkText(s, max: Bounds.attributeStringMax,
                                     field: "attributes.\(k)", singleLine: true) {
                    return r
                }
            }
        }
        return nil
    }

    static func isErrorType(_ t: String) -> Bool {
        var n = 0
        for u in t.unicodeScalars {
            n += 1
            if n > Bounds.errorTypeMax { return false }
            let ok = n == 1
                ? (isAsciiLetter(u) || u == "_" || u == "$")
                : (isAsciiLetter(u) || isAsciiDigit(u) || "_$.:<>+-".unicodeScalars.contains(u))
            if !ok { return false }
        }
        return n > 0
    }

    static func isFrameAddress(_ a: String) -> Bool {
        var n = 0
        for u in a.unicodeScalars {
            n += 1
            if n > 18 { return false }
            switch n {
            case 1: if u != "0" { return false }
            case 2: if u != "x" { return false }
            default:
                if !(isAsciiDigit(u) || (u.value >= 0x41 && u.value <= 0x46)
                     || (u.value >= 0x61 && u.value <= 0x66)) { return false }
            }
        }
        return n >= 3
    }

    static func checkFrames(_ frames: [Frame]?) -> Refusal? {
        guard let frames else { return nil }
        if frames.count > Bounds.framesMax {
            return Refusal(code: "handled_error_frames_invalid", field: "frames")
        }
        for (i, f) in frames.enumerated() {
            let at = "frames[\(i)]"
            if f.index < 0 || f.index >= Bounds.framesMax {
                return Refusal(code: "handled_error_frames_invalid", field: "\(at).index")
            }
            if let m = f.module,
               let r = checkText(m, max: Bounds.frameModuleMax, field: "\(at).module", singleLine: true) {
                return r
            }
            if let s = f.symbol,
               let r = checkText(s, max: Bounds.frameSymbolMax, field: "\(at).symbol", singleLine: true) {
                return r
            }
            if let file = f.file {
                if file.isEmpty || !fitsLength(file, Bounds.frameFileMax)
                    || file.contains("/") || file.contains("\\")
                    || hasControl(file, singleLine: true) {
                    return Refusal(code: "handled_error_frame_file_invalid", field: "\(at).file")
                }
                if textForbidden(file) {
                    return Refusal(code: "app_event_text_forbidden", field: "\(at).file")
                }
            }
            if let a = f.address, !isFrameAddress(a) {
                return Refusal(code: "handled_error_frames_invalid", field: "\(at).address")
            }
            for (k, v) in [("offset", f.offset), ("line", f.line), ("column", f.column)] {
                if let v, v < 0 || v > Bounds.intMax {
                    return Refusal(code: "handled_error_frames_invalid", field: "\(at).\(k)")
                }
            }
            if let id = f.artifactIdentifier {
                if let r = checkText(id, max: Bounds.artifactIdMax,
                                     field: "\(at).artifactIdentifier", singleLine: true) {
                    return r
                }
                if id.contains("/") || id.contains("\\") {
                    return Refusal(code: "app_event_text_forbidden", field: "\(at).artifactIdentifier")
                }
            }
        }
        return nil
    }
}
