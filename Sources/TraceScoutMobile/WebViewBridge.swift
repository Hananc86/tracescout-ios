import Foundation
#if canImport(WebKit)
import WebKit

public final class WebViewBridge: NSObject, WKScriptMessageHandler {
    public static var helloKind: String { WebViewMessageAdmission.helloKind }
    public static var postureKind: String { WebViewMessageAdmission.postureKind }

    private let expectedSegmentId: String
    private let nativeSessionId: String
    private let onSegment: (Segment) -> Void

    private let binding = WebViewMessageAdmission.Binding()

    public private(set) var refusalCounts: [String: Int] = [:]
    public private(set) var lastRefusal: WebViewMessageAdmission.Refusal?

    public var isBoundToAWebView: Bool { binding.isBound }

    public struct Segment {
        public let segmentId: String
        public let nativeSessionId: String
        public let level: PrivacyLevel
        public let browserPrivacyStatus: String?
    }

    public init(expectedSegmentId: String, nativeSessionId: String,
                onSegment: @escaping (Segment) -> Void) {
        self.expectedSegmentId = expectedSegmentId
        self.nativeSessionId = nativeSessionId
        self.onSegment = onSegment
    }

    @discardableResult
    public func bind(to webView: WKWebView) -> Bool {
        binding.bind(webView)
    }

    public static func newSegmentId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    public func userContentController(_ controller: WKUserContentController,
                                      didReceive message: WKScriptMessage) {
        let senderView = message.webView
        let sender = senderView.map(WebViewMessageAdmission.SenderIdentity.init)

        switch WebViewMessageAdmission.decide(kind: message.name,
                                              body: message.body,
                                              expectedSegmentId: expectedSegmentId,
                                              sender: sender,
                                              admitted: binding.state) {
        case .refuse(let why):
            lastRefusal = why
            refusalCounts[why.rawValue, default: 0] += 1
            return
        case .admit(let a):

            onSegment(Segment(segmentId: a.segmentId,
                              nativeSessionId: nativeSessionId,
                              level: a.level,
                              browserPrivacyStatus: a.browserPrivacyStatus))
        }
    }
}
#endif
