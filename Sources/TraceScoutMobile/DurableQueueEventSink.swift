import Foundation

public final class DurableQueueEventSink: EventSink, AcknowledgingEventSink, GovernedEventSink {
    public enum SinkError: Error, Equatable {
        case notRepresentable(eventId: String, eventType: String)

        /// The record could not be appended to durable storage.
        case appendFailed(eventId: String, eventType: String)

        case admissionUnconfirmed(eventId: String, eventType: String)
    }

    private let queue: DurableEventQueue

    public var onError: ((SinkError) -> Void)?

    public var onEviction: ((EvictionResult) -> Void)?

    public init(queue: DurableEventQueue,
                onError: ((SinkError) -> Void)? = nil,
                onEviction: ((EvictionResult) -> Void)? = nil) {
        self.queue = queue
        self.onError = onError
        self.onEviction = onEviction
    }

    public var durableQueue: DurableEventQueue { queue }

    /// The domain a consent withdrawal or governed reset of this queue uses.
    public var governedDomain: GovernedDomain { queue.governance }

    /// Number of records awaiting delivery.
    public var depth: Int { queue.count }

    public func accept(_ event: MobileEvent) { _ = acceptWithReceipt(event) }

    public func acceptWithReceipt(_ event: MobileEvent) -> SinkReceipt {
        var failure: SinkError?
        var eviction: EvictionResult?
        let receipt = governedDomain.replayAvailability.commit(event, to: queue) {
            let record: QueuedRecord
            do {
                record = try QueuedRecord(event)
            } catch {
                queue.noteNotRepresentable(event)
                failure = .notRepresentable(eventId: event.eventId, eventType: event.eventType.rawValue)
                return .notWritten
            }
            do {
                eviction = try queue.append(record)
                return .stored
            } catch DurableEventQueue.QueueError.admissionUnconfirmed {
                failure = .admissionUnconfirmed(eventId: event.eventId, eventType: event.eventType.rawValue)
                return .unknown
            } catch {
                failure = .appendFailed(eventId: event.eventId, eventType: event.eventType.rawValue)
                if case DurableEventQueue.QueueError.writeFailed = error { return .unknown }
                return .notWritten
            }
        }

        if let failure { onError?(failure) }
        if let eviction { onEviction?(eviction) }
        return receipt
    }
}
