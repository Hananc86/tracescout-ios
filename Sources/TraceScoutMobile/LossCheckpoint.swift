import Foundation

struct LossCheckpointClaim: Equatable {
    enum Kind: String { case delivery = "DELIVERY", metadataOnly = "METADATA_ONLY" }
    let checkpointId: String
    let kind: Kind
    let sessionId: String

    let firstSequence: Int64?
    let throughSequence: Int64

    let counts: [String: Int]
    let terminal: Bool

    init(kind: Kind, sessionId: String, firstSequence: Int64?, throughSequence: Int64,
         counts: [String: Int], terminal: Bool) {
        self.kind = kind; self.sessionId = sessionId
        self.firstSequence = firstSequence; self.throughSequence = throughSequence
        self.counts = counts; self.terminal = terminal
        let basis = ([kind.rawValue, sessionId, firstSequence.map { String($0) } ?? "-",
                      String(throughSequence), terminal ? "1" : "0"]
            + LossFamilies.all.map { String(counts[$0] ?? 0) }).joined(separator: "|")
        self.checkpointId = String(ChunkBounds.sha256Hex(Data(basis.utf8)).prefix(32))
    }

    func document() -> String {
        let c = LossFamilies.all.map { "\"\($0)\":\(counts[$0] ?? 0)" }.joined(separator: ",")
        return "{\"lossAccountingVersion\":1,\"sessionId\":\"\(sessionId)\",\"terminal\":\(terminal),"
            + "\"counts\":{\(c)},\"throughSequence\":\"\(throughSequence)\"}"
    }

    func rides(_ batch: ChunkBatch) -> Bool {
        kind == .delivery && sessionId == batch.sessionId
            && firstSequence.map { String($0) } == batch.firstSequence
            && String(throughSequence) == batch.lastSequence
    }
}

struct LostRun: Equatable {
    var first: Int64
    var last: Int64
    let family: String
    let cause: String
    var count: Int { Int(last - first + 1) }
}

struct LossCheckpointAck: Equatable {
    static let protocolName = "loss-checkpoint-ack-1"
    let state: String
    let sessionId: String
    let throughSequence: Int64
    let counts: [String: Int]
    let terminal: Bool

    static func parse(_ body: Data) -> LossCheckpointAck? {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let a = root["lossCheckpointAck"] as? [String: Any],
              a["protocol"] as? String == protocolName,
              MobileAck.strictInt(a["lossAccountingVersion"]) == 1,
              let state = a["state"] as? String, state == "accepted" || state == "duplicate",
              let sid = a["sessionId"] as? String, !sid.isEmpty,
              let through = canonicalSequence(a["acceptedThroughSequence"]),
              let counts = exactCounts(a["acceptedCounts"]),
              let terminal = strictBool(a["terminal"])
        else { return nil }
        return LossCheckpointAck(state: state, sessionId: sid, throughSequence: through,
                                 counts: counts, terminal: terminal)
    }

    static func canonicalSequence(_ raw: Any?) -> Int64? {
        guard let s = raw as? String, let n = Int64(s), n >= 0, String(n) == s else { return nil }
        return n
    }

    static func exactCounts(_ raw: Any?) -> [String: Int]? {
        guard let o = raw as? [String: Any], Set(o.keys) == Set(LossFamilies.all) else { return nil }
        var out: [String: Int] = [:]
        for (k, v) in o {
            guard let n = MobileAck.strictInt(v), n >= 0 else { return nil }
            out[k] = n
        }
        return out
    }

    static func strictBool(_ raw: Any?) -> Bool? {
        guard let n = raw as? NSNumber, n.objCType.pointee == 0x63 else { return nil }
        return n.boolValue
    }
}

struct LossSessionState: Equatable {
    enum Refusal: String { case malformedInterval = "malformed_interval"
        case notAfterAuthority = "not_after_authority", intervalMismatch = "interval_mismatch" }
    enum Settlement: Equatable { case settled, duplicate, stale, mismatch }

    static let maxRuns = 1_024

    var acknowledgedThrough: Int64 = -1
    var acknowledgedCounts: [String: Int] = LossSessionState.zeroCounts
    var acknowledgedTerminal = false
    var terminalRequested = false

    var highWater: Int64 = -1

    var highWaterUnknown = false

    var sentUnclaimedThrough: Int64?

    var passedHeldRecord = false
    var pending: LossCheckpointClaim?
    var lastAcknowledgedId: String?
    var disabled: String?

    var lost: [LostRun] = []

    var projectId: String?

    static let zeroCounts = Dictionary(uniqueKeysWithValues: LossFamilies.all.map { ($0, 0) })

    var isDefault: Bool {
        acknowledgedThrough < 0 && !terminalRequested && !passedHeldRecord && sentUnclaimedThrough == nil && pending == nil && disabled == nil && lost.isEmpty
    }

    var holdsPending: Bool { highWaterUnknown && pending?.terminal == true }

    mutating func disable(_ why: String) { if disabled == nil { disabled = why } }

    mutating func end(at e: Int64) {
        let seen = [highWater, acknowledgedThrough, sentUnclaimedThrough ?? -1, pending?.throughSequence ?? -1].max()!
        let final = [pending?.terminal == true ? pending?.throughSequence : nil,
                     acknowledgedTerminal ? acknowledgedThrough : nil,
                     terminalRequested && !highWaterUnknown ? highWater : nil].compactMap { $0 }
        if seen > e || final.contains(where: { $0 < e }) { disable("sequence_after_end") }
        terminalRequested = true
        highWaterUnknown = false
        highWater = max(highWater, e)
    }

    func isLost(_ seq: Int64) -> Bool { lost.contains { $0.first <= seq && seq <= $0.last } }

    mutating func lose(_ seq: Int64, family: String?, cause: String) {
        guard disabled == nil, seq > acknowledgedThrough else { return }
        guard seq >= 0, seq < Int64.max else { disable("sequence_out_of_range"); return }
        highWater = max(highWater, seq)
        if acknowledgedTerminal { disable("loss_after_terminal"); return }
        if let p = pending, seq <= p.throughSequence { disable("lost_under_claim"); return }

        if passedHeldRecord { return }
        if let u = sentUnclaimedThrough, seq <= u { disable("lost_after_unclaimed_send"); return }
        guard let family = family else { disable("loss_family_unknown"); return }
        if isLost(seq) { return }
        let at = lost.firstIndex { $0.first > seq } ?? lost.count
        if at > 0, lost[at - 1].last == seq - 1, lost[at - 1].family == family, lost[at - 1].cause == cause {
            lost[at - 1].last = seq
            if at < lost.count, lost[at].first == seq + 1, lost[at].family == family, lost[at].cause == cause {
                lost[at - 1].last = lost[at].last
                lost.remove(at: at)
            }
        } else if at < lost.count, lost[at].first == seq + 1, lost[at].family == family, lost[at].cause == cause {
            lost[at].first = seq
        } else {
            lost.insert(LostRun(first: seq, last: seq, family: family, cause: cause), at: at)
        }
        if lost.count > Self.maxRuns { lost = []; disable("loss_record_full") }
    }

    mutating func withdraw(_ seq: Int64) {
        guard let i = lost.firstIndex(where: { $0.first <= seq && seq <= $0.last }) else { return }
        let r = lost.remove(at: i)
        if r.last > seq { lost.insert(LostRun(first: seq + 1, last: r.last, family: r.family, cause: r.cause), at: i) }
        if r.first < seq { lost.insert(LostRun(first: r.first, last: seq - 1, family: r.family, cause: r.cause), at: i) }
        if lost.count > Self.maxRuns { lost = []; disable("loss_record_full") }
    }

    func claim(sessionId: String, first: Int64, last: Int64) -> Result<LossCheckpointClaim, RefusalError> {
        if first < 0 || last < first { return .failure(RefusalError(.malformedInterval)) }
        if first <= acknowledgedThrough { return .failure(RefusalError(.notAfterAuthority)) }
        var counts = acknowledgedCounts
        var declared: Int64 = 0
        for r in lost where r.first <= last {
            guard r.last < first else { return .failure(RefusalError(.intervalMismatch)) }
            let n = r.last - r.first + 1
            declared += n
            counts[r.family, default: 0] += Int(n)
        }
        guard declared == first - (acknowledgedThrough + 1) else { return .failure(RefusalError(.intervalMismatch)) }
        return .success(LossCheckpointClaim(kind: .delivery, sessionId: sessionId, firstSequence: first,
                                            throughSequence: last, counts: counts,
                                            terminal: terminalRequested && !highWaterUnknown && last >= highWater))
    }

    struct RefusalError: Error { let reason: Refusal; init(_ r: Refusal) { reason = r } }

    func finalityClaim(sessionId: String) -> LossCheckpointClaim? {
        guard disabled == nil, pending == nil, terminalRequested, !highWaterUnknown, !acknowledgedTerminal,
              acknowledgedThrough >= 0, acknowledgedThrough == highWater, lost.isEmpty else { return nil }
        return LossCheckpointClaim(kind: .metadataOnly, sessionId: sessionId, firstSequence: nil,
                                   throughSequence: acknowledgedThrough, counts: acknowledgedCounts,
                                   terminal: true)
    }

    mutating func settle(_ ack: LossCheckpointAck) -> Settlement {
        if let p = pending, ack.throughSequence == p.throughSequence, ack.counts == p.counts,
           ack.terminal == p.terminal {
            acknowledgedThrough = p.throughSequence
            acknowledgedCounts = p.counts
            acknowledgedTerminal = p.terminal
            lastAcknowledgedId = p.checkpointId
            pending = nil
            lost = lost.compactMap { r in
                if r.last <= p.throughSequence { return nil }
                var r = r
                r.first = max(r.first, p.throughSequence + 1)
                return r
            }
            if acknowledgedTerminal && !lost.isEmpty { disable("loss_after_terminal") }
            return .settled
        }

        if lastAcknowledgedId != nil, ack.throughSequence == acknowledgedThrough,
           ack.counts == acknowledgedCounts, ack.terminal == acknowledgedTerminal { return .duplicate }
        return ack.throughSequence <= acknowledgedThrough ? .stale : .mismatch
    }
}

extension LossSessionState {
    func stored(sessionId: String) -> [String: Any] {
        var o: [String: Any] = ["s": sessionId, "h": String(highWater)]
        if acknowledgedThrough >= 0 {
            o["a"] = String(acknowledgedThrough)
            o["c"] = acknowledgedCounts.filter { $0.value != 0 }
        }
        if acknowledgedTerminal { o["at"] = 1 }
        if terminalRequested { o["tr"] = 1 }
        if terminalRequested && highWaterUnknown { o["hu"] = 1 }
        if let u = sentUnclaimedThrough { o["u"] = String(u) }
        if passedHeldRecord { o["ph"] = 1 }
        if let id = lastAcknowledgedId { o["li"] = id }
        if let d = disabled { o["d"] = d }
        if let p = projectId { o["p"] = p }
        if !lost.isEmpty { o["l"] = lost.map { [String($0.first), String($0.last), $0.family, $0.cause] } }
        if let p = pending {
            var q: [String: Any] = ["k": p.kind.rawValue, "t": String(p.throughSequence), "id": p.checkpointId,
                                    "c": p.counts.filter { $0.value != 0 }]
            if let f = p.firstSequence { q["f"] = String(f) }
            if p.terminal { q["e"] = 1 }
            o["n"] = q
        }
        return o
    }

    static func decode(_ raw: Any) -> (sessionId: String, state: LossSessionState)? {
        func sparse(_ raw: Any?) -> [String: Int]? {
            guard let o = raw as? [String: Any] else { return nil }
            var out = zeroCounts
            for (k, v) in o {
                guard LossFamilies.isCanonical(k), let n = MobileAck.strictInt(v), n > 0 else { return nil }
                out[k] = n
            }
            return out
        }
        func flag(_ raw: Any?) -> Bool? {
            guard let raw = raw else { return false }
            return MobileAck.strictInt(raw) == 1 ? true : nil
        }
        func text(_ o: [String: Any], _ k: String) -> String?? {
            guard let raw = o[k] else { return .some(nil) }
            guard let s = raw as? String, !s.isEmpty else { return nil }
            return .some(s)
        }
        guard let o = raw as? [String: Any], let sid = o["s"] as? String, !sid.isEmpty,
              let h = o["h"] as? String, let high = Int64(h), high >= -1,
              let at = flag(o["at"]), let tr = flag(o["tr"]), let hu = flag(o["hu"]),
              let ph = flag(o["ph"]),
              let li = text(o, "li"), let d = text(o, "d"), let project = text(o, "p") else { return nil }
        var st = LossSessionState()
        st.highWater = high; st.acknowledgedTerminal = at; st.terminalRequested = tr

        st.highWaterUnknown = hu || !tr
        if let u = o["u"] {
            guard let n = LossCheckpointAck.canonicalSequence(u) else { return nil }
            st.sentUnclaimedThrough = n
        }
        st.lastAcknowledgedId = li; st.disabled = d; st.projectId = project
        st.passedHeldRecord = ph
        if let a = o["a"] {
            guard let n = LossCheckpointAck.canonicalSequence(a), let c = sparse(o["c"]) else { return nil }
            st.acknowledgedThrough = n; st.acknowledgedCounts = c
        }
        if let l = o["l"] {
            guard let runs = l as? [[String]], runs.count <= maxRuns else { return nil }
            var above = st.acknowledgedThrough
            for r in runs {
                guard r.count == 4, let f = LossCheckpointAck.canonicalSequence(r[0]),
                      let e = LossCheckpointAck.canonicalSequence(r[1]), f > above, e >= f, e < Int64.max,
                      LossFamilies.isCanonical(r[2]), !r[3].isEmpty else { return nil }
                st.lost.append(LostRun(first: f, last: e, family: r[2], cause: r[3]))
                above = e
            }
            st.highWater = max(st.highWater, above)
        }
        if let n = o["n"] {
            guard let q = n as? [String: Any],
                  let kind = (q["k"] as? String).flatMap(LossCheckpointClaim.Kind.init(rawValue:)),
                  let through = LossCheckpointAck.canonicalSequence(q["t"]),
                  let counts = sparse(q["c"]), let terminal = flag(q["e"]) else { return nil }
            var first: Int64?
            if let f = q["f"] {
                guard let n = LossCheckpointAck.canonicalSequence(f) else { return nil }
                first = n
            }
            guard (first != nil) == (kind == .delivery) else { return nil }
            let claim = LossCheckpointClaim(kind: kind, sessionId: sid, firstSequence: first,
                                            throughSequence: through, counts: counts, terminal: terminal)

            guard q["id"] as? String == claim.checkpointId else { return nil }
            st.pending = claim
        }
        return (sid, st)
    }
}

extension ChunkBounds {
    static let checkpointReserveBytes: Int64 = 768
}

extension ChunkBatch {
    func body(checkpoint: LossCheckpointClaim?) -> Data {
        var out = body()
        guard let c = checkpoint else { return out }
        out.removeLast()
        out.append(Data(",\"lossCheckpoint\":\(c.document())}".utf8))
        return out
    }
}

extension LossCheckpointClaim {
    func eventlessBody() -> Data {
        Data(("{\"sessionId\":\"\(sessionId)\",\"chunkId\":\"\(checkpointId)\",\"events\":[],"
              + "\"lossCheckpoint\":\(document())}").utf8)
    }
}
