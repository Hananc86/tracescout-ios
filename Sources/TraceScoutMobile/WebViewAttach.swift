import Foundation

public enum WebViewAttach {
    public struct Carrier: Equatable {
        public let segmentId: String
        public let browserPrivacyStatus: String?
        public init(segmentId: String, browserPrivacyStatus: String? = nil) {
            self.segmentId = segmentId
            self.browserPrivacyStatus = browserPrivacyStatus
        }
    }

    public enum Decision: Equatable {
        case admit(Carrier)
        case refuse(String)
    }

    public static let refusedUnsupported = "webview_capture_unsupported"
    public static let refusedOrigin = "origin_not_admitted"
    public static let refusedNoSession = "no_live_session"
    public static let refusedSessionMismatch = "segment_session_mismatch"
    public static let refusedSegmentBound = "segment_already_bound"
    public static let refusedCaptureDisabled = "capture_disabled"
    public static let refusedNeverRecord = "never_record"

    public static let refusedControllerShared = "webview_controller_not_exclusive"

    public static let refusedBridgeNotBound = "webview_bridge_not_bound"

    public static let refusedAttachmentChanged = "webview_attachment_changed"

    public static func decide(capabilitySupported: Bool,
                              captureEnabled: Bool,
                              screenNeverRecord: Bool,
                              policy: [String]?,
                              segmentId: String?,
                              segmentOrigin: String?,
                              nativeSessionIdOfSegment: String?,
                              liveSessionId: String?,
                              segmentBoundElsewhere: Bool,
                              browserPrivacyStatus: String? = nil) -> Decision {
        if !capabilitySupported { return .refuse(refusedUnsupported) }
        if !captureEnabled { return .refuse(refusedCaptureDisabled) }
        if screenNeverRecord { return .refuse(refusedNeverRecord) }
        guard let admitted = WebViewPageIdentity.normalizePolicy(policy), !admitted.isEmpty,
              let origin = WebViewPageIdentity.normalizeOrigin(segmentOrigin),
              admitted.contains(origin) else { return .refuse(refusedOrigin) }
        guard let live = liveSessionId, !live.isEmpty else { return .refuse(refusedNoSession) }
        guard nativeSessionIdOfSegment == live else { return .refuse(refusedSessionMismatch) }
        if segmentBoundElsewhere { return .refuse(refusedSegmentBound) }
        guard let id = segmentId, WebViewPageIdentity.isSegmentId(id) else {
            return .refuse(WebViewPageIdentity.refusedSegmentInvalid)
        }
        return .admit(Carrier(segmentId: id, browserPrivacyStatus: browserPrivacyStatus))
    }

    public enum InstallOutcome: Equatable {
        /// The page-world identity was installed and the isolated hello channel
        /// registered. `segmentId` is the natively minted id for this document.
        case installed(segmentId: String)

        /// Nothing was installed, with a typed reason from the closed set.
        case refused(String)
    }
}

#if canImport(WebKit)
import WebKit

private final class ControllerClaims {
    static let shared = ControllerClaims()

    private struct Claim {
        weak var controller: WKUserContentController?
        weak var owner: WebViewHandshake?
        weak var view: WKWebView?
    }

    enum Grant {
        case granted

        case alreadyMine

        /// Another owner, or another view, holds it.
        case taken
    }

    enum Exclusivity {
        case ownedByThisView

        case notSdkMinted

        case mintedForAnotherView

        case provenShared
    }

    private struct Mint {
        weak var controller: WKUserContentController?
        weak var view: WKWebView?
        var shared = false
    }

    private let lock = NSLock()
    private var claims: [ObjectIdentifier: Claim] = [:]
    private var mints: [ObjectIdentifier: Mint] = [:]

    func mint(_ controller: WKUserContentController, for view: WKWebView) {
        lock.lock()
        defer { lock.unlock() }
        mints = mints.filter { $0.value.controller != nil }
        mints[ObjectIdentifier(controller)] = Mint(controller: controller, view: view)
    }

    func exclusivity(of controller: WKUserContentController,
                     view: WKWebView) -> Exclusivity {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(controller)
        guard let mint = mints[key], mint.controller === controller else {
            return .notSdkMinted
        }
        if mint.shared { return .provenShared }
        if let bound = mint.view {
            return bound === view ? .ownedByThisView : .mintedForAnotherView
        }
        mints[key] = Mint(controller: controller, view: view)
        return .ownedByThisView
    }

    func markShared(_ controller: WKUserContentController) {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(controller)
        if var mint = mints[key], mint.controller === controller {
            mint.shared = true
            mints[key] = mint
        } else {
            mints[key] = Mint(controller: controller, view: nil, shared: true)
        }
    }

    func claim(_ controller: WKUserContentController,
               owner: WebViewHandshake, view: WKWebView) -> Grant {
        lock.lock()
        defer { lock.unlock() }
        claims = claims.filter {
            $0.value.controller != nil && ($0.value.owner != nil || $0.value.view != nil)
        }
        let key = ObjectIdentifier(controller)
        if let held = claims[key], held.controller === controller {
            if held.owner === owner, held.view === view { return .alreadyMine }
            if held.owner != nil || held.view != nil { return .taken }
        }
        claims[key] = Claim(controller: controller, owner: owner, view: view)
        return .granted
    }

    func release(_ controller: WKUserContentController, owner: WebViewHandshake) {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(controller)
        guard let held = claims[key], held.controller === controller,
              held.owner === owner else { return }
        claims[key] = nil
    }

    func releaseAll(owner: WebViewHandshake) {
        lock.lock()
        defer { lock.unlock() }
        claims = claims.filter { $0.value.controller != nil && $0.value.owner !== owner }
    }

    func isHeld(_ controller: WKUserContentController) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let held = claims[ObjectIdentifier(controller)],
              held.controller === controller else { return false }
        return held.owner != nil || held.view != nil
    }
}

extension WebViewAttach {
    static func makeWebView(
        frame: CGRect,
        configuration: WKWebViewConfiguration = WKWebViewConfiguration()
    ) -> WKWebView {
        makeBackingWebView(frame: frame, configuration: configuration)
    }

    static func makeBackingWebView(
        frame: CGRect,
        configuration: WKWebViewConfiguration = WKWebViewConfiguration()
    ) -> TraceScoutBackingWebView {
        let webView = TraceScoutBackingWebView(frame: frame,
                                               hostConfiguration: configuration)

        if webView.controllerIntact {
            ControllerClaims.shared.mint(webView.ownedController, for: webView)
        }
        return webView
    }
}

public final class WebViewHandshake: NSObject, WKScriptMessageHandler {
    public static let isolatedWorldName = "TraceScoutMobile"

    static var isolatedWorldAvailable: Bool {
        if #available(iOS 14.0, macOS 11.0, *) { return true }
        return false
    }

    private let admittedOrigins: [String]
    private let nativeSessionId: String
    private let liveSessionId: () -> String?
    private let onSegment: (WebViewBridge.Segment) -> Void

    private var segmentId: String
    private var bridge: WebViewBridge
    private weak var webView: WKWebView?

    private var installedScripts: [WKUserScript] = []

    private var scriptAnchor: Int?

    private var statedConsent: (captureEnabled: Bool, screenNeverRecord: Bool)?

    private var authorityGeneration = 0

    private func commitGrantedConsent() {
        statedConsent = (captureEnabled: true, screenNeverRecord: false)
    }

    public private(set) var sharedControllerWitnessed = 0

    private(set) var subframeMessagesRefused = 0

    public var currentSegmentId: String { segmentId }

    private final class AdmittedBox { var last: WebViewBridge.Segment? }
    private let admitted: AdmittedBox

    func admittedSegment(in root: TraceScoutPlatformView) -> WebViewSegmentStamp? {
        guard let owned = webView, owned.isDescendant(of: root),
              let consent = statedConsent, consent.captureEnabled, !consent.screenNeverRecord,
              let url = owned.url,
              let origin = WebViewPageIdentity.normalizedOrigin(of: url),
              let policy = WebViewPageIdentity.normalizePolicy(admittedOrigins),
              policy.contains(origin),
              let s = admitted.last, s.segmentId == segmentId,
              sessionStillLive() == nil else { return nil }
        return WebViewSegmentStamp(segmentId: s.segmentId,
                                   nativeSessionId: s.nativeSessionId,
                                   browserPrivacyStatus: s.browserPrivacyStatus)
    }

    public init(admittedOrigins: [String],
                nativeSessionId: String,
                liveSessionId: @escaping () -> String?,
                onSegment: @escaping (WebViewBridge.Segment) -> Void) {
        self.admittedOrigins = admittedOrigins
        self.nativeSessionId = nativeSessionId
        self.liveSessionId = liveSessionId
        let box = AdmittedBox()
        self.admitted = box
        let wrapped: (WebViewBridge.Segment) -> Void = { seg in
            box.last = seg
            onSegment(seg)
        }
        self.onSegment = wrapped
        let minted = WebViewBridge.newSegmentId()
        self.segmentId = minted
        self.bridge = WebViewBridge(expectedSegmentId: minted,
                                    nativeSessionId: nativeSessionId,
                                    onSegment: wrapped)
        super.init()
    }

    private func sessionStillLive() -> String? {
        guard let live = liveSessionId(), !live.isEmpty else {
            return WebViewAttach.refusedNoSession
        }
        guard live == nativeSessionId else {
            return WebViewAttach.refusedSessionMismatch
        }
        return nil
    }

    private func replaceOwnScripts(_ controller: WKUserContentController,
                                   with replacements: [WKUserScript]) {
        let mine = installedScripts
        var kept: [WKUserScript] = []
        var found: Int?
        for candidate in controller.userScripts {
            if mine.contains(where: { $0 === candidate || $0.source == candidate.source }) {
                if found == nil { found = kept.count }
            } else {
                kept.append(candidate)
            }
        }
        let at = min(found ?? scriptAnchor ?? kept.count, kept.count)
        scriptAnchor = at
        controller.removeAllUserScripts()
        for script in kept[..<at] { controller.addUserScript(script) }
        for script in replacements { controller.addUserScript(script) }
        for script in kept[at...] { controller.addUserScript(script) }
        installedScripts = replacements
    }

    @discardableResult
    func install(on webView: WKWebView,
                        captureEnabled: Bool,
                        screenNeverRecord: Bool) -> WebViewAttach.InstallOutcome {
        authorityGeneration += 1
        let generation = authorityGeneration
        if !captureEnabled || screenNeverRecord {
            let reason = captureEnabled
                ? WebViewAttach.refusedNeverRecord
                : WebViewAttach.refusedCaptureDisabled
            if self.webView === webView {
                statedConsent = (captureEnabled: captureEnabled,
                                 screenNeverRecord: screenNeverRecord)
                if case .refused(let disarm) = invalidate(captureEnabled: captureEnabled,
                                                          screenNeverRecord: screenNeverRecord),
                   disarm == WebViewAttach.refusedBridgeNotBound {
                    return .refused(disarm)
                }
            }
            return .refused(reason)
        }

        if let refusal = sessionStillLive() {
            if generation == authorityGeneration, self.webView === webView {
                replaceOwnScripts(WebViewAttach.controller(of: webView), with: [])
                webView.evaluateJavaScript(WebViewPageIdentity.withdrawSource, completionHandler: nil)
                segmentId = WebViewBridge.newSegmentId()
                bridge = WebViewBridge(expectedSegmentId: segmentId,
                                       nativeSessionId: nativeSessionId, onSegment: onSegment)
                guard bridge.bind(to: webView) else {
                    return .refused(WebViewAttach.refusedBridgeNotBound)
                }
            }
            return .refused(refusal)
        }

        guard authorityGeneration == generation else {
            return .refused(WebViewAttach.refusedAttachmentChanged)
        }

        switch WebViewPageIdentity.plan(capabilitySupported: Self.isolatedWorldAvailable,
                                        policy: admittedOrigins,
                                        segmentId: segmentId) {
        case .refuse(let reason):
            return .refused(reason)
        case .inject(let script, _):

            guard #available(iOS 14.0, macOS 11.0, *) else {
                return .refused(WebViewAttach.refusedUnsupported)
            }

            guard let helloSource = WebViewPageIdentity.helloWithRestoreSignalSource(
                    segmentId: segmentId,
                    handlerName: WebViewBridge.helloKind,
                    restoreHandlerName: WebViewPageIdentity.restoreKind) else {
                return .refused(WebViewPageIdentity.refusedSegmentInvalid)
            }
            let controller = WebViewAttach.controller(of: webView)

            if let bound = self.webView, bound !== webView {
                return .refused(WebViewAttach.refusedSegmentBound)
            }

            let world = WKContentWorld.world(name: Self.isolatedWorldName)
            let hello = WKUserScript(source: helloSource,
                                     injectionTime: .atDocumentStart,
                                     forMainFrameOnly: true,
                                     in: world)
            let user = WKUserScript(source: script,
                                    injectionTime: .atDocumentStart,
                                    forMainFrameOnly: true)

            if sharedControllerWitnessed > 0 {
                return .refused(WebViewAttach.refusedControllerShared)
            }
            switch ControllerClaims.shared.exclusivity(of: controller, view: webView) {
            case .notSdkMinted, .mintedForAnotherView, .provenShared:
                return .refused(WebViewAttach.refusedControllerShared)
            case .ownedByThisView:
                break
            }

            switch ControllerClaims.shared.claim(controller, owner: self, view: webView) {
            case .alreadyMine:

                guard bridge.bind(to: webView) else {
                    return .refused(WebViewAttach.refusedBridgeNotBound)
                }
                if !installedScripts.isEmpty {
                    self.webView = webView
                    commitGrantedConsent()
                    return .installed(segmentId: segmentId)
                }

                commitGrantedConsent()
                replaceOwnScripts(controller, with: [hello, user])
                self.webView = webView
                return .installed(segmentId: segmentId)
            case .taken:
                return .refused(WebViewAttach.refusedControllerShared)
            case .granted:
                break
            }

            guard bridge.bind(to: webView) else {
                ControllerClaims.shared.release(controller, owner: self)
                return .refused(WebViewAttach.refusedBridgeNotBound)
            }

            controller.add(self, contentWorld: world,
                           name: WebViewBridge.helloKind)
            controller.add(self, contentWorld: world,
                           name: WebViewBridge.postureKind)

            controller.add(self, contentWorld: world,
                           name: WebViewPageIdentity.restoreKind)

            scriptAnchor = controller.userScripts.count
            controller.addUserScript(hello)
            controller.addUserScript(user)

            installedScripts = [hello, user]
            self.webView = webView
            commitGrantedConsent()
            return .installed(segmentId: segmentId)
        }
    }

    @discardableResult
    public func invalidate(captureEnabled: Bool = true,
                           screenNeverRecord: Bool = false) -> WebViewAttach.InstallOutcome {
        authorityGeneration += 1
        let generation = authorityGeneration
        let effectiveCapture = captureEnabled && (statedConsent?.captureEnabled ?? true)
        let effectiveNeverRecord =
            screenNeverRecord || (statedConsent?.screenNeverRecord ?? false)

        let minted = WebViewBridge.newSegmentId()
        segmentId = minted
        bridge = WebViewBridge(expectedSegmentId: minted,
                               nativeSessionId: nativeSessionId,
                               onSegment: onSegment)
        guard let webView = webView else { return .refused(WebViewAttach.refusedUnsupported) }

        if !captureEnabled || screenNeverRecord {
            statedConsent = (captureEnabled: effectiveCapture,
                             screenNeverRecord: effectiveNeverRecord)
        }

        replaceOwnScripts(WebViewAttach.controller(of: webView), with: [])
        if !effectiveCapture || effectiveNeverRecord {
            webView.evaluateJavaScript(WebViewPageIdentity.withdrawSource, completionHandler: nil)
        }

        guard bridge.bind(to: webView) else {
            return .refused(WebViewAttach.refusedBridgeNotBound)
        }

        let controller = WebViewAttach.controller(of: webView)
        if sharedControllerWitnessed > 0 {
            return .refused(WebViewAttach.refusedControllerShared)
        }
        switch ControllerClaims.shared.exclusivity(of: controller, view: webView) {
        case .notSdkMinted, .mintedForAnotherView, .provenShared:
            return .refused(WebViewAttach.refusedControllerShared)
        case .ownedByThisView:
            break
        }

        if let refusal = sessionStillLive() {
            if authorityGeneration == generation,
               self.webView === webView, segmentId == minted {
                webView.evaluateJavaScript(WebViewPageIdentity.withdrawSource, completionHandler: nil)
            }
            return .refused(refusal)
        }

        guard self.webView === webView, segmentId == minted else {
            return .refused(WebViewAttach.refusedAttachmentChanged)
        }
        switch ControllerClaims.shared.exclusivity(of: controller, view: webView) {
        case .notSdkMinted, .mintedForAnotherView, .provenShared:
            return .refused(WebViewAttach.refusedAttachmentChanged)
        case .ownedByThisView:
            break
        }

        let replan = WebViewPageIdentity.plan(capabilitySupported: Self.isolatedWorldAvailable,
                                              policy: admittedOrigins,
                                              segmentId: minted)
        guard case .inject(let script, _) = replan else {
            if case .refuse(let reason) = replan { return .refused(reason) }
            return .refused(WebViewPageIdentity.refusedSegmentInvalid)
        }
        if !effectiveCapture { return .refused(WebViewAttach.refusedCaptureDisabled) }
        if effectiveNeverRecord { return .refused(WebViewAttach.refusedNeverRecord) }

        guard #available(iOS 14.0, macOS 11.0, *) else {
            return .refused(WebViewAttach.refusedUnsupported)
        }
        guard let helloSource = WebViewPageIdentity.helloWithRestoreSignalSource(
                segmentId: minted,
                handlerName: WebViewBridge.helloKind,
                restoreHandlerName: WebViewPageIdentity.restoreKind) else {
            return .refused(WebViewPageIdentity.refusedSegmentInvalid)
        }
        replaceOwnScripts(controller, with: [
            WKUserScript(source: helloSource, injectionTime: .atDocumentStart,
                         forMainFrameOnly: true,
                         in: WKContentWorld.world(name: Self.isolatedWorldName)),
            WKUserScript(source: script, injectionTime: .atDocumentStart,
                         forMainFrameOnly: true),
        ])
        return .installed(segmentId: minted)
    }

    public func detach() {
        authorityGeneration += 1
        restoreAttachmentGeneration += 1
        if restoreInFlight { lastRestoreOutcome = .superseded }
        restoreInFlight = false
        restoreQueuedFrame = nil
        let minted = WebViewBridge.newSegmentId()
        segmentId = minted

        bridge = WebViewBridge(expectedSegmentId: minted,
                               nativeSessionId: nativeSessionId,
                               onSegment: onSegment)

        guard let webView = webView else {
            ControllerClaims.shared.releaseAll(owner: self)
            installedScripts = []
            scriptAnchor = nil
            return
        }
        let controller = WebViewAttach.controller(of: webView)
        replaceOwnScripts(controller, with: [])

        webView.evaluateJavaScript(WebViewPageIdentity.withdrawSource, completionHandler: nil)
        if #available(iOS 14.0, macOS 11.0, *) {
            let world = WKContentWorld.world(name: Self.isolatedWorldName)
            controller.removeScriptMessageHandler(forName: WebViewBridge.helloKind,
                                                  contentWorld: world)
            controller.removeScriptMessageHandler(forName: WebViewBridge.postureKind,
                                                  contentWorld: world)
            controller.removeScriptMessageHandler(forName: WebViewPageIdentity.restoreKind,
                                                  contentWorld: world)
        }
        ControllerClaims.shared.release(controller, owner: self)
        scriptAnchor = nil
        self.webView = nil
    }

    public func userContentController(_ controller: WKUserContentController,
                                      didReceive message: WKScriptMessage) {
        guard let owned = webView else { return }

        if let sender = message.webView, sender !== owned {
            sharedControllerWitnessed += 1
            ControllerClaims.shared.markShared(controller)
            replaceOwnScripts(controller, with: [])
            return
        }
        guard message.webView === owned else { return }
        if !message.frameInfo.isMainFrame { subframeMessagesRefused += 1 }
        guard message.frameInfo.isMainFrame else { return }
        let o = message.frameInfo.securityOrigin
        var origin = "\(o.protocol)://\(o.host)"
        if o.port != 0 { origin += ":\(o.port)" }
        guard let normalized = WebViewPageIdentity.normalizeOrigin(origin),
              let admitted = WebViewPageIdentity.normalizePolicy(admittedOrigins),
              admitted.contains(normalized) else { return }

        if message.name == WebViewPageIdentity.restoreKind {
            revalidateRestored(owned, controller: controller, frame: message.frameInfo)
            return
        }
        guard sessionStillLive() == nil else { return }
        bridge.userContentController(controller, didReceive: message)
    }

    enum RestoreOutcome: Equatable {
        case refreshed(segmentId: String)

        /// The current document already holds the current segment.
        case alreadyCurrent

        case refused(String)

        /// The attachment, segment or a newer restore overtook this work.
        case superseded
    }
    private(set) var lastRestoreOutcome: RestoreOutcome?
    private(set) var restoreSignals = 0

    private var restoreAttachmentGeneration: UInt64 = 0
    private var restoreInFlight = false
    private var restoreQueuedFrame: WKFrameInfo?

    static let refusedNotArmed = "webview_identity_not_armed"
    static let refusedRestoreConflict = "webview_restore_identity_conflict"

    private func restoreAuthority(_ webView: WKWebView,
                                  _ controller: WKUserContentController) -> String? {
        guard self.webView === webView else { return WebViewAttach.refusedAttachmentChanged }
        guard !installedScripts.isEmpty else { return Self.refusedNotArmed }
        if let consent = statedConsent {
            if !consent.captureEnabled { return WebViewAttach.refusedCaptureDisabled }
            if consent.screenNeverRecord { return WebViewAttach.refusedNeverRecord }
        } else {
            return WebViewAttach.refusedCaptureDisabled
        }
        if sharedControllerWitnessed > 0 { return WebViewAttach.refusedControllerShared }
        guard WebViewAttach.controller(of: webView) === controller else {
            return WebViewAttach.refusedControllerShared
        }
        switch ControllerClaims.shared.exclusivity(of: controller, view: webView) {
        case .notSdkMinted, .mintedForAnotherView, .provenShared:
            return WebViewAttach.refusedControllerShared
        case .ownedByThisView:
            break
        }
        guard bridge.isBoundToAWebView else { return WebViewAttach.refusedBridgeNotBound }
        return sessionStillLive()
    }

    private func restoreStillCurrent(_ webView: WKWebView, minted: String) -> Bool {
        self.webView === webView && segmentId == minted
    }

    private func restoreGate(_ webView: WKWebView, _ controller: WKUserContentController,
                             minted: String) -> RestoreOutcome? {
        guard restoreStillCurrent(webView, minted: minted) else {
            return .superseded
        }
        if let refusal = restoreAuthority(webView, controller) { return .refused(refusal) }
        guard restoreStillCurrent(webView, minted: minted) else {
            return .superseded
        }

        guard !installedScripts.isEmpty, sharedControllerWitnessed == 0 else {
            return .superseded
        }
        return nil
    }

    private func revalidateRestored(_ webView: WKWebView,
                                    controller: WKUserContentController, frame: WKFrameInfo) {
        restoreSignals += 1
        if restoreInFlight {
            restoreQueuedFrame = frame
            return
        }
        restoreInFlight = true
        runRestoreRevalidation(webView, controller: controller, frame: frame)
    }

    private func finishRestore(_ outcome: RestoreOutcome, _ webView: WKWebView?,
                               _ controller: WKUserContentController, generation: UInt64) {
        guard restoreAttachmentGeneration == generation else { return }
        lastRestoreOutcome = outcome
        if let frame = restoreQueuedFrame, let webView = webView, self.webView === webView {
            restoreQueuedFrame = nil
            runRestoreRevalidation(webView, controller: controller, frame: frame)
            return
        }
        restoreQueuedFrame = nil
        restoreInFlight = false
    }

    private func runRestoreRevalidation(_ webView: WKWebView,
                                        controller: WKUserContentController, frame: WKFrameInfo) {
        let generation = restoreAttachmentGeneration
        let minted = segmentId

        guard #available(iOS 14.0, macOS 11.0, *) else {
            return finishRestore(.refused(WebViewAttach.refusedUnsupported), webView, controller, generation: generation)
        }
        if let stop = restoreGate(webView, controller, minted: minted) {
            return finishRestore(stop, webView, controller, generation: generation)
        }
        guard case .inject = WebViewPageIdentity.plan(
                capabilitySupported: Self.isolatedWorldAvailable,
                policy: admittedOrigins, segmentId: minted),
              let hello = WebViewPageIdentity.helloScriptSource(
                segmentId: minted, handlerName: WebViewBridge.helloKind) else {
            return finishRestore(.refused(WebViewPageIdentity.refusedSegmentInvalid),
                                 webView, controller, generation: generation)
        }
        let policy = admittedOrigins
        let world = WKContentWorld.world(name: Self.isolatedWorldName)

        webView.evaluateJavaScript(WebViewPageIdentity.readbackSource,
                                   in: frame, in: .page) { [weak self, weak webView] before in
            guard let self = self, self.restoreAttachmentGeneration == generation else { return }
            guard let webView = webView else {
                return self.finishRestore(.superseded, nil, controller, generation: generation)
            }
            if let stop = self.restoreGate(webView, controller, minted: minted) {
                return self.finishRestore(stop, webView, controller, generation: generation)
            }
            guard let document = WebViewPageIdentity.documentToken(readback: try? before.get()),
                  let stamp = WebViewPageIdentity.restoredScriptSource(
                    segmentId: minted, policy: policy, documentToken: document),
                  let revoke = WebViewPageIdentity.revokeSource(
                    segmentId: minted, documentToken: document) else {
                return self.finishRestore(.refused(Self.refusedRestoreConflict), webView, controller, generation: generation)
            }
            switch WebViewPageIdentity.classify(readback: try? before.get(),
                                                minted: minted, policy: policy) {
            case .told:
                return self.finishRestore(.alreadyCurrent, webView, controller, generation: generation)
            case .notAdmitted:
                return self.finishRestore(.refused(WebViewAttach.refusedOrigin),
                                          webView, controller, generation: generation)
            case .unreadable:
                return self.finishRestore(.refused(Self.refusedRestoreConflict),
                                          webView, controller, generation: generation)
            case .conflict:

                break
            }
            webView.evaluateJavaScript(stamp + WebViewPageIdentity.readbackSource,
                                       in: frame, in: .page) { [weak self, weak webView] after in
                guard let self = self, self.restoreAttachmentGeneration == generation else { return }
                guard let webView = webView else {
                    return self.finishRestore(.superseded, nil, controller, generation: generation)
                }
                if let stop = self.restoreGate(webView, controller, minted: minted) {
                    webView.evaluateJavaScript(revoke + "0;", in: frame, in: .page) { _ in }
                    return self.finishRestore(stop, webView, controller, generation: generation)
                }
                guard WebViewPageIdentity.documentToken(readback: try? after.get()) == document,
                      WebViewPageIdentity.classify(readback: try? after.get(),
                                                   minted: minted,
                                                   policy: policy) == .told else {
                    webView.evaluateJavaScript(revoke + "0;", in: frame, in: .page) { _ in }
                    return self.finishRestore(.refused(Self.refusedRestoreConflict),
                                              webView, controller, generation: generation)
                }
                webView.evaluateJavaScript(hello + "0;", in: frame, in: world) { _ in }
                self.finishRestore(.refreshed(segmentId: minted), webView, controller, generation: generation)
            }
        }
    }
}
#endif
