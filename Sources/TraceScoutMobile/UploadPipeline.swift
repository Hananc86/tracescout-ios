import Foundation

/// Coordinates delivery of queued records to the configured target.
public final class UploadPipeline {
    /// Outcome of one upload pass.
    public struct PassResult: Equatable {
        public let attempted: Bool
        public let outcome: UploadOutcome?
        public let removed: Int
        public let disposition: TerminalDisposition?

        public let declined: String?

        /// The schedule the caller should wait before the next pass, 0 when
        /// there is nothing to wait for.
        public let backoffMillis: Int64

        static func idle(_ why: String) -> PassResult {
            PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                       declined: why, backoffMillis: 0)
        }
    }

    private let queue: DurableEventQueue
    private let target: UploadTarget
    private let poster: ChunkPoster
    private let availabilityBinding: ReplayAvailability.Binding
    private let quotaKey: String
    let pictureLane: PictureLane

    var now: () -> Date = Date.init

    private func quotaPlan() -> MonthlyQuota.Plan {
        let want = target.projectId.lowercased()
        return queue.governance.monthlyQuota.plan(key: quotaKey, now: now(), records: queue.snapshot(),
                                                  admitted: queue.governance.admitsCapture) {
            Self.record($0, matchesProject: want)
        }
    }

    private func reservationRefusal(for plan: MonthlyQuota.Plan) -> PassResult? {
        do {
            if case .deferred(let delay) = try queue.governance.monthlyQuota.reserve(key: quotaKey, plan: plan, now: now()) {
                return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                                  declined: "monthly_quota", backoffMillis: delay)
            }
            return nil
        } catch {
            return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                              declined: "quota_state_unavailable", backoffMillis: MonthlyQuota.Plan.unavailable.wait)
        }
    }

    private func quotaResult(_ answer: ChunkUploader.Answer, session: String, servedAt: UInt64) -> PassResult? {
        let instant = now()
        guard let reset = answer.quotaReset, reset > instant else { return nil }
        let saved = queue.recordQuota(key: quotaKey, session: session, reset: reset,
                                      now: instant, servedAt: servedAt)
        return PassResult(attempted: true, outcome: answer.outcome, removed: 0, disposition: nil,
                          declined: saved ? "monthly_quota" : "quota_state_unavailable",
                          backoffMillis: MonthlyQuota.wait(reset, instant))
    }
    private let lock = NSLock()

    private let initialBudgetBytes: Int64
    private let initialMaxRecords: Int
    private var budgetBytes: Int64
    private var maxRecords: Int
    private var consecutiveRetries = 0

    private var floorRefusedChunkId: String?

    private var claimlessChunkId: String?

    private var heldClaims: Set<String> = []

    static let sessionPreconditionLimit = 3

    /// The disposition a deferring pass reports in `PassResult.declined`.
    public static let sessionPreconditionDeferred = "session_precondition_deferred"
    private var sessionPreconditionRefusals: [String: Int] = [:]
    private var strandedAttempts = 0
    static let strandedAttemptLimit = 3

    static let replayUnavailable = "replay_unavailable"

    private var heldPasses = 0

    static let heldWaitCeilingMillis: Int64 = 30_000

    private func heldTypes(among types: Set<String>, probe: Bool = true) -> Set<String> {
        let governed = ReplayAvailability.Family.governed
        let asked = types.filter { governed[$0] != nil }
        guard !asked.isEmpty else { return [] }
        let domain = queue.governance
        guard let revision = domain.revision else { return asked }
        return asked.filter {
            !domain.replayAvailability.allows(governed[$0]!, project: target.projectId.lowercased(),
                                              revision: revision, target: target, probe: probe)
        }
    }

    static let answerWait = DispatchTimeInterval.seconds(5)

    private func awaitAnswerBeforeOvertaking() {
        let domain = queue.governance
        guard let revision = domain.revision, !domain.resetPending,
              domain.replayAvailability.isUnanswered(target, revision: revision), parked.isEmpty else { return }
        let held = heldTypes(among: queuedTypes(), probe: false), plan = quotaPlan()
        guard !held.isEmpty, plan.wait == 0,
              queue.wouldOvertake(budgetBytes: cutBudgetBytes, maxRecords: maxRecords, skipping: deferredOrder,
                                  only: plan.session, holding: held) else { return }
        domain.replayAvailability.awaitAnswer(from: target, revision: revision, limit: Self.answerWait)
    }

    private func heldBeforePost(_ batch: ChunkBatch, _ claim: LossCheckpointClaim?) -> PassResult? {
        guard !heldTypes(among: Set(batch.records.map { $0.eventType })).isEmpty else { return nil }
        if let claim { queue.takeBackClaim(claim, refusedSends: 0) }
        return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                          declined: Self.replayUnavailable, backoffMillis: TransportPolicy.backoffMillis(attempt: 1))
    }

    private let stateLock = NSLock()
    private var _parked: [String] = []
    private var _quarantined = 0
    private var _lastQuarantineReason: String?
    public var parked: [String] {
        stateLock.lock(); defer { stateLock.unlock() }; return _parked
    }
    public var quarantined: Int {
        stateLock.lock(); defer { stateLock.unlock() }; return _quarantined
    }
    public var lastQuarantineReason: String? {
        stateLock.lock(); defer { stateLock.unlock() }; return _lastQuarantineReason
    }

    private var _deferredOrder: [String] = []
    private var _sessionDeferrals = 0

    /// Sessions passed over after repeated session-precondition refusals.
    /// Their records are still queued.
    public var deferredSessions: Set<String> {
        stateLock.lock(); let v = Set(_deferredOrder); stateLock.unlock(); return v
    }
    private var deferredOrder: [String] {
        stateLock.lock(); let v = _deferredOrder; stateLock.unlock(); return v
    }

    /// How many times a session was deferred in this process.
    public var sessionDeferrals: Int {
        stateLock.lock(); let v = _sessionDeferrals; stateLock.unlock(); return v
    }

    /// Pictures are sent to the same target on the built-in transport.
    public convenience init(queue: DurableEventQueue, target: UploadTarget, poster: ChunkPoster,
                            budgetBytes: Int64 = ChunkBounds.defaultBodyBudgetBytes,
                            maxRecords: Int = ChunkBounds.maxRecordsPerChunk) {
        self.init(queue: queue, target: target, poster: poster, budgetBytes: budgetBytes,
                  maxRecords: maxRecords, picturePoster: nil)
    }

    public init(queue: DurableEventQueue, target: UploadTarget, poster: ChunkPoster,
                budgetBytes: Int64 = ChunkBounds.defaultBodyBudgetBytes,
                maxRecords: Int = ChunkBounds.maxRecordsPerChunk,
                picturePoster: ChunkPoster?) {
        self.queue = queue; self.target = target; self.poster = poster
        self.quotaKey = MonthlyQuota.key(target)
        self.pictureLane = PictureLane(store: queue.governance.pictures, target: target, poster: picturePoster)
        self.initialBudgetBytes = max(ChunkBounds.minBodyBudgetBytes, budgetBytes)
        self.initialMaxRecords = max(1, maxRecords)
        self.budgetBytes = self.initialBudgetBytes
        self.maxRecords = self.initialMaxRecords
        self.availabilityBinding = ReplayAvailability.Binding(target: target, client: poster as? ReplayAvailabilityClient)
        let domain = queue.governance
        domain.replayAvailability.bind(availabilityBinding, revision: domain.revision)
    }

    static func batch(_ batch: ChunkBatch, isFor projectId: String) -> Bool {
        let want = projectId.lowercased()
        return !batch.records.isEmpty && batch.records.allSatisfy { r in
            record(r, matchesProject: want)
        }
    }

    private static func record(_ r: QueuedRecord, matchesProject want: String) -> Bool {
        guard let o = (try? JSONSerialization.jsonObject(with: r.bytes)) as? [String: Any],
              let p = o["projectId"] as? String else { return false }
        return p.lowercased() == want
    }

    var beforeFinalQueueCheckForTesting: (() -> Void)?

    var afterUploadForTesting: (() -> Void)?

    public func nextBatch() -> ChunkBatch? {
        lock.lock(); defer { lock.unlock() }
        let plan = quotaPlan()
        guard plan.wait == 0,
              let batch = queue.servedHeadBatch(budgetBytes: cutBudgetBytes, maxRecords: maxRecords,
                                                skipping: deferredOrder, only: plan.session,
                                                holding: heldTypes(among: queuedTypes(), probe: false)).batch,
              let head = batch.records.first,
              ChunkBounds.headDeliverable(sessionIdUtf8Len: batch.sessionId.utf8.count,
                                          firstRecordSize: head.bytes.count),
              Self.batch(batch, isFor: target.projectId) else { return nil }
        return batch
    }

    private func sendPictures() {
        guard parked.isEmpty else { return }

        pictureLane.kick { [weak self] in
            guard let self, self.parked.isEmpty else { return nil }
            return self.queue.snapshot()
        }
    }

    private func queuedTypes() -> Set<String> { Set(queue.snapshot().map { $0.eventType }) }

    private var cutBudgetBytes: Int64 { budgetBytes - ChunkBounds.checkpointReserveBytes }

    private func sendEventless(_ admitted: (claim: LossCheckpointClaim, servedAt: UInt64), recordsWait: Bool) -> PassResult {
        defer { queue.endAdmission() }
        let claim = admitted.claim
        if let refusal = reservationRefusal(for: .ordinary) { return refusal }
        if queue.governance.sendingWithdrawn { return .idle(GovernedDomain.refusedWithdrawn) }
        let answer = ChunkUploader.send(nil, checkpoint: claim, to: target, using: poster)
        afterUploadForTesting?()
        if let result = quotaResult(answer, session: claim.sessionId, servedAt: admitted.servedAt) {
            return result
        }
        func done(_ why: String, _ disposition: TerminalDisposition? = nil, wait: Bool = false) -> PassResult {
            if !wait { strandedAttempts = 0 }
            return PassResult(attempted: true, outcome: answer.outcome, removed: 0, disposition: disposition,
                              declined: why,
                              backoffMillis: wait ? TransportPolicy.backoffMillis(attempt: strandedAttempts) : 0)
        }
        if let ack = answer.lossAck, queue.settleLossCheckpoint(ack, servedAt: admitted.servedAt) == .settled { return done("loss_checkpoint_only") }
        let outcome = answer.outcome

        let disposition = outcome.action == .terminal
            ? TransportPolicy.terminalDisposition(status: outcome.status, code: outcome.code) : nil
        strandedAttempts += 1
        let spent = strandedAttempts >= Self.strandedAttemptLimit

        if (outcome.action == .terminal && disposition != .retainAuth)
            || (spent && (recordsWait || outcome.action == .success)) {
            heldClaims.insert(claim.checkpointId)
            return done("loss_checkpoint_held", disposition)
        }
        return done("loss_checkpoint_unsettled", disposition, wait: true)
    }

    @discardableResult
    public func drainOnce() -> PassResult {
        defer { sendPictures() }
        lock.lock(); defer { lock.unlock() }
        awaitAnswerBeforeOvertaking()

        let domain = queue.governance
        if let refused = domain.beginSend() { return .idle(refused) }
        defer { domain.endSend() }

        stateLock.lock()
        let alreadyParked = !_parked.isEmpty
        stateLock.unlock()
        guard !alreadyParked else { return .idle("producer_parked") }
        let plan = quotaPlan()
        if plan.wait > 0 {
            return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                              declined: plan.storageFailure ? "quota_state_unavailable" : "monthly_quota",
                              backoffMillis: plan.wait)
        }
        let skip = deferredOrder
        let served = queue.servedHeadBatch(budgetBytes: cutBudgetBytes, maxRecords: maxRecords,
                                           skipping: skip, only: plan.session,
                                           holding: heldTypes(among: queuedTypes()))
        if !served.held { heldPasses = 0 }
        guard let batch = served.batch else {
            if served.withheld {
                return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                                  declined: "queue_unverified",
                                  backoffMillis: TransportPolicy.backoffMillis(attempt: 1))
            }

            if plan.session != nil, !served.held { return .idle("monthly_quota") }
            if plan.session == nil,
               let claim = queue.eventlessClaim(projectId: target.projectId, finality: true, skipping: heldClaims) {
                return sendEventless(claim, recordsWait: false)
            }
            if served.held {
                heldPasses += 1
                return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                                  declined: Self.replayUnavailable,
                                  backoffMillis: TransportPolicy.backoffMillis(
                                      attempt: heldPasses, ceilingMs: Self.heldWaitCeilingMillis))
            }
            return .idle("queue_empty")
        }

        if let refused = floorRefusedChunkId {
            if refused == batch.chunkId { return .idle(ChunkBounds.recordBodyTooLarge) }

            floorRefusedChunkId = nil
        }

        if let head = batch.records.first,
           !ChunkBounds.headDeliverable(sessionIdUtf8Len: batch.sessionId.utf8.count,
                                        firstRecordSize: head.bytes.count) {
            return .idle(ChunkBounds.recordBodyTooLarge)
        }

        guard Self.batch(batch, isFor: target.projectId) else {
            return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                              declined: "destination_unproven",
                              backoffMillis: TransportPolicy.backoffMillis(attempt: 1))
        }

        if plan.session == nil, let stranded = queue.eventlessClaim(projectId: target.projectId, session: batch.sessionId,
                                               finality: false, skipping: heldClaims) {
            let result = sendEventless(stranded, recordsWait: true)
            if result.declined == "monthly_quota" || result.declined == "quota_state_unavailable" {
                return result
            }
        }

        var claim: LossCheckpointClaim?
        if case .attach(let c) = queue.lossClaim(for: batch, projectId: target.projectId,
                                                 resumed: claimlessChunkId == batch.chunkId),
           !heldClaims.contains(c.checkpointId),
           Int64(batch.body(checkpoint: c).count) <= ChunkBounds.serverHardBodyLimitBytes {
            claim = c
        }

        beforeFinalQueueCheckForTesting?()

        if plan.session != nil {
            guard domain.admitsCapture, batch.records.contains(where: {
                $0.sequence == 0 && $0.eventType == "mobile_session_start"
            }) else { return .idle("monthly_quota") }
        }
        let servedAt = served.eraseGeneration
        guard queue.stillServes(batch, servedAt: servedAt) else {
            return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                              declined: "queue_unverified",
                              backoffMillis: TransportPolicy.backoffMillis(attempt: 1))
        }
        defer { queue.endAdmission() }

        if let held = heldBeforePost(batch, claim) { return held }
        if let refusal = reservationRefusal(for: plan) { return refusal }
        if let held = heldBeforePost(batch, claim) { return held }
        if let claim { queue.noteClaimSent(claim) } else if !queue.noteUnclaimedSend(batch, servedAt: servedAt) {
            return PassResult(attempted: false, outcome: nil, removed: 0, disposition: nil,
                              declined: "queue_unverified",
                              backoffMillis: TransportPolicy.backoffMillis(attempt: 1))
        }

        if domain.sendingWithdrawn { return .idle(GovernedDomain.refusedWithdrawn) }
        let answer = ChunkUploader.send(batch, checkpoint: claim, to: target, using: poster)
        afterUploadForTesting?()
        if let result = quotaResult(answer, session: batch.sessionId, servedAt: servedAt) {
            return result
        }
        let outcome = answer.outcome
        var takenBack = claim == nil && answer.neverSent && queue.takeBackUnclaimedSend(batch, servedAt: servedAt)

        if outcome.action != .success, let family = outcome.code.flatMap({ ReplayAvailability.Family.refusals[$0] }) {
            domain.replayAvailability.noteRefused(family, by: target)
            if let claim { queue.takeBackClaim(claim, refusedSends: 1) } else { takenBack = queue.takeBackUnclaimedSend(batch, servedAt: servedAt) }
        }
        if let token = plan.token, outcome.action == .success {
            domain.monthlyQuota.accepted(key: quotaKey, token: token)
        }

        claimlessChunkId = claim == nil && !takenBack ? batch.chunkId : nil

        if let ack = answer.lossAck { queue.settleLossCheckpoint(ack, servedAt: servedAt) }

        if let c = claim, answer.claimRefused || (batch.records.count == 1 && outcome.action == .terminal
            && TransportPolicy.terminalDisposition(status: outcome.status, code: outcome.code) == .resliceBatch) {
            heldClaims.insert(c.checkpointId)
            return PassResult(attempted: true, outcome: outcome, removed: 0, disposition: nil,
                              declined: "loss_checkpoint_refused", backoffMillis: 0)
        }

        switch outcome.action {
        case .success:
            let removed = (try? queue.removeDelivered(batch, servedAt: servedAt)) ?? false

            budgetBytes = initialBudgetBytes
            maxRecords = initialMaxRecords
            consecutiveRetries = 0
            floorRefusedChunkId = nil
            sessionPreconditionRefusals[batch.sessionId] = nil
            stateLock.lock()
            _deferredOrder.removeAll { $0 == batch.sessionId }
            stateLock.unlock()

            return PassResult(attempted: true, outcome: outcome,
                              removed: removed ? batch.records.count : 0,
                              disposition: nil,
                              declined: removed ? nil : "prefix_moved",
                              backoffMillis: removed
                                  ? 0 : TransportPolicy.backoffMillis(attempt: 1))

        case .retry:
            consecutiveRetries += 1
            return PassResult(attempted: true, outcome: outcome, removed: 0, disposition: nil,
                              declined: nil,
                              backoffMillis: TransportPolicy.backoffMillis(
                                  attempt: consecutiveRetries))

        case .terminal:
            let d = TransportPolicy.terminalDisposition(status: outcome.status, code: outcome.code)

            let actuallyRemoved = apply(d, to: batch, outcome: outcome, servedAt: servedAt)

            let resliced = d == .resliceBatch && floorRefusedChunkId == nil
            var declined: String?
            if d == .retainSessionPrecondition {
                let n = (sessionPreconditionRefusals[batch.sessionId] ?? 0) + 1
                sessionPreconditionRefusals[batch.sessionId] = n
                stateLock.lock()
                if let i = _deferredOrder.firstIndex(of: batch.sessionId) {
                    _deferredOrder.append(_deferredOrder.remove(at: i))
                } else if n >= Self.sessionPreconditionLimit {
                    _deferredOrder.append(batch.sessionId)
                    _sessionDeferrals += 1
                    declined = Self.sessionPreconditionDeferred
                }
                stateLock.unlock()
            }
            return PassResult(attempted: true, outcome: outcome,
                              removed: actuallyRemoved,
                              disposition: d, declined: declined,
                              backoffMillis: resliced
                                  ? 0
                                  : TransportPolicy.backoffMillis(attempt: consecutiveRetries))
        }
    }

    @discardableResult
    private func apply(_ d: TerminalDisposition, to batch: ChunkBatch,
                       outcome: UploadOutcome, servedAt: UInt64) -> Int {
        switch d {
        case .retainAuth, .retainSessionPrecondition, .retainFeatureGate:
            consecutiveRetries += 1
            return 0

        case .parkProducer:

            stateLock.lock()
            _parked.append(outcome.code ?? "producer_unsupported")
            stateLock.unlock()
            return 0

        case .resliceBatch:
            let s = ChunkBounds.shrink(refusedRecordCount: batch.records.count,
                                       refusedBodyBytes: batch.bodyBytes,
                                       currentBudgetBytes: budgetBytes)

            if s.maxRecords >= maxRecords && batch.records.count <= 1 {
                floorRefusedChunkId = batch.chunkId
                consecutiveRetries += 1
            } else {
                maxRecords = s.maxRecords
                budgetBytes = s.budgetBytes
            }
            return 0

        case .quarantinePrefix:

            let gone = ((try? queue.quarantine(batch, servedAt: servedAt)) ?? false)
                ? batch.records.count : 0

            if gone == 0 { consecutiveRetries += 1 }
            stateLock.lock()
            _quarantined += gone
            if gone > 0 { _lastQuarantineReason = outcome.code ?? "http_\(outcome.status)" }
            stateLock.unlock()
            return gone
        }
    }
}
