import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol ReplayAvailabilityTask: AnyObject {
    func resume()
    func cancel()
}
extension URLSessionDataTask: ReplayAvailabilityTask {}

protocol ReplayAvailabilityClient: AnyObject {
    func availability(_ request: URLRequest, completion: @escaping (HTTPURLResponse?, Data) -> Void) -> ReplayAvailabilityTask?
}

protocol HandoffRefuser: AnyObject {
    var eraseMark: UInt64 { get }

    func noteNeverAppended(_ event: MobileEvent, refusedAt mark: UInt64)
}

final class ReplayAvailability {
    enum Family {
        case interaction, network

        static let governed: [String: Family] = [
            MobileEvent.EventType.interaction.rawValue: .interaction,
            MobileEvent.EventType.networkRequest.rawValue: .network,
        ]

        static let refusals: [String: Family] = [
            "interaction_capture_disabled": .interaction,
            "network_capture_disabled": .network,
        ]
    }

    final class Handoff {
        fileprivate(set) var local = false
        fileprivate var fates: [Fate] = []
        fileprivate init() {}

        fileprivate struct Fate {
            weak var store: HandoffRefuser?
            let refusedAt: UInt64?
        }
        fileprivate func has(_ store: HandoffRefuser) -> Bool { fates.contains { $0.store === store } }
    }
    private static let handoffLock = NSLock()
    private static var handoffs: [String: Handoff] = [:]

    private static var settled: [(id: String, handoff: Handoff)] = []
    private static let settledLimit = 256

    static func observeHandoff(_ id: String, deliver: () -> SinkReceipt) -> (handoff: Handoff?, local: Bool, accepted: Bool) {
        let handoff = Handoff()
        handoffLock.lock()
        guard handoffs[id] == nil else {
            handoffLock.unlock()
            return (nil, false, false)
        }
        handoffs[id] = handoff
        handoffLock.unlock()
        let receipt = deliver()
        handoffLock.lock(); defer { handoffLock.unlock() }
        return (handoff, handoff.local, (handoff.local || handoff.fates.isEmpty) && receipt != .notWritten)
    }

    static func settleHandoff(_ handoff: Handoff?, _ event: MobileEvent, used: Bool) {
        guard let handoff else { return }
        handoffLock.lock()
        handoffs[event.eventId] = nil
        let fates = handoff.fates
        if used {
            settled.append((event.eventId, handoff))
            if settled.count > settledLimit { settled.removeFirst() }
        }
        handoffLock.unlock()
        guard used else { return }
        for fate in fates {
            if let mark = fate.refusedAt { fate.store?.noteNeverAppended(event, refusedAt: mark) }
        }
    }

    static func noteLocalWrite(_ event: MobileEvent) {
        guard event.eventType == .interaction || event.eventType == .networkRequest else { return }
        handoffLock.lock(); defer { handoffLock.unlock() }
        handoffs[event.eventId]?.local = true
    }

    private static func noteAttempt(_ event: MobileEvent, by queue: HandoffRefuser) {
        handoffLock.lock(); defer { handoffLock.unlock() }
        guard let handoff = handoffs[event.eventId], !handoff.has(queue) else { return }
        handoff.fates.append(Handoff.Fate(store: queue, refusedAt: nil))
    }

    private static func noteRefusal(_ event: MobileEvent, by queue: HandoffRefuser) {
        let mark = queue.eraseMark
        handoffLock.lock()
        let pending = handoffs[event.eventId]
        guard let handoff = pending ?? settled.last(where: { $0.id == event.eventId })?.handoff,
              !handoff.has(queue) else {
            handoffLock.unlock()
            return
        }
        handoff.fates.append(Handoff.Fate(store: queue, refusedAt: mark))
        handoffLock.unlock()

        if pending == nil { queue.noteNeverAppended(event, refusedAt: mark) }
    }

    final class Binding {
        let target: UploadTarget

        fileprivate lazy var client: ReplayAvailabilityClient = URLSessionChunkPoster(timeout: 10)
        let clock: CaptureClock
        fileprivate var task: ReplayAvailabilityTask?
        deinit { task?.cancel() }

        init(target: UploadTarget, client: ReplayAvailabilityClient?, clock: CaptureClock = SystemCaptureClock()) {
            self.target = target
            self.clock = clock
            if let client { self.client = client }
        }
    }

    private final class Reply: Decodable {
        let available: Bool
        let protocolVersion: String
        let projectId: String?
        let interactionIngest: Bool?
        let networkCapture: Bool?
    }

    private struct Permit {
        let reply: Reply
        let family: Family
        var rejected = false
        var receipt: SinkReceipt?
    }
    private var permits: [String: Permit] = [:]

    private let lock = NSLock()

    private weak var binding: Binding?
    private var revision: Int64?
    private var asking: Ask?
    private var askedAt: Int64?
    private var reply: Reply?

    private var refused: Set<Family> = []

    private static let lifetime: Int64 = 900_000_000_000
    private static let retry: Int64 = 30_000_000_000

    private final class Ask {
        let ended = DispatchSemaphore(value: 0)
        var waitedOut = false
    }

    final class LiveSession {
        fileprivate let project: String, family: Family
        fileprivate init(project: String, family: Family) { self.project = project; self.family = family }
    }
    private struct WeakSession { weak var session: LiveSession? }
    private var liveSessions: [WeakSession] = []

    func sessionBegan(project: String, family: Family) -> LiveSession {
        let session = LiveSession(project: project, family: family)
        lock.lock(); defer { lock.unlock() }
        liveSessions.removeAll { $0.session == nil }
        liveSessions.append(WeakSession(session: session))
        return session
    }

    func bind(_ next: Binding, revision current: Int64? = nil) {
        lock.lock()
        clearLocked()
        binding = next
        let project = next.target.projectId.lowercased()
        let waiting = liveSessions.lazy.compactMap { $0.session }.first { $0.project == project }
        lock.unlock()
        if let current, let waiting {
            _ = allows(waiting.family, project: project, revision: current, target: next.target)
        }
    }

    func withConsentGrant(_ record: () -> GovernedDomain.ConsentOutcome) -> GovernedDomain.ConsentOutcome {
        lock.lock(); defer { lock.unlock() }
        let result = record()
        if case .granted(let next) = result {
            clearLocked()
            revision = next
        }
        return result
    }

    private func clearLocked() {
        binding?.task?.cancel()
        binding?.task = nil
        asking?.ended.signal()
        asking = nil
        askedAt = nil
        reply = nil
        refused = []
    }

    private func acceptsLocked(_ family: Family) -> Bool {
        !refused.contains(family)
            && (family == .interaction ? reply?.interactionIngest : reply?.networkCapture) == true
    }

    func noteRefused(_ family: Family, by target: UploadTarget) {
        lock.lock(); defer { lock.unlock() }
        guard let now = binding?.target, Self.same(now, target) else { return }
        refused.insert(family)
    }

    private static func same(_ a: UploadTarget, _ b: UploadTarget) -> Bool {
        a.baseURL == b.baseURL && a.ingestKey == b.ingestKey && a.projectId.lowercased() == b.projectId.lowercased()
    }

    func commit(_ event: MobileEvent, to queue: HandoffRefuser, append: () -> SinkReceipt) -> SinkReceipt {
        if let receipt = commitPermitted(event, to: queue, append: append) { return receipt }

        Self.noteRefusal(event, by: queue)
        return .notWritten
    }

    private func commitPermitted(_ event: MobileEvent, to queue: HandoffRefuser, append: () -> SinkReceipt) -> SinkReceipt? {
        let family: Family
        switch event.eventType {
        case .interaction: family = .interaction
        case .networkRequest: family = .network
        default:
            return append()
        }
        lock.lock(); defer { lock.unlock() }
        guard let permit = permits[event.eventId], !permit.rejected else { return nil }

        guard permit.receipt == nil else { return .notWritten }
        guard let source = binding, source.target.projectId.lowercased() == event.projectId,
              permit.family == family, reply === permit.reply, let start = askedAt,
              isFresh(source.clock.monotonicNanos(), since: start) else {
            permits[event.eventId]?.rejected = true
            return nil
        }
        let receipt = append()
        permits[event.eventId]?.receipt = receipt

        Self.noteAttempt(event, by: queue)
        return receipt
    }

    func finish(_ eventID: String) -> SinkReceipt? {
        lock.lock(); defer { lock.unlock() }
        return permits.removeValue(forKey: eventID)?.receipt
    }

    private func isFresh(_ now: Int64, since start: Int64) -> Bool {
        now >= start && now - start < Self.lifetime
    }

    func isUnanswered(_ target: UploadTarget, revision current: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let source = binding, Self.same(target, source.target) else { return false }
        return reply == nil || revision != current
            || askedAt.map { isFresh(source.clock.monotonicNanos(), since: $0) } != true
    }

    func awaitAnswer(from target: UploadTarget, revision current: Int64, limit: DispatchTimeInterval) {
        lock.lock()
        if let now = binding?.target, Self.same(target, now), reply == nil, asking == nil { askedAt = nil }
        lock.unlock()
        _ = allows(.interaction, project: target.projectId.lowercased(), revision: current, target: target)
        lock.lock()
        guard let now = binding?.target, Self.same(target, now), let ask = asking, !ask.waitedOut else {
            lock.unlock()
            return
        }
        lock.unlock()
        if ask.ended.wait(timeout: .now() + limit) == .success { ask.ended.signal(); return }
        lock.lock(); ask.waitedOut = true; lock.unlock()
    }

    func allows(_ family: Family, project: String, revision current: Int64, eventID: String? = nil,
                target wanted: UploadTarget? = nil, probe: Bool = true) -> Bool {
        lock.lock()

        guard let source = binding, source.target.projectId.lowercased() == project else {
            lock.unlock()
            return false
        }
        if let wanted, !Self.same(wanted, source.target) {
            lock.unlock()
            return false
        }
        if !probe {
            let now = source.clock.monotonicNanos()
            let known = revision == current && askedAt.map { isFresh(now, since: $0) } == true
            let allowed = known && acceptsLocked(family)
            lock.unlock()
            return allowed
        }

        if let revision, current < revision {
            lock.unlock()
            return false
        }
        if revision != current {
            clearLocked()
            revision = current
        }
        let now = source.clock.monotonicNanos()
        if let start = askedAt, now >= start,
           now - start < (reply == nil ? Self.retry : Self.lifetime) {
            let allowed = acceptsLocked(family)
            if allowed, let reply, let eventID {
                permits[eventID] = Permit(reply: reply, family: family)
            }
            lock.unlock()
            return allowed
        }
        clearLocked()
        let target = source.target
        guard target.transportIsSafeForCredential, target.baseURL.host != nil,
              target.baseURL.user == nil, target.baseURL.password == nil,
              target.baseURL.query == nil, target.baseURL.fragment == nil,
              !target.ingestKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              target.ingestKey.rangeOfCharacter(from: .controlCharacters) == nil else {
            lock.unlock()
            return false
        }
        let url = target.baseURL.appendingPathComponent("api/mobile/projects/\(target.projectId)/replay/availability")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue(target.ingestKey, forHTTPHeaderField: "X-Ingest-Key")
        let ask = Ask()
        asking = ask
        askedAt = now
        let client = source.client
        lock.unlock()

        let task = client.availability(request) { [weak self, weak source] response, data in
            guard let self, let source else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard self.binding === source, self.asking === ask else { return }
            source.task = nil
            self.asking = nil
            defer { ask.ended.signal() }
            let received = source.clock.monotonicNanos()
            guard self.isFresh(received, since: now),
                  response?.statusCode == 200, response?.url?.absoluteString == url.absoluteString,
                  data.count <= URLSessionChunkPoster.maxResponseBytes,
                  let value = try? JSONDecoder().decode(Reply.self, from: data),
                  value.available, value.protocolVersion == ProtocolConstants.version,
                  value.projectId == nil || value.projectId?.lowercased() == project else { return }
            self.reply = value
        }

        if let task {
            lock.lock(); defer { lock.unlock() }
            if binding === source, asking === ask {
                source.task = task
                task.resume()
            } else {
                task.cancel()
            }
        }
        return false
    }
}
