import Foundation

public enum NetworkPolicy {
    public enum Method: String, Encodable, CaseIterable {
        case get = "GET", post = "POST", put = "PUT", patch = "PATCH"
        case delete = "DELETE", head = "HEAD", options = "OPTIONS"
    }

    public enum Scheme: String, Encodable, CaseIterable { case http, https }

    public enum SourceLayer: String, Encodable, CaseIterable {
        case urlsession
        case nativeOther = "native_other"
    }

    public enum ErrorClass: String, Encodable, CaseIterable {
        case dns, tls, timeout, connection, cancelled, other
    }

    public enum ProtocolHint: String, Encodable, CaseIterable { case h1, h2, h3, unknown }

    public enum Outcome: String, Encodable, CaseIterable { case success, failure, cancelled }

    public enum Completion: Equatable {
        case response(status: Int)

        /// No response was received. The class, never a message.
        case failure(ErrorClass)
    }

    public struct Classified: Equatable {
        public let status: Int?
        public let outcome: Outcome
        public let errorClass: ErrorClass?
    }

    public static let idMax = 64
    public static let hostMax = 255
    public static let routeTemplateMax = 512
    public static let durationMsMax = 3_600_000

    public static let durationExceedsNativeInterval = "duration_exceeds_native_interval"

    public static let nativeIntervalSlackMs = 1

    public static let statusMin = 100
    public static let statusMax = 599

    public static func classify(_ completion: Completion) -> Classified? {
        switch completion {
        case .response(let status):
            guard status >= statusMin, status <= statusMax else { return nil }
            return Classified(status: status, outcome: .success, errorClass: nil)
        case .failure(let cls):
            return Classified(status: nil,
                              outcome: cls == .cancelled ? .cancelled : .failure,
                              errorClass: cls)
        }
    }

    public static func errorClass(forURLErrorCode code: Int) -> ErrorClass {
        switch code {
        case -1001: return .timeout
        case -999:  return .cancelled
        case -1003, -1006: return .dns

        case -1206 ... -1200: return .tls

        case -1004, -1005, -1009: return .connection
        default: return .other
        }
    }
}
