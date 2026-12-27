import Foundation
#if canImport(FoundationNetworking)

import FoundationNetworking
#endif

public protocol ChunkPoster {
    func post(url: URL, headers: [String: String], body: Data) throws -> (status: Int, body: Data)
}

struct ChunkNeverSent: Error { let why: String }

public final class URLSessionChunkPoster: ChunkPoster {
    private let session: URLSession
    private let timeout: TimeInterval

    public static let maxResponseBytes = 64 * 1024

    /// Limits the size of the response body.
    public struct BoundedBody {
        public let limit: Int
        public private(set) var data = Data()
        public private(set) var exceeded = false
        public init(limit: Int) { self.limit = limit }

        /// Checks the declared response size against the limit.
        public mutating func admit(expectedLength: Int64) -> Bool {
            if expectedLength > Int64(limit) { exceeded = true }
            return !exceeded
        }
        public mutating func append(_ chunk: Data) -> Bool {
            guard !exceeded else { return false }
            if data.count + chunk.count > limit { exceeded = true; data = Data(); return false }
            data.append(chunk)
            return true
        }
    }

    private final class TaskDelegate: NSObject, URLSessionDataDelegate {
        final class State {
            var body: BoundedBody
            var response: HTTPURLResponse?
            var failure: Error?
            var requestWritten = true
            let done = DispatchSemaphore(value: 0)
            init(limit: Int) { body = BoundedBody(limit: limit) }
        }
        private let lock = NSLock()
        private var states: [Int: State] = [:]

        func register(_ task: URLSessionTask, limit: Int) -> State {
            let s = State(limit: limit)
            lock.lock(); states[task.taskIdentifier] = s; lock.unlock()
            return s
        }
        func forget(_ task: URLSessionTask) {
            lock.lock(); states[task.taskIdentifier] = nil; lock.unlock()
        }
        private func state(_ task: URLSessionTask) -> State? {
            lock.lock(); defer { lock.unlock() }; return states[task.taskIdentifier]
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let s = state(dataTask) else { completionHandler(.cancel); return }
            lock.lock()
            s.response = response as? HTTPURLResponse
            let ok = s.body.admit(expectedLength: response.expectedContentLength)
            lock.unlock()
            completionHandler(ok ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let s = state(dataTask) else { return }
            lock.lock(); let ok = s.body.append(data); lock.unlock()
            if !ok { dataTask.cancel() }
        }

        #if !canImport(FoundationNetworking)

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let s = state(task) else { return }
            let written = metrics.transactionMetrics.contains { $0.requestStartDate != nil }
            lock.lock(); s.requestWritten = written; lock.unlock()
        }
        #endif

        private static let unreached: Set<URLError.Code> = [
            .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
            .dataNotAllowed, .internationalRoamingOff, .callIsActive,
        ]

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            guard let s = state(task) else { return }
            lock.lock()
            if s.body.exceeded {
                s.failure = PostError.transport("response_too_large")
            } else if let e = error as? URLError, Self.unreached.contains(e.code),
                      !s.requestWritten, task.countOfBytesSent == 0, s.response == nil {
                s.failure = ChunkNeverSent(why: e.localizedDescription)
            } else if let e = error {
                s.failure = PostError.transport(e.localizedDescription)
            } else if s.response == nil {
                s.failure = PostError.noResponse
            }
            lock.unlock()
            s.done.signal()
        }

        func result(_ s: State) -> Result<(Int, Data), Error> {
            lock.lock(); defer { lock.unlock() }
            if let f = s.failure { return .failure(f) }
            guard let r = s.response else { return .failure(PostError.transport("completed with no result")) }
            return .success((r.statusCode, s.body.data))
        }
    }

    private let delegate: TaskDelegate

    public init(timeout: TimeInterval = 30) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let d = TaskDelegate()
        self.delegate = d
        self.session = URLSession(configuration: cfg, delegate: d, delegateQueue: nil)
        self.timeout = timeout
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public enum PostError: Error { case transport(String), noResponse }

    public func post(url: URL, headers: [String: String], body: Data) throws
        -> (status: Int, body: Data) {
        try post(url: url, headers: headers, body: body, starting: { _ in true })
    }

    func post(url: URL, headers: [String: String], body: Data,
              starting: (URLSessionTask) -> Bool) throws -> (status: Int, body: Data) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let task = session.dataTask(with: req)
        let state = delegate.register(task, limit: URLSessionChunkPoster.maxResponseBytes)
        defer { delegate.forget(task) }
        guard starting(task) else {
            task.cancel()
            throw PictureLane.NotStarted()
        }
        task.resume()
        if state.done.wait(timeout: .now() + timeout + 5) == .timedOut {
            task.cancel()
            throw PostError.transport("no response within \(timeout)s")
        }
        switch delegate.result(state) {
        case .failure(let e): throw e
        case .success(let r): return (status: r.0, body: r.1)
        }
    }
}

extension URLSessionChunkPoster: ReplayAvailabilityClient {
    func availability(_ request: URLRequest, completion: @escaping (HTTPURLResponse?, Data) -> Void) -> ReplayAvailabilityTask? {
        let task = session.dataTask(with: request)
        let state = delegate.register(task, limit: Self.maxResponseBytes)
        DispatchQueue.global(qos: .utility).async { [delegate] in
            defer { delegate.forget(task) }
            guard state.done.wait(timeout: .now() + 15) == .success,
                  case let .success((_, body)) = delegate.result(state) else {
                task.cancel()
                completion(nil, Data())
                return
            }
            completion(task.response as? HTTPURLResponse, body)
        }
        return task
    }
}

/// Where a batch goes, and what authorizes it.
public struct UploadTarget {
    public let baseURL: URL
    public let projectId: String

    public let ingestKey: String

    public init(baseURL: URL, projectId: String, ingestKey: String) {
        self.baseURL = baseURL; self.projectId = projectId; self.ingestKey = ingestKey
    }

    public var chunksURL: URL {
        baseURL.appendingPathComponent("api/mobile/projects/\(projectId)/replay/chunks")
    }

    public var transportIsSafeForCredential: Bool {
        guard let scheme = baseURL.scheme?.lowercased() else { return false }
        if scheme == "https" { return true }
        guard scheme == "http", let host = baseURL.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }
}

public enum ChunkUploader {
    public static func upload(_ batch: ChunkBatch,
                              to target: UploadTarget,
                              using poster: ChunkPoster) -> UploadOutcome {
        send(batch, checkpoint: nil, to: target, using: poster).outcome
    }

    struct Answer {
        let outcome: UploadOutcome

        var lossAck: LossCheckpointAck?

        var claimRefused = false

        var neverSent = false
        var quotaReset: Date?
    }

    static func send(_ batch: ChunkBatch?, checkpoint: LossCheckpointClaim?,
                     to target: UploadTarget, using poster: ChunkPoster) -> Answer {
        guard let body = batch?.body(checkpoint: checkpoint) ?? checkpoint?.eventlessBody() else {
            return Answer(outcome: UploadOutcome(action: .terminal, status: 0, code: nil))
        }
        var lossAck: LossCheckpointAck?
        var refused = false
        var quotaReset: Date?
        var neverSent = false
        let outcome = post(body, describing: batch, to: target, using: poster, neverSent: &neverSent) { status, answer in
            quotaReset = MonthlyQuota.deadline(status: status, body: answer)
            guard status != 429 else { return }
            guard let sent = checkpoint else { return }

            lossAck = LossCheckpointAck.parse(answer).flatMap { $0.sessionId == sent.sessionId ? $0 : nil }
            refused = refusesClaim(answer)
        }
        return Answer(outcome: outcome, lossAck: lossAck, claimRefused: refused && outcome.action == .terminal,
                      neverSent: neverSent, quotaReset: quotaReset)
    }

    private static func post(_ body: Data, describing batch: ChunkBatch?, to target: UploadTarget,
                             using poster: ChunkPoster, neverSent: inout Bool, _ answered: (Int, Data) -> Void) -> UploadOutcome {
        guard target.transportIsSafeForCredential else {
            neverSent = true
            return UploadOutcome(action: .terminal, status: 0, code: "insecure_transport")
        }
        let headers = [
            "X-Ingest-Key": target.ingestKey,
            "X-TraceScout-Sdk": "\(ProtocolConstants.sdkFamily)/\(ProtocolConstants.sdkVersion)",
        ]
        let status: Int
        let responseBody: Data
        do {
            let r = try poster.post(url: target.chunksURL, headers: headers, body: body)
            status = r.status
            responseBody = r.body
        } catch {
            neverSent = error is ChunkNeverSent
            return UploadOutcome(action: .retry, status: 0, code: "transport_error")
        }

        answered(status, responseBody)
        let code = extractCode(responseBody)
        let retriable = extractRetriable(responseBody)
        let action = TransportPolicy.classifyResponse(status: status, retriable: retriable)
        guard action == .success else {
            return UploadOutcome(action: action, status: status, code: code)
        }

        guard let batch = batch else { return UploadOutcome(action: .success, status: status, code: code) }

        guard let ack = MobileAck.parse(responseBody) else {
            return UploadOutcome(action: .retry, status: status, code: "ack_absent")
        }
        guard ack.describes(batch) else {
            return UploadOutcome(action: .retry, status: status, code: "ack_mismatch", ack: ack)
        }
        return UploadOutcome(action: .success, status: status, code: code, ack: ack)
    }

    static func extractCode(_ body: Data) -> String? {
        if let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            if let c = o["code"] as? String, c == "LIMIT_EXCEEDED" || isTypedCode(c) { return c }
            if let e = o["error"] as? [String: Any], let c = e["code"] as? String,
               isTypedCode(c) { return c }
        }
        return nil
    }

    static func refusesClaim(_ body: Data) -> Bool {
        guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let e = o["error"] as? String else { return false }
        return e == "loss_checkpoint_refused" || e == "invalid_loss_checkpoint"
    }

    static func extractRetriable(_ body: Data) -> Bool {
        guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { return false }
        if let b = o["retriable"] as? Bool { return b }
        if let e = o["error"] as? [String: Any], let b = e["retriable"] as? Bool { return b }
        return false
    }

    static func isTypedCode(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64
            && s.range(of: "^[a-z][a-z0-9_]*$", options: .regularExpression) != nil
    }
}
