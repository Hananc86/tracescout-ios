import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class PictureLane {
    struct NotStarted: Error {}

    private let store: PictureStore
    private let target: UploadTarget
    private let poster: ChunkPoster?
    private let work = DispatchQueue(label: "com.tracescout.pictures", qos: .utility)
    private lazy var native = URLSessionChunkPoster()

    private let lock = NSLock()
    private var running = false
    private var again = false

    private var failures = 0
    private var quietUntil: TimeInterval = 0
    private var sessions: [String: (refusals: Int, until: TimeInterval)] = [:]

    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    init(store: PictureStore, target: UploadTarget, poster: ChunkPoster?) {
        self.store = store; self.target = target; self.poster = poster
    }

    func kick(_ records: @escaping () -> [QueuedRecord]?) {
        lock.lock(); defer { lock.unlock() }
        if running { again = true; return }
        running = true
        work.async { self.run(records) }
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func run(_ records: () -> [QueuedRecord]?) {
        while true {
            while uptime() >= quietUntil, sendOne(records) {}
            lock.lock()
            let more = again
            again = false
            if !more { running = false }
            lock.unlock()
            if !more { return }
        }
    }

    private func sendOne(_ records: () -> [QueuedRecord]?) -> Bool {
        guard target.transportIsSafeForCredential, let queued = records() else { return false }

        var first: [String: Int64] = [:]
        for r in queued { first[r.sessionId] = min(first[r.sessionId] ?? .max, r.sequence) }
        let t = uptime()
        guard let send = store.claim(projectId: target.projectId, unless: { h in
            if let queuedFrom = first[h.sessionId], queuedFrom <= h.sequence { return true }
            return (sessions[h.sessionId]?.until ?? 0) > t
        }) else { return false }

        let answer: (status: Int, body: Data)
        do {
            let url = try Self.url(for: send.header, at: target)
            let headers = ["X-Ingest-Key": target.ingestKey, "Content-Type": "application/octet-stream",
                           "X-TraceScout-Sdk": "\(ProtocolConstants.sdkFamily)/\(ProtocolConstants.sdkVersion)"]
            if let poster {
                guard !send.isCancelled else { throw NotStarted() }
                answer = try poster.post(url: url, headers: headers, body: send.jpeg)
            } else {
                answer = try native.post(url: url, headers: headers, body: send.jpeg, starting: send.begin)
            }
        } catch {
            store.finish(send, error is ChunkNeverSent || error is NotStarted ? .neverSent : .retry)
            pause()
            return false
        }
        switch Self.read(answer.status, answer.body, for: send.header) {
        case .delivered:
            failures = 0
            sessions[send.header.sessionId] = nil
            store.finish(send, .delivered)
        case .refused:
            failures = 0
            store.finish(send, .refused)
        case .sessionUnknown:
            let n = (sessions[send.header.sessionId]?.refusals ?? 0) + 1
            sessions[send.header.sessionId] = (n, uptime() + Double(TransportPolicy.backoffMillis(attempt: n)) / 1000)
            store.finish(send, .retry)
        case .later:
            store.finish(send, .retry)
            pause()
            return false
        }
        return true
    }

    private func pause() {
        failures += 1
        quietUntil = uptime() + Double(TransportPolicy.backoffMillis(attempt: failures)) / 1000
    }

    enum Verdict { case delivered, refused, sessionUnknown, later }

    static func read(_ status: Int, _ body: Data, for h: PictureStore.Header) -> Verdict {
        if (200..<300).contains(status) {
            guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  o["protocol"] as? String == "frame-ack-1",
                  let state = o["state"] as? String, state == "accepted" || state == "duplicate",
                  o["sessionId"] as? String == h.sessionId,
                  o["visualFrameId"] as? String == h.visualFrameId,
                  o["contentHash"] as? String == h.contentHash,
                  (o["byteSize"] as? NSNumber)?.doubleValue == Double(h.byteSize) else { return .later }
            return .delivered
        }
        guard (400..<500).contains(status), !ChunkUploader.extractRetriable(body) else { return .later }
        switch status {
        case 404: return ChunkUploader.extractCode(body) == "session_not_found" ? .sessionUnknown : .later
        case 401, 403, 408, 425, 429: return .later
        default: return .refused
        }
    }

    static func url(for h: PictureStore.Header, at target: UploadTarget) throws -> URL {
        let path = target.baseURL.appendingPathComponent("api/mobile/projects/\(target.projectId)/replay/frames")
        guard var c = URLComponents(url: path, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        var q = ["sessionId": h.sessionId, "visualFrameId": h.visualFrameId, "contentHash": h.contentHash,
                 "width": String(h.width), "height": String(h.height), "byteSize": String(h.byteSize),
                 "format": h.format, "privacyState": h.privacyState, "captureReason": h.captureReason, "scope": h.scope]
        q["screenId"] = h.screenId
        c.queryItems = q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }

        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = c.url else { throw URLError(.badURL) }
        return url
    }
}
