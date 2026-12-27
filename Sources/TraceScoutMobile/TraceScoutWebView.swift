import Foundation

#if canImport(WebKit)
import WebKit
#if canImport(UIKit)
import UIKit

/// The platform view `TraceScoutWebView` is built on.
public typealias TraceScoutPlatformView = UIView
#elseif canImport(AppKit)
import AppKit

/// The platform view `TraceScoutWebView` is built on.
public typealias TraceScoutPlatformView = NSView
#endif

final class TraceScoutBackingWebView: WKWebView {
    nonisolated(unsafe) let ownedController: WKUserContentController

    nonisolated(unsafe) private(set) var controllerIntact = false

    nonisolated init(frame: CGRect, hostConfiguration: WKWebViewConfiguration) {
        let owned = (hostConfiguration.copy() as? WKWebViewConfiguration)
            ?? WKWebViewConfiguration()
        let controller = WKUserContentController()
        owned.userContentController = controller
        self.ownedController = controller
        super.init(frame: frame, configuration: owned)

        controllerIntact = super.configuration.userContentController === controller
    }

    required init?(coder: NSCoder) { return nil }

    override var configuration: WKWebViewConfiguration {
        let copy = super.configuration
        copy.userContentController = WKUserContentController()
        return copy
    }

    override var uiDelegate: WKUIDelegate? {
        get { nil }
        set { }
    }
}

extension WebViewAttach {
    static func controller(of webView: WKWebView) -> WKUserContentController {
        if let backing = webView as? TraceScoutBackingWebView {
            return backing.ownedController
        }
        return webView.configuration.userContentController
    }
}

public protocol TraceScoutWebViewNavigationObserver: AnyObject {
    func webViewDidStartNavigation(_ view: TraceScoutWebView)
    func webViewDidFinishNavigation(_ view: TraceScoutWebView)
    func webView(_ view: TraceScoutWebView, didFailNavigation error: Error)

    func webView(_ view: TraceScoutWebView, shouldAllow request: URLRequest,
                 inMainFrame: Bool) -> Bool
}

public extension TraceScoutWebViewNavigationObserver {
    func webViewDidStartNavigation(_ view: TraceScoutWebView) {}
    func webViewDidFinishNavigation(_ view: TraceScoutWebView) {}
    func webView(_ view: TraceScoutWebView, didFailNavigation error: Error) {}
    func webView(_ view: TraceScoutWebView, shouldAllow request: URLRequest,
                 inMainFrame: Bool) -> Bool { true }
}

public final class TraceScoutWebView: TraceScoutPlatformView {
    nonisolated(unsafe) let backing: TraceScoutBackingWebView

    private let relay = NavigationRelay()

    /// A weak reference to the navigation observer.
    public weak var navigationObserver: TraceScoutWebViewNavigationObserver?

    public init(frame: CGRect,
                configuration: WKWebViewConfiguration = WKWebViewConfiguration(),
                contentRuleLists: [WKContentRuleList] = []) {
        let bounds = CGRect(origin: .zero, size: frame.size)
        backing = WebViewAttach.makeBackingWebView(frame: bounds,
                                                   configuration: configuration)
        for list in contentRuleLists {
            backing.ownedController.add(list)
        }
        super.init(frame: frame)
        #if canImport(UIKit)
        backing.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        #elseif canImport(AppKit)
        backing.autoresizingMask = [.width, .height]
        #endif
        addSubview(backing)
        relay.owner = self
        backing.navigationDelegate = relay
    }

    public required init?(coder: NSCoder) { return nil }

    public func load(_ request: URLRequest) { backing.load(request) }

    public func loadHTMLString(_ html: String, baseURL: URL?) {
        backing.loadHTMLString(html, baseURL: baseURL)
    }

    public func reload() { backing.reload() }
    public func stopLoading() { backing.stopLoading() }
    public func goBack() { backing.goBack() }
    public func goForward() { backing.goForward() }

    public var canGoBack: Bool { backing.canGoBack }
    public var canGoForward: Bool { backing.canGoForward }
    public var isLoading: Bool { backing.isLoading }
    public var estimatedProgress: Double { backing.estimatedProgress }
    public var url: URL? { backing.url }
    public var title: String? { backing.title }

    public func addUserScript(_ script: WKUserScript) {
        backing.ownedController.addUserScript(script)
    }

    public func add(_ contentRuleList: WKContentRuleList) {
        backing.ownedController.add(contentRuleList)
    }

    /// Withdraw one of the host's own content rule lists.
    public func remove(_ contentRuleList: WKContentRuleList) {
        backing.ownedController.remove(contentRuleList)
    }

    public func removeAllContentRuleLists() {
        backing.ownedController.removeAllContentRuleLists()
    }

    /// Evaluate JavaScript in the page world of this view.
    public func evaluateJavaScript(_ javaScript: String,
                                   completionHandler: ((Any?, Error?) -> Void)? = nil) {
        backing.evaluateJavaScript(javaScript, completionHandler: completionHandler)
    }

    private final class NavigationRelay: NSObject, WKNavigationDelegate {
        weak var owner: TraceScoutWebView?

        func webView(_ webView: WKWebView,
                     didStartProvisionalNavigation navigation: WKNavigation!) {
            guard let owner = owner else { return }
            owner.navigationObserver?.webViewDidStartNavigation(owner)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let owner = owner else { return }
            owner.navigationObserver?.webViewDidFinishNavigation(owner)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                     withError error: Error) {
            guard let owner = owner else { return }
            owner.navigationObserver?.webView(owner, didFailNavigation: error)
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            guard let owner = owner else { return }
            owner.navigationObserver?.webView(owner, didFailNavigation: error)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let owner = owner, let observer = owner.navigationObserver else {
                return decisionHandler(.allow)
            }
            let main = navigationAction.targetFrame?.isMainFrame ?? false
            let allow = observer.webView(owner, shouldAllow: navigationAction.request,
                                         inMainFrame: main)
            decisionHandler(allow ? .allow : .cancel)
        }
    }
}

public extension WebViewHandshake {
    @discardableResult
    func install(on view: TraceScoutWebView,
                 captureEnabled: Bool,
                 screenNeverRecord: Bool) -> WebViewAttach.InstallOutcome {
        install(on: view.backing, captureEnabled: captureEnabled,
                screenNeverRecord: screenNeverRecord)
    }
}
#endif
