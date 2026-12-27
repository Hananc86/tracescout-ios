import Foundation

public enum ResponseAction: String, Equatable {
    case success, retry, terminal
}

public enum TerminalDisposition: String, Equatable {
    case retainAuth

    case parkProducer

    /// The session the batch belongs to is not (yet) known server-side.
    case retainSessionPrecondition

    /// The server has disabled a capability.
    case retainFeatureGate

    case resliceBatch

    case quarantinePrefix
}

public enum TransportPolicy {
    public static let producerUnsupportedCodes: Set<String> = [
        "unknown_sdk_family", "unsupported_sdk_version",
    ]

    public static let sessionPreconditionCodes: Set<String> = [
        "session_not_found", "session_precondition_missing",
    ]

    /// The server has disabled a capability.
    public static let featureGateCodes: Set<String> = ["network_capture_disabled"]

    /// Reduce the batch size before retrying.
    public static let resliceCodes: Set<String> = ["too_many_events", "chunk_too_large"]

    public static let clientRefusalCodes: Set<String> = ["insecure_transport"]

    public static let alwaysExcludedHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "set-cookie",
        "x-api-key", "x-auth-token", "x-ingest-key",
    ]

    public static func classifyResponse(status: Int, retriable: Bool = false) -> ResponseAction {
        if (200...299).contains(status) { return .success }
        if status == 408 || status == 429 { return .retry }
        if status == 503 && retriable { return .retry }
        if (400...499).contains(status) { return .terminal }
        return .retry
    }

    public static func terminalDisposition(status: Int, code: String?) -> TerminalDisposition {
        if status == 401 || status == 403 { return .retainAuth }
        if let c = code, clientRefusalCodes.contains(c) { return .retainAuth }
        if status == 413 { return .resliceBatch }
        if let c = code {
            if resliceCodes.contains(c) { return .resliceBatch }
            if producerUnsupportedCodes.contains(c) { return .parkProducer }
            if featureGateCodes.contains(c) { return .retainFeatureGate }
            if sessionPreconditionCodes.contains(c) { return .retainSessionPrecondition }
        }
        if status == 404 { return .retainSessionPrecondition }
        return .quarantinePrefix
    }

    public static func backoffMillis(attempt: Int,
                                     baseMs: Int64 = 1_000,
                                     factor: Double = 2.0,
                                     ceilingMs: Int64 = 300_000) -> Int64 {
        if attempt < 1 { return 0 }
        let raw = Double(baseMs) * pow(factor, Double(attempt - 1))
        if raw.isNaN { return ceilingMs }
        if raw >= Double(ceilingMs) { return ceilingMs }
        return Int64(raw)
    }
}

public struct MobileAck: Equatable {
    public static let version = "mobile-ack-1"
    public static let accepted = "accepted"
    public static let duplicate = "duplicate"

    public let version: String
    public let state: String
    public let sessionId: String
    public let chunkId: String

    public let firstSequence: String
    public let lastSequence: String
    public let recordCount: Int
    public let contentSha256: String

    public var committed: Bool {
        version == MobileAck.version
            && (state == MobileAck.accepted || state == MobileAck.duplicate)
    }

    static let canonicalSeq = "^(0|[1-9][0-9]{0,18})$"
    static let sha256Hex = "^[0-9a-f]{64}$"

    static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    static func strictInt(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber else { return nil }
        #if canImport(Darwin)
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
        #else

        if n.objCType.pointee == 0x63   { return nil }
        #endif

        guard Double(n.intValue) == n.doubleValue else { return nil }
        return n.intValue
    }

    public static func parse(_ body: Data) -> MobileAck? {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let a = root["ack"] as? [String: Any],
              let version = a["version"] as? String, version == Self.version,
              let state = a["state"] as? String, state == accepted || state == duplicate,
              let sessionId = a["sessionId"] as? String, !sessionId.isEmpty,
              let chunkId = a["chunkId"] as? String, !chunkId.isEmpty,
              let first = a["firstSequence"] as? String, matches(first, canonicalSeq),
              let last = a["lastSequence"] as? String, matches(last, canonicalSeq),
              let count = strictInt(a["recordCount"]), count > 0,
              let sha = a["contentSha256"] as? String, matches(sha, sha256Hex)
        else { return nil }
        return MobileAck(version: version, state: state, sessionId: sessionId, chunkId: chunkId,
                         firstSequence: first, lastSequence: last,
                         recordCount: count, contentSha256: sha)
    }

    public func describes(_ batch: ChunkBatch) -> Bool {
        committed
            && sessionId == batch.sessionId
            && chunkId == batch.chunkId
            && recordCount == batch.records.count
            && firstSequence == batch.firstSequence
            && lastSequence == batch.lastSequence
    }
}

public struct UploadOutcome: Equatable {
    public let action: ResponseAction
    public let status: Int

    public let code: String?

    /// Nil whenever the response carried no complete `mobile-ack-1`.
    public let ack: MobileAck?

    public init(action: ResponseAction, status: Int, code: String? = nil, ack: MobileAck? = nil) {
        self.action = action; self.status = status; self.code = code; self.ack = ack
    }
}
