import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class MonthlyQuota {
    private struct Denial: Decodable {
        let code: String
        let error: String?
        let retriable: Bool
        let resetDate: String
    }

    static func deadline(status: Int, body: Data) -> Date? {
        guard status == 429, let denial = try? JSONDecoder().decode(Denial.self, from: body),
              denial.code == "LIMIT_EXCEEDED", !denial.retriable,
              denial.error == nil || denial.error == "SESSION_LIMIT_EXCEEDED" else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: denial.resetDate) { return date }
        formatter.formatOptions.remove(.withFractionalSeconds)
        return formatter.date(from: denial.resetDate)
    }

    struct Plan: Equatable {
        let session: String?
        let token: UUID?
        let wait: Int64
        var storageFailure = false
        static let ordinary = Plan(session: nil, token: nil, wait: 0)
        static let unavailable = Plan(session: nil, token: nil, wait: 60_000, storageFailure: true)
    }

    private struct Hold: Codable {
        let reset: Date
        let token: UUID

        var known: Set<String>?
    }
    private struct Schedule: Codable {
        let owner: String
        var holds: [String: Hold]
    }

    private let lock = NSLock()
    private let file: URL
    private let owner: String
    private var unsaved: Schedule?
    static let suffix = ".tsquota"

    init(queue: URL) {
        let name = queue.lastPathComponent.precomposedStringWithCanonicalMapping
        owner = ChunkBounds.sha256Hex(Data(name.utf8))
        file = queue.deletingLastPathComponent().appendingPathComponent("." + owner + Self.suffix)
    }

    private func diskSchedule() throws -> Schedule {
        var st = stat()
        if lstat(file.path, &st) != 0 {
            guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
            return Schedule(owner: owner, holds: [:])
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_size <= 2_000_000,
              let s = try? JSONDecoder().decode(Schedule.self, from: Data(contentsOf: file)),
              s.owner == owner else { throw CocoaError(.fileReadCorruptFile) }
        return s
    }

    private func read() throws -> Schedule {
        let disk = try diskSchedule()
        if let pending = unsaved {
            try save(pending)
            return pending
        }
        return disk
    }

    private func save(_ schedule: Schedule) throws {
        if schedule.holds.isEmpty {
            try FileManager.default.removeItem(at: file)
        } else {
            let bytes = try JSONEncoder().encode(schedule)
            guard bytes.count <= 2_000_000 else { throw CocoaError(.fileWriteOutOfSpace) }
            try bytes.write(to: file, options: .atomic)
        }
        unsaved = nil
    }

    func erase() -> DurableEventQueue.EraseReport {
        lock.lock(); defer { lock.unlock() }
        unsaved = nil

        guard let schedule = try? diskSchedule() else {
            return .init(kept: [file.lastPathComponent])
        }
        if !schedule.holds.isEmpty {
            do { try FileManager.default.removeItem(at: file) }
            catch { return .init(failed: true) }
        }
        return .init()
    }

    static func key(_ target: UploadTarget) -> String {
        ChunkBounds.sha256Hex(Data(target.projectId.lowercased().utf8))
    }

    private static func hash(_ session: String) -> String {
        ChunkBounds.sha256Hex(Data(session.utf8))
    }

    func plan(key: String, now: Date, records: [QueuedRecord], admitted: Bool,
              matchesProject: (QueuedRecord) -> Bool) -> Plan {
        lock.lock(); defer { lock.unlock() }
        do {
            var s = try read()
            guard let hold = s.holds[key] else { return .ordinary }

            if hold.reset <= now {
                s.holds[key] = nil
                try save(s)
                return .ordinary
            }
            if admitted, let known = hold.known,
               let opener = records.first(where: {
                   $0.sequence == 0 && $0.eventType == "mobile_session_start"
                       && !known.contains(Self.hash($0.sessionId)) && matchesProject($0)
               }) {
                return Plan(session: opener.sessionId, token: hold.token, wait: 0)
            }
            return Plan(session: nil, token: nil, wait: Self.wait(hold.reset, now))
        } catch { return .unavailable }
    }

    static func wait(_ reset: Date, _ now: Date) -> Int64 {
        Int64(max(1, min(ceil(reset.timeIntervalSince(now) * 1000), 8.64e12)))
    }

    enum Reservation {
        case granted
        case deferred(Int64)
    }

    func reserve(key: String, plan: Plan, now: Date) throws -> Reservation {
        lock.lock(); defer { lock.unlock() }
        var s = try read()
        guard var hold = s.holds[key] else {
            return plan == .ordinary ? .granted : .deferred(TransportPolicy.backoffMillis(attempt: 1))
        }
        guard plan.token == hold.token, hold.known != nil else {
            return .deferred(Self.wait(hold.reset, now))
        }
        hold.known = nil
        s.holds[key] = hold
        try save(s)
        return .granted
    }

    func refuse(key: String, session: String, reset: Date, now: Date, records: [QueuedRecord]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            var s = try read()
            s.holds = s.holds.filter { $0.value.reset > now }
            let prior = s.holds[key]

            let used = s.holds.values.reduce(0) { $0 + ($1.known?.count ?? 0) }
            var known: Set<String>?
            if prior == nil || prior?.known != nil {
                let room = 2048 - used + (prior?.known?.count ?? 0)
                let sessions = Set(records.map(\.sessionId)).union([session])
                if sessions.count <= room {
                    let hashes = Set(sessions.map(Self.hash)).union(prior?.known ?? [])
                    if hashes.count <= room { known = hashes }
                }
            }
            s.holds[key] = Hold(reset: max(reset, prior?.reset ?? reset), token: UUID(), known: known)
            unsaved = s
            try save(s)
            return true
        } catch { return false }
    }

    func accepted(key: String, token: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard var s = try? read(), s.holds[key]?.token == token else { return }
        s.holds[key] = nil
        try? save(s)
    }
}
