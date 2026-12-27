import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Why a picture was not delivered.
public enum PictureLoss: String, CaseIterable {
    /// The picture could not be written, or its session has no durable queue.
    case notStored = "not_stored"

    /// The queue refused the event that names the picture.
    case eventNotStored = "event_not_stored"

    /// The process ended while the picture was being stored.
    case interrupted

    /// The oldest picture made room for a newer one.
    case storageFull = "storage_full"

    /// The bytes on disk are not the bytes that were stored.
    case damaged
    /// The picture waited longer than seven days.
    case expired
    /// Delivery failed 100 times.
    case attemptsExhausted = "attempts_exhausted"

    /// The server refused the picture for good.
    case refused

    /// Consent was withdrawn before delivery.
    case withdrawn

    /// The stored counts could not be read, so earlier counts are missing.
    case countsUnreadable = "counts_unreadable"
}

/// What became of the pictures of one queue. Counts only.
public struct PictureReport: Equatable {
    /// Stored and not yet acknowledged.
    public let waiting: Int

    /// Counts by the raw value of PictureLoss. Kept across a restart, removed by a reset.
    public let lost: [String: Int]
}

final class PictureStore {
    struct Header: Codable, Equatable {
        let projectId: String
        let sessionId: String

        let sequence: Int64

        let consent: Int64
        let storedAtMillis: Int64
        let visualFrameId: String
        let contentHash: String
        let width: Int
        let height: Int
        let byteSize: Int
        let format: String
        let privacyState: String
        let captureReason: String
        let scope: String
        let screenId: String?
    }

    struct Draft { let name: String; let header: Header; let fileBytes: Int }

    final class Send {
        let name: String
        let header: Header
        let jpeg: Data
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        init(name: String, header: Header, jpeg: Data) { self.name = name; self.header = header; self.jpeg = jpeg }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

        func begin(_ t: URLSessionTask) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            task = t
            return true
        }
        func cancel() {
            lock.lock(); cancelled = true; let t = task; lock.unlock()
            t?.cancel()
        }
    }

    enum Settlement { case delivered, refused, retry, neverSent }

    private struct Ledger: Codable {
        var attempts: [String: Int] = [:]
        var lost: [String: Int] = [:]

        var gone: Set<String> = []

        var queue: String?
    }
    private struct Entry { let header: Header; let fileBytes: Int }
    private enum PendingErase { case none, withdrawn, everything }

    static let maxFiles = 120
    static let maxBytes = 16 * 1024 * 1024
    static let maxAttempts = 100
    static let maxAgeMillis: Int64 = 7 * 24 * 3600 * 1000
    private static let suffix = ".tsframes", picture = ".frame", partial = ".tmp", ledgerName = "counts.json"

    weak var domain: GovernedDomain?
    let directory: URL
    private let queueURL: URL
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var ledger = Ledger()
    private var sending: [String: Send] = [:]
    private var loaded = false

    private var owed = PendingErase.none

    var now: () -> Date = Date.init
    var fileLimit = PictureStore.maxFiles
    var byteLimit = PictureStore.maxBytes

    static var failRemoveForTesting: ((String) -> Bool)?

    init(queue: URL) {
        queueURL = queue
        let name = queue.lastPathComponent.precomposedStringWithCanonicalMapping
        directory = queue.deletingLastPathComponent()
            .appendingPathComponent("." + ChunkBounds.sha256Hex(Data(name.utf8)) + Self.suffix)
    }

    func prepare(_ jpeg: Data, facts: VisualFrameFacts, projectId: String, sessionId: String,
                 sequence: Int64, screenId: String?) -> Draft? {
        let queue = domain?.admitsCapture == true ? domain?.pictureGeneration() : nil
        lock.lock(); defer { lock.unlock() }

        guard let domain, domain.admitsCapture, let consent = domain.revision, let queue,
              readyLocked(), eraseOthersLocked(queue), ledger.gone.isEmpty,
              facts.privacyState == FrameBudgets.privacyState,
              jpeg.count == facts.byteSize, jpeg.count <= FrameBudgets.maxFrameBytes,
              ChunkBounds.sha256Hex(jpeg) == facts.contentHash else {
            countLocked(.notStored)
            saveLocked()
            return nil
        }
        let at = Int64(now().timeIntervalSince1970 * 1000)
        let header = Header(projectId: projectId, sessionId: sessionId, sequence: sequence, consent: consent,
                            storedAtMillis: at, visualFrameId: facts.visualFrameId, contentHash: facts.contentHash,
                            width: facts.width, height: facts.height, byteSize: facts.byteSize, format: facts.format,
                            privacyState: facts.privacyState, captureReason: facts.captureReason, scope: facts.scope,
                            screenId: screenId)
        let name = String(format: "%015lld-", at) + queue + "-" + UUID().uuidString.lowercased()
        ledger.queue = queue
        let path = directory.appendingPathComponent(name + Self.partial).path
        do {
            var file = try JSONEncoder().encode(header)
            file.append(0x0A)
            file.append(jpeg)
            try makeDirectory()
            try writePrivately(file, to: path)
            return Draft(name: name, header: header, fileBytes: file.count)
        } catch {
            unlink(path)
            countLocked(.notStored)
            saveLocked()
            return nil
        }
    }

    func commit(_ draft: Draft) {
        lock.lock(); defer { lock.unlock() }
        let from = directory.appendingPathComponent(draft.name + Self.partial).path
        guard owed == .none, let domain, domain.admitsCapture, domain.revision == draft.header.consent,
              rename(from, path(draft.name)) == 0 else {
            settleLocked([draft.name + Self.partial], .notStored)
            return
        }
        entries[draft.name] = Entry(header: draft.header, fileBytes: draft.fileBytes)
        evictLocked(keeping: draft.name)
    }

    func discard(_ draft: Draft) {
        lock.lock(); defer { lock.unlock() }
        settleLocked([draft.name + Self.partial], .eventNotStored)
    }

    private func evictLocked(keeping newest: String) {
        var bytes = entries.values.reduce(0) { $0 + $1.fileBytes }
        var out: [String] = []
        for name in entries.keys.sorted() where name != newest && sending[name] == nil {
            guard entries.count - out.count > fileLimit || bytes > byteLimit else { break }
            bytes -= entries[name]?.fileBytes ?? 0
            out.append(name)
        }
        if !out.isEmpty { settleLocked(out, .storageFull) }
    }

    func claim(projectId: String, unless blocked: (Header) -> Bool) -> Send? {
        lock.lock(); defer { lock.unlock() }
        guard let domain, domain.admitsCapture, let consent = domain.revision, readyLocked(), !entries.isEmpty,

              case .read(let queue) = GovernedDomain.generationOnDisk(queueURL),
              eraseOthersLocked(queue) else { return nil }
        let cutoff = Int64(now().timeIntervalSince1970 * 1000) - Self.maxAgeMillis
        settleLocked(entries.filter { $0.value.header.consent != consent }.map(\.key), .withdrawn)
        settleLocked(entries.filter { $0.value.header.storedAtMillis < cutoff && sending[$0.key] == nil }.map(\.key), .expired)

        settleLocked(entries.keys.filter { (ledger.attempts[$0] ?? 0) >= Self.maxAttempts && sending[$0] == nil },
                     .attemptsExhausted)
        let want = projectId.lowercased()
        let order = entries.keys.sorted { (ledger.attempts[$0] ?? 0, $0) < (ledger.attempts[$1] ?? 0, $1) }
        for name in order {
            guard sending[name] == nil, let header = entries[name]?.header,
                  header.projectId.lowercased() == want, !blocked(header) else { continue }
            guard let file = Self.read(path(name)) else { return nil }
            guard case .data(let bytes) = file, let (stored, jpeg) = Self.split(bytes), stored == header,
                  jpeg.count == header.byteSize, ChunkBounds.sha256Hex(jpeg) == header.contentHash else {
                settleLocked([name], .damaged)
                continue
            }
            ledger.attempts[name, default: 0] += 1

            saveLocked()
            let send = Send(name: name, header: header, jpeg: jpeg)
            sending[name] = send
            return send
        }
        return nil
    }

    func finish(_ send: Send, _ how: Settlement) {
        lock.lock(); defer { lock.unlock() }
        guard sending[send.name] === send else { return }
        sending[send.name] = nil
        switch how {
        case .delivered: settleLocked([send.name], nil)
        case .refused: settleLocked([send.name], .refused)
        case .neverSent:
            ledger.attempts[send.name, default: 1] -= 1
            saveLocked()
        case .retry:
            if ledger.attempts[send.name, default: 0] >= Self.maxAttempts { settleLocked([send.name], .attemptsExhausted) }
        }
    }

    var report: PictureReport {
        lock.lock(); defer { lock.unlock() }
        _ = readyLocked()
        return PictureReport(waiting: entries.count, lost: ledger.lost)
    }

    @discardableResult
    func withdraw() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if owed == .none { owed = .withdrawn }
        return finishEraseLocked()
    }

    func erase() -> Bool {
        lock.lock(); defer { lock.unlock() }
        owed = .everything
        return finishEraseLocked()
    }

    func keep(_ generation: String?) {
        lock.lock(); defer { lock.unlock() }
        _ = eraseOthersLocked(generation)
    }

    private func eraseOthersLocked(_ generation: String?) -> Bool {
        if owed == .withdrawn { return finishEraseLocked() }
        var bound = Set(entries.keys.map(Self.queue(of:)))
        var counted = ledger.queue
        if !loaded, directoryState() == .present {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            where n.hasSuffix(Self.picture) || n.hasSuffix(Self.partial) { bound.insert(Self.queue(of: n)) }
            if case .data(let bytes)? = Self.read(directory.appendingPathComponent(Self.ledgerName).path) {
                counted = (try? JSONDecoder().decode(Ledger.self, from: bytes))?.queue
            }
        }
        if let counted { bound.insert(counted) }
        if bound.contains(where: { $0 != generation }) { owed = .everything }
        return finishEraseLocked()
    }

    private static func queue(of name: String) -> String {
        let bare = name.hasSuffix(picture) ? name.dropLast(picture.count)
            : name.hasSuffix(partial) ? name.dropLast(partial.count) : name[...]
        return String(bare.dropFirst(16).dropLast(37))
    }

    private func finishEraseLocked() -> Bool {
        guard owed != .none else { return true }
        for s in sending.values { s.cancel() }
        sending = [:]
        let at = directoryState()

        guard at != .absent, at != .foreign else {
            entries = [:]
            if owed == .everything { ledger = Ledger() } else { ledger.queue = nil }
            loaded = true; owed = .none
            return true
        }
        guard at == .present,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        if owed == .withdrawn {
            if !loaded {
                guard let disk = ledgerWithDiskLocked() else { return false }
                ledger = disk; loaded = true
            }
            let pictures = names.filter { $0.hasSuffix(Self.picture) || $0.hasSuffix(Self.partial) }
                .map { $0.hasSuffix(Self.picture) ? String($0.dropLast(Self.picture.count)) : $0 }
            ledger.gone.formIntersection(pictures)

            ledger.queue = nil
            settleLocked(pictures, .withdrawn)
            if pictures.isEmpty { saveLocked() }
            guard ledger.gone.isEmpty else { return false }
            entries = [:]
        } else {
            entries = [:]
            var clean = true
            for n in names where !Self.remove(directory.appendingPathComponent(n).path) { clean = false }
            guard clean, rmdir(directory.path) == 0 else { return false }
            ledger = Ledger()
        }
        loaded = true; owed = .none
        return true
    }

    private func path(_ name: String) -> String {
        directory.appendingPathComponent(name.hasSuffix(Self.partial) ? name : name + Self.picture).path
    }

    private static func remove(_ path: String) -> Bool {
        if failRemoveForTesting?(path) == true { return false }
        return unlink(path) == 0 || errno == ENOENT
    }

    private func countLocked(_ why: PictureLoss, _ n: Int = 1) { ledger.lost[why.rawValue, default: 0] += n }

    private func settleLocked(_ names: [String], _ why: PictureLoss?) {
        guard !names.isEmpty else { return }
        let fresh = names.filter { !ledger.gone.contains($0) }
        if let why, !fresh.isEmpty { countLocked(why, fresh.count) }
        for n in names {
            ledger.gone.insert(n)
            ledger.attempts[n] = nil
            entries[n] = nil
            sending.removeValue(forKey: n)?.cancel()
        }
        if saveLocked() || why == nil || why == .withdrawn { deleteLocked(names) }
    }

    private func deleteLocked(_ names: [String]) {
        for n in names where Self.remove(path(n)) { ledger.gone.remove(n) }
    }

    private enum DirectoryState { case absent, present, foreign, unknown }
    private func directoryState() -> DirectoryState {
        var st = stat()
        guard lstat(directory.path, &st) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .absent : .unknown }
        return st.st_mode & S_IFMT == S_IFDIR ? .present : .foreign
    }

    private func readyLocked() -> Bool {
        guard finishEraseLocked() else { return false }
        if loaded {
            if !ledger.gone.isEmpty, saveLocked() { deleteLocked(Array(ledger.gone)) }
            return true
        }
        switch directoryState() {
        case .absent: loaded = true; return true
        case .foreign, .unknown: return false
        case .present: break
        }
        guard let disk = ledgerWithDiskLocked(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        var found: [String: Entry] = [:], halves: [String] = [], damaged: [String] = [], again: [String] = []
        for file in names {
            if file.hasSuffix(Self.partial) {
                if disk.gone.contains(file) { again.append(file) } else { halves.append(file) }
            } else if file.hasSuffix(Self.picture) {
                let name = String(file.dropLast(Self.picture.count))
                if disk.gone.contains(name) { again.append(name); continue }
                guard let read = Self.read(path(name)) else { return false }
                if case .data(let bytes) = read, let (header, _) = Self.split(bytes) {
                    found[name] = Entry(header: header, fileBytes: bytes.count)
                } else { damaged.append(name) }
            }
        }
        entries = found
        ledger = disk
        ledger.gone = Set(again)
        ledger.attempts = ledger.attempts.filter { found[$0.key] != nil }
        loaded = true
        settleLocked(again, nil)
        settleLocked(halves, .interrupted)
        settleLocked(damaged, .damaged)
        evictLocked(keeping: "")
        return true
    }

    private func ledgerWithDiskLocked() -> Ledger? {
        guard let file = Self.read(directory.appendingPathComponent(Self.ledgerName).path) else { return nil }
        guard case .data(let bytes) = file else { return ledger }
        var sum = ledger
        if var disk = try? JSONDecoder().decode(Ledger.self, from: bytes) {
            disk.lost.merge(ledger.lost) { $0 + $1 }
            sum = disk
        } else {
            sum.lost[PictureLoss.countsUnreadable.rawValue, default: 0] += 1
        }
        return sum
    }

    @discardableResult
    private func saveLocked() -> Bool {
        let at = directoryState()
        if at == .absent { return true }

        guard loaded, at == .present, let bytes = try? JSONEncoder().encode(ledger) else { return false }
        let tmp = directory.appendingPathComponent(Self.ledgerName + ".new").path
        guard (try? writePrivately(bytes, to: tmp)) != nil,
              rename(tmp, directory.appendingPathComponent(Self.ledgerName).path) == 0 else {
            unlink(tmp); return false
        }
        return true
    }

    private enum FileBytes { case data(Data), absent }

    private static func read(_ path: String) -> FileBytes? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return errno == ENOENT ? .absent : nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }

        let limit = min(Int(st.st_size), 2 * FrameBudgets.maxFrameBytes)
        var bytes = Data(count: limit), at = 0
        while at < limit {
            let n = bytes.withUnsafeMutableBytes { readBytes(fd, $0.baseAddress! + at, limit - at) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { return nil }
            if n == 0 { break }
            at += n
        }
        return .data(bytes.prefix(at))
    }

    private static func split(_ file: Data) -> (Header, Data)? {
        guard let end = file.firstIndex(of: 0x0A),
              let header = try? JSONDecoder().decode(Header.self, from: file[file.startIndex..<end]) else { return nil }
        return (header, Data(file[(end + 1)...]))
    }

    private func makeDirectory() throws {
        if directoryState() != .present {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        #if canImport(Darwin)

        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        #endif
    }

    private func writePrivately(_ bytes: Data, to path: String) throws {
        unlink(path)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        #if os(iOS)
        let of = try? FileManager.default.attributesOfItem(atPath: queueURL.path)
        let own = of?[.protectionKey] as? FileProtectionType
        try FileManager.default.setAttributes([.protectionKey: own ?? .completeUntilFirstUserAuthentication],
                                              ofItemAtPath: path)
        #endif
        var at = 0
        while at < bytes.count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + at, bytes.count - at) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw CocoaError(.fileWriteOutOfSpace) }
            at += n
        }
    }
}

private func readBytes(_ fd: Int32, _ into: UnsafeMutableRawPointer, _ n: Int) -> Int { read(fd, into, n) }
