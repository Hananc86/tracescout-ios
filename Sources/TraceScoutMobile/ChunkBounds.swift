import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public enum ChunkBounds {
    public static let serverHardBodyLimitBytes: Int64 = 2 * 1024 * 1024

    public static let defaultBodyBudgetBytes: Int64 = 1_048_576

    /// Maximum number of events per batch.
    public static let maxRecordsPerChunk = 64

    public static let minBodyBudgetBytes: Int64 = 64 * 1024

    public static let envelopePunctuationBytes = 41
    public static let chunkIdBytes = 32

    /// Reason a record could not be delivered.
    public static let recordBodyTooLarge = "record_body_too_large"

    public static func envelopeOverheadBytes(sessionIdUtf8Len: Int) -> Int {
        envelopePunctuationBytes + chunkIdBytes + sessionIdUtf8Len
    }

    public static func bodyBytes(sessionIdUtf8Len: Int, recordSizes: [Int]) -> Int64 {
        var total = Int64(envelopeOverheadBytes(sessionIdUtf8Len: sessionIdUtf8Len))
        for s in recordSizes { total += Int64(s) }
        if recordSizes.count > 1 { total += Int64(recordSizes.count - 1) }
        return total
    }

    public static func boundedCount(sessionIdUtf8Len: Int,
                                    recordSizes: [Int],
                                    budgetBytes: Int64 = defaultBodyBudgetBytes,
                                    maxRecords: Int = maxRecordsPerChunk) -> Int {
        if recordSizes.isEmpty { return 0 }
        let cap = min(max(1, maxRecords), recordSizes.count)
        var running = Int64(envelopeOverheadBytes(sessionIdUtf8Len: sessionIdUtf8Len))
        var n = 0
        while n < cap {
            let next = running + Int64(recordSizes[n]) + (n > 0 ? 1 : 0)

            if n > 0 && next > budgetBytes { break }
            running = next
            n += 1
        }

        return n < 1 ? 1 : n
    }

    public static func headDeliverable(sessionIdUtf8Len: Int, firstRecordSize: Int) -> Bool {
        bodyBytes(sessionIdUtf8Len: sessionIdUtf8Len, recordSizes: [firstRecordSize])
            <= serverHardBodyLimitBytes
    }

    public struct Shrunk: Equatable {
        public let maxRecords: Int
        public let budgetBytes: Int64
    }

    public static func shrink(refusedRecordCount: Int,
                              refusedBodyBytes: Int64,
                              currentBudgetBytes: Int64) -> Shrunk {
        Shrunk(maxRecords: max(1, refusedRecordCount / 2),
               budgetBytes: max(minBodyBudgetBytes,
                                min(currentBudgetBytes, refusedBodyBytes) / 2))
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for b in SHA256.hash(data: data) {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
        #else

        fatalError("CryptoKit is required — this package targets Apple platforms only")
        #endif
    }
}

public struct QueuedRecord: Equatable {
    public let eventId: String
    public let eventType: String
    public let sessionId: String
    public let sequence: Int64

    public let monotonicNanos: String
    public let bytes: Data

    public let digest: String

    public init(eventId: String, eventType: String, sessionId: String,
                sequence: Int64, monotonicNanos: String, bytes: Data) {
        self.eventId = eventId; self.eventType = eventType; self.sessionId = sessionId
        self.sequence = sequence; self.monotonicNanos = monotonicNanos; self.bytes = bytes
        self.digest = ChunkBounds.sha256Hex(bytes)
    }

    public init(_ event: MobileEvent) throws {
        let data = try event.jsonData()
        self.init(eventId: event.eventId, eventType: event.eventType.rawValue,
                  sessionId: event.sessionId, sequence: Int64(event.sequence),
                  monotonicNanos: event.monotonicNanos, bytes: data)
    }
}

/// A contiguous, session-owned batch, identified by its own content.
public struct ChunkBatch: Equatable {
    public let sessionId: String
    public let chunkId: String
    public let firstSequence: String
    public let lastSequence: String
    public let records: [QueuedRecord]

    /// Digests used to confirm the queued records still match the uploaded batch.
    public let digests: [String]

    public init(sessionId: String, records: [QueuedRecord]) {
        let digests = records.map { $0.digest }
        let basis = sessionId + "|" + digests.joined(separator: "|")
        self.sessionId = sessionId
        self.digests = digests
        self.chunkId = String(ChunkBounds.sha256Hex(Data(basis.utf8)).prefix(32))
        self.records = records

        let seqs = records.map { $0.sequence }
        self.firstSequence = String(seqs.min() ?? 0)
        self.lastSequence = String(seqs.max() ?? 0)
    }

    public var bodyBytes: Int64 {
        ChunkBounds.bodyBytes(sessionIdUtf8Len: sessionId.utf8.count,
                              recordSizes: records.map { $0.bytes.count })
    }

    public func body() -> Data {
        var out = Data()
        out.append(Data("{\"sessionId\":\"\(sessionId)\",\"chunkId\":\"\(chunkId)\",\"events\":[".utf8))
        for (i, r) in records.enumerated() {
            if i > 0 { out.append(0x2C) }
            out.append(r.bytes)
        }
        out.append(Data("]}".utf8))
        return out
    }

    public func prefixStillMatches(_ head: [QueuedRecord]) -> Bool {
        guard head.count == digests.count else { return false }
        for (i, r) in head.enumerated() where r.digest != digests[i] { return false }
        return true
    }
}
