import Foundation

public enum WebViewPageIdentity {
    public static let identityGlobal = "__tsRnNative"

    public static let segmentIdPattern = "^[A-Za-z0-9_-]{8,64}$"

    private static let segmentIdRegex = try! NSRegularExpression(pattern: segmentIdPattern)
    private static let originRegex = try! NSRegularExpression(
        pattern: "^https?://[a-z0-9.-]+(:[0-9]{1,5})?$")
    private static let localRegex = try! NSRegularExpression(
        pattern: "^https?://(localhost|127\\.0\\.0\\.1)(:[0-9]{1,5})?$")

    private static func fullMatch(_ re: NSRegularExpression, _ s: String) -> Bool {
        let r = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let m = re.firstMatch(in: s, options: [], range: r) else { return false }
        return m.range == r
    }

    /// Whether the segment identifier is valid.
    public static func isSegmentId(_ s: String?) -> Bool {
        guard let s = s else { return false }
        return fullMatch(segmentIdRegex, s)
    }

    public static func isSafeIdentityValue(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= 64 else { return false }
        return s.unicodeScalars.allSatisfy {
            ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z")
                || ($0 >= "0" && $0 <= "9") || $0 == "-" || $0 == "_"
        }
    }

    public static func normalizeOrigin(_ raw: String?) -> String? {
        guard let raw = raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        let lower = s.lowercased()
        if s == "*" || lower == "null" || lower == "about:blank" { return nil }
        if !fullMatch(originRegex, lower) { return nil }
        if lower.hasPrefix("http://") && !fullMatch(localRegex, lower) { return nil }
        guard let canonical = canonicalHostAndPort(lower) else { return nil }
        return canonicalizeDefaultPort(canonical)
    }

    static func canonicalHostAndPort(_ lower: String) -> String? {
        guard let schemeEnd = lower.range(of: "://") else { return nil }
        let scheme = lower[..<schemeEnd.upperBound]
        let rest = lower[schemeEnd.upperBound...]
        var host = Substring(rest)
        var portText: Substring? = nil
        if let colon = rest.lastIndex(of: ":") {
            host = rest[..<colon]
            portText = rest[rest.index(after: colon)...]
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }
        for label in labels {
            if label.isEmpty || label.hasPrefix("-") || label.hasSuffix("-") { return nil }
        }

        let last = labels[labels.count - 1]
        let lastIsNumeric = last.allSatisfy { $0.isASCII && $0.isNumber } || last.hasPrefix("0x")
        if lastIsNumeric {
            guard labels.count == 4 else { return nil }
            for label in labels {
                guard label.allSatisfy({ $0.isASCII && $0.isNumber }),
                      !(label.count > 1 && label.hasPrefix("0")),
                      let v = Int(label), v <= 255 else { return nil }
            }
        }
        var out = String(scheme) + String(host)
        if let p = portText {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(p), n >= 1, n <= 65535 else { return nil }
            out += ":" + String(n)
        }
        return out
    }

    static func normalizedOrigin(of url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host, !host.isEmpty else { return nil }
        return normalizeOrigin("\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? ""))
    }

    public static func canonicalizeDefaultPort(_ lower: String) -> String {
        if lower.hasPrefix("https://"), lower.hasSuffix(":443") {
            return String(lower.dropLast(4))
        }
        if lower.hasPrefix("http://"), lower.hasSuffix(":80") {
            return String(lower.dropLast(3))
        }
        return lower
    }

    public static func normalizePolicy(_ origins: [String]?) -> [String]? {
        guard let origins = origins else { return nil }
        var out: [String] = []
        for o in origins {
            guard let n = normalizeOrigin(o) else { return nil }
            if !out.contains(n) { out.append(n) }
        }
        return out
    }

    public enum Plan: Equatable {
        case inject(script: String, admitted: [String])

        /// Installation failed with the given reason.
        case refuse(String)
    }

    /// Refusal code for an unsupported page identity.
    public static let refusedUnsupported = "webview_capture_unsupported"
    public static let refusedNoAdmittedOrigins = "no_admitted_origins"
    public static let refusedSegmentInvalid = "segment_id_invalid"

    public static func plan(capabilitySupported: Bool,
                            policy: [String]?,
                            segmentId: String?) -> Plan {
        if !capabilitySupported { return .refuse(refusedUnsupported) }
        guard let admitted = normalizePolicy(policy), !admitted.isEmpty else {
            return .refuse(refusedNoAdmittedOrigins)
        }
        guard let id = segmentId, isSegmentId(id), isSafeIdentityValue(id) else {
            return .refuse(refusedSegmentInvalid)
        }
        guard let src = scriptSource(segmentId: id, policy: admitted) else {
            return .refuse(refusedSegmentInvalid)
        }
        return .inject(script: src, admitted: admitted)
    }

    public static func scriptSource(segmentId: String, policy: [String]?) -> String? {
        stampSource(segmentId: segmentId, policy: policy, restoring: false)
    }

    static let documentOriginGlobal = "__tsNativeDocumentOrigin"

    private static func stampSource(segmentId: String, policy: [String]?,
                                    restoring: Bool) -> String? {
        guard isSafeIdentityValue(segmentId) else { return nil }
        guard let admitted = normalizePolicy(policy), !admitted.isEmpty else { return nil }
        let originGate = admitted.map { "o===\"\($0)\"" }.joined(separator: "||")
        let documentOriginGate = restoring
            ? "if(window.\(documentOriginGlobal)!==o){return;}"
            : "if(window.origin!==o){return;}"
                + "Object.defineProperty(window,'\(documentOriginGlobal)',{value:o});"
        return "(function(){try{"
            + "if(window!==window.top){return;}"
            + "var o=window.location.origin;"
            + "if(!(\(originGate))){return;}"
            + documentOriginGate
            + "window.\(identityGlobal)=Object.freeze({segmentId:\"\(segmentId)\"});"
            + documentLifecycleSource
            + "}catch(e){}})();"
    }

    static let documentTokenGlobal = "__tsNativeDocumentToken"
    private static let documentLifecycleSource =
        "if(window.\(identityGlobal).segmentId!==undefined&&!window.\(documentTokenGlobal)){"
        + "var a=new Uint32Array(4);window.crypto.getRandomValues(a);var t='';"
        + "for(var i=0;i<4;i++){t+=('00000000'+a[i].toString(16)).slice(-8);}"
        + "Object.defineProperty(window,'\(documentTokenGlobal)',{value:t});"
        + "window.addEventListener('pagehide',function(){try{"
        + "window.\(identityGlobal)=undefined;}catch(e){}});"
        + "}"

    static func documentToken(readback: Any?) -> String? {
        parseReadback(readback)?.token
    }

    static func restoredScriptSource(segmentId: String, policy: [String]?,
                                     documentToken: String) -> String? {
        guard isSafeIdentityValue(documentToken),
              let stamp = stampSource(segmentId: segmentId, policy: policy, restoring: true) else { return nil }
        return "if(window.\(documentTokenGlobal)===\"\(documentToken)\"){" + stamp + "}"
    }

    static let withdrawSource =
        "(function(){try{if(window===window.top&&window.\(documentTokenGlobal)){"
        + "window.\(identityGlobal)=undefined;}}catch(e){}})();"

    public static func helloScriptSource(segmentId: String,
                                         handlerName: String) -> String? {
        guard isSafeIdentityValue(segmentId) else { return nil }
        guard isSafeHandlerName(handlerName) else { return nil }
        return "(function(){try{"
            + "if(window!==window.top){return;}"
            + "window.webkit.messageHandlers.\(handlerName)"
            + ".postMessage({segmentId:\"\(segmentId)\"});"
            + "}catch(e){}})();"
    }

    static let restoreKind = "ts_webview_restore"

    static func helloWithRestoreSignalSource(segmentId: String,
                                             handlerName: String,
                                             restoreHandlerName: String) -> String? {
        guard let hello = helloScriptSource(segmentId: segmentId,
                                            handlerName: handlerName) else { return nil }
        guard isSafeHandlerName(restoreHandlerName) else { return nil }
        return hello
            + "(function(){try{"
            + "if(window!==window.top){return;}"
            + "window.addEventListener(\"pageshow\",function(e){try{"
            + "if(e&&e.isTrusted===true&&e.persisted===true){"
            + "window.webkit.messageHandlers.\(restoreHandlerName).postMessage(0);"
            + "}}catch(x){}});"
            + "}catch(e){}})();"
    }

    static func revokeSource(segmentId: String, documentToken: String? = nil) -> String? {
        guard isSafeIdentityValue(segmentId) else { return nil }
        if let token = documentToken, !isSafeIdentityValue(token) { return nil }
        let documentGate = documentToken.map {
            "if(window.\(documentTokenGlobal)!==\"\($0)\"){return;}"
        } ?? ""
        return "(function(){try{"
            + "if(window!==window.top){return;}"
            + documentGate
            + "var g=window.\(identityGlobal);"
            + "if(g&&typeof g==='object'&&g.segmentId===\"\(segmentId)\"){"
            + "window.\(identityGlobal)=undefined;}"
            + "}catch(e){}})();"
    }

    public static func isSafeHandlerName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 64 else { return false }
        if let f = s.unicodeScalars.first, f >= "0", f <= "9" { return false }
        for u in s.unicodeScalars {
            let ok = (u >= "a" && u <= "z") || (u >= "A" && u <= "Z")
                || (u >= "0" && u <= "9") || u == "_"
            if !ok { return false }
        }
        return true
    }

    public enum CommittedOutcome: Equatable {
        /// The page contains the expected identifier.
        case told

        case conflict(seen: Bool)

        case notAdmitted

        /// The read-back did not answer in a usable shape.
        case unreadable
    }

    static let readbackOriginMax = 512
    static let readbackTokenLength = 32
    static let readbackValueMax = 64

    public static let readbackSource: String =
        "(function(){var o=null,v=null,t=null,x;"
        + "try{x=window.location.origin;"
        + "if(typeof x==='string'&&x.length<=\(readbackOriginMax)){o=x;}}catch(e){}"
        + "try{x=window.\(documentTokenGlobal);"
        + "if(typeof x==='string'&&x.length===\(readbackTokenLength)){t=x;}}catch(e){}"
        + "try{var g=window.\(identityGlobal);"
        + "if(g&&typeof g==='object'){var d=Object.getOwnPropertyDescriptor(g,'segmentId');"
        + "if(d&&('value' in d)){x=d.value;"
        + "if(typeof x==='string'&&x.length>=8&&x.length<=\(readbackValueMax)"
        + "&&/^[A-Za-z0-9_-]{8,64}$/.test(x)){v=x;}}}}catch(e){}"
        + "return [o,v,t];})();"

    struct Readback: Equatable {
        let origin: String
        let value: String?
        let token: String?
    }

    static func parseReadback(_ readback: Any?) -> Readback? {
        guard let items = readback as? [Any], items.count == 3 else { return nil }
        func field(_ x: Any, max: Int) -> String?? {
            if x is NSNull { return .some(nil) }
            guard let s = x as? String, s.utf16.count <= max else { return nil }
            return .some(s)
        }
        guard let o = field(items[0], max: readbackOriginMax), let origin = o,
              let v = field(items[1], max: readbackValueMax),
              let t = field(items[2], max: readbackTokenLength) else { return nil }
        if let v = v {
            guard v.utf16.count >= 8, isSegmentId(v) else { return nil }
        }
        if let t = t {
            guard t.utf16.count == readbackTokenLength,
                  t.unicodeScalars.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") })
            else { return nil }
        }
        return Readback(origin: origin, value: v, token: t)
    }

    public static func classify(readback: Any?, minted: String,
                                policy: [String]?) -> CommittedOutcome {
        guard let r = parseReadback(readback) else { return .unreadable }
        let origin = r.origin
        guard let admitted = normalizePolicy(policy),
              admitted.contains(origin) else { return .notAdmitted }
        let v = r.value
        if v == minted { return .told }
        return .conflict(seen: v != nil)
    }
}

public struct WebViewSegmentStamp: Equatable, Sendable {
    static let browserStatuses: Set<String> = ["enabled", "partial", "disabled", "unknown"]

    public let segmentId: String

    /// Native session active when the segment was admitted.
    public let nativeSessionId: String
    public let browserPrivacyStatus: String?

    init?(segmentId: String, nativeSessionId: String, browserPrivacyStatus: String? = nil) {
        guard WebViewPageIdentity.isSegmentId(segmentId), !nativeSessionId.isEmpty else { return nil }
        self.segmentId = segmentId
        self.nativeSessionId = nativeSessionId
        self.browserPrivacyStatus = browserPrivacyStatus.flatMap {
            Self.browserStatuses.contains($0) ? $0 : nil
        }
    }
}
