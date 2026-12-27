import Foundation

public struct CanonicalHierarchy {
    public struct Classified {
        public var node: PolicyNode
        public var parentId: Int?

        public var role: WireNode.Role
        public var visible: Bool?
        public var testTag: String?

        public var scroll: WireNode.WireScroll?

        public init(node: PolicyNode, parentId: Int?, role: WireNode.Role,
                    visible: Bool? = nil, testTag: String? = nil,
                    scroll: WireNode.WireScroll? = nil) {
            self.node = node; self.parentId = parentId; self.role = role
            self.visible = visible; self.testTag = testTag
            self.scroll = scroll
        }
    }

    public struct Result {
        public let nodes: [WireNode]

        public let allowedViewIds: Set<Int>
        public let rootNodeId: Int?
        public let maskedCount: Int
        public let blockedCount: Int
        public let neverRecordCount: Int

        public let prunedSubtreeCount: Int

        public let prunedOrphanCount: Int

        public let duplicateIdCount: Int

        public var allowedViewCount: Int { allowedViewIds.count }
        public var nodeCount: Int { nodes.count }
    }

    public static func resolve(_ classified: [Classified],
                               classDefaults: [String: Treatment] = [:]) -> Result {
        let defaults = SwiftUISurfacePolicy.sanitized(classDefaults: classDefaults)

        var byId: [Int: Classified] = [:]
        var order: [Int] = []
        var duplicates = 0
        for c in classified {
            if byId[c.node.nodeId] == nil {
                byId[c.node.nodeId] = c
                order.append(c.node.nodeId)
            } else {
                duplicates += 1
            }
        }

        var reachable = Set<Int>()
        var unreachable = Set<Int>()
        func isReachable(_ id: Int) -> Bool {
            if reachable.contains(id) { return true }
            if unreachable.contains(id) { return false }
            var seen = Set<Int>()
            var chain: [Int] = []
            var cur: Int? = id
            while let c = cur {
                if seen.contains(c) {
                    unreachable.formUnion(chain)
                    return false
                }
                seen.insert(c)
                chain.append(c)
                guard let node = byId[c] else {
                    unreachable.formUnion(chain)
                    return false
                }
                guard let p = node.parentId else {
                    reachable.formUnion(chain)
                    return true
                }
                cur = p
            }
            unreachable.formUnion(chain)
            return false
        }

        var treatment: [Int: Treatment] = [:]
        var withheldAncestor = Set<Int>()
        var childrenOf: [Int: [Int]] = [:]
        var roots: [Int] = []
        for id in order where isReachable(id) {
            guard let c = byId[id] else { continue }
            if let p = c.parentId { childrenOf[p, default: []].append(id) }
            else { roots.append(id) }
        }

        var topDown: [Int] = roots
        var head = 0
        while head < topDown.count {
            let id = topDown[head]
            head += 1
            topDown.append(contentsOf: childrenOf[id] ?? [])
        }

        for id in topDown {
            guard let c = byId[id] else { continue }
            var inherited = InheritedPolicy()
            if let p = c.parentId, let pt = treatment[p] {
                inherited.neverRecord = (pt == .neverRecord)
                inherited.block = (pt == .blocked)
                if withheldAncestor.contains(p) { withheldAncestor.insert(id) }
            }
            let t = PrivacyPolicy.resolve(c.node,
                                          PolicyContext(inherited: inherited,
                                                        classDefaults: defaults))
            treatment[id] = t
            if t == .blocked || t == .neverRecord { withheldAncestor.insert(id) }
        }

        var nodes: [WireNode] = []
        var allowed = Set<Int>()
        var masked = 0, blocked = 0, never = 0, pruned = 0
        var root: Int?
        for id in order {
            guard let c = byId[id] else { continue }
            guard isReachable(id) else { continue }
            guard let t = treatment[id] else { continue }

            let ancestorWithheld: Bool = {
                guard let p = c.parentId else { return false }
                return withheldAncestor.contains(p)
            }()
            if ancestorWithheld {
                pruned += 1
                continue
            }

            let emitted = MaskEngine.emit(c.node, t, parentId: c.parentId)
            nodes.append(WireNode.from(emitted, role: c.role, visible: c.visible,
                                       testTag: c.testTag, scroll: c.scroll))
            if c.parentId == nil && root == nil { root = id }
            switch t {
            case .allowed: allowed.insert(id)
            case .masked: masked += 1
            case .blocked: blocked += 1
            case .neverRecord: never += 1
            }
        }

        let orphans = order.count - nodes.count - pruned
        return Result(nodes: nodes, allowedViewIds: allowed, rootNodeId: root,
                      maskedCount: masked, blockedCount: blocked,
                      neverRecordCount: never, prunedSubtreeCount: pruned,
                      prunedOrphanCount: max(0, orphans),
                      duplicateIdCount: duplicates)
    }
}

public struct WireNode: Encodable, Equatable {
    public enum Role: String, Encodable {
        case container, text, image, input, button, `switch`, slider
        case list, listItem = "list_item", scroll, webView = "web_view"
        case video, map, canvas, progress
        case tabBar = "tab_bar", navBar = "nav_bar", dialog, placeholder, unknown
    }

    public enum BlockedReason: String, Encodable {
        case privacyRule = "privacy_rule"
        case secureFlag = "secure_flag"
        case drmProtected = "drm_protected"
        case gpuSurface = "gpu_surface"
        case cameraPreview = "camera_preview"
        case systemUI = "system_ui"
        case thirdPartyWebView = "third_party_webview"
        case captureTimeout = "capture_timeout"
        case unsupportedSurface = "unsupported_surface"

        static func fromCore(_ s: String?) -> BlockedReason {
            if let s, let exact = BlockedReason(rawValue: s) { return exact }
            switch s {
            case "platform_secure": return .secureFlag
            case "app_blocked": return .privacyRule
            default: return .unsupportedSurface
            }
        }
    }

    public struct WireScroll: Encodable, Equatable {
        public let scrollX: Double, scrollY: Double
        public let contentWidth: Double, contentHeight: Double

        public init(scrollX: Double, scrollY: Double,
                    contentWidth: Double, contentHeight: Double) {
            self.scrollX = scrollX; self.scrollY = scrollY
            self.contentWidth = contentWidth; self.contentHeight = contentHeight
        }
    }

    public struct WireBounds: Encodable, Equatable {
        public let x: Double, y: Double, width: Double, height: Double
    }

    public let id: Int
    public let parentId: Int?
    public let role: Role
    public let bounds: WireBounds
    public let visible: Bool?
    public let privacy: Treatment
    public let text: String?
    public let textMasked: Bool?
    public let textLength: Int?
    public let blockedReason: BlockedReason?
    public let testTag: String?
    public let scroll: WireScroll?

    func replacingBounds(with b: WireBounds) -> WireNode {
        WireNode(id: id, parentId: parentId, role: role, bounds: b,
                 visible: visible, privacy: privacy, text: text,
                 textMasked: textMasked, textLength: textLength,
                 blockedReason: blockedReason, testTag: testTag, scroll: scroll)
    }

    func replacingScroll(with s: WireScroll?) -> WireNode {
        WireNode(id: id, parentId: parentId, role: role, bounds: bounds,
                 visible: visible, privacy: privacy, text: text,
                 textMasked: textMasked, textLength: textLength,
                 blockedReason: blockedReason, testTag: testTag, scroll: s)
    }

    static func from(_ e: EmittedNode, role: Role, visible: Bool?,
                     testTag: String?, scroll: WireScroll? = nil) -> WireNode {
        let withheld = (e.privacy == .blocked || e.privacy == .neverRecord)
        return WireNode(
            id: e.nodeId,
            parentId: e.parentId,
            role: role,

            bounds: WireBounds(x: e.bounds?.x ?? 0, y: e.bounds?.y ?? 0,
                               width: e.bounds?.w ?? 0, height: e.bounds?.h ?? 0),
            visible: visible,
            privacy: e.privacy,

            text: e.privacy == .allowed ? e.text : nil,
            textMasked: e.privacy == .masked ? true : nil,
            textLength: e.privacy == .masked ? (e.textLength ?? 0) : nil,
            blockedReason: withheld ? BlockedReason.fromCore(e.blockedReason) : nil,

            testTag: withheld ? nil : testTag,

            scroll: withheld ? nil : scroll)
    }

    private enum K: String, CodingKey {
        case id, parentId, role, bounds, visible, privacy, text, textMasked,
             textLength, blockedReason, testTag, scroll
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(id, forKey: .id)

        try c.encode(parentId, forKey: .parentId)
        try c.encode(role, forKey: .role)
        try c.encode(bounds, forKey: .bounds)
        try c.encodeIfPresent(visible, forKey: .visible)
        try c.encode(privacy, forKey: .privacy)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(textMasked, forKey: .textMasked)
        try c.encodeIfPresent(textLength, forKey: .textLength)
        try c.encodeIfPresent(blockedReason, forKey: .blockedReason)
        try c.encodeIfPresent(testTag, forKey: .testTag)
        try c.encodeIfPresent(scroll, forKey: .scroll)
    }
}

public struct CapturePrivacyEvidence: Equatable {
    public let allowedViewCount: Int
    public let screenNeverRecord: Bool

    public static func forHierarchy(_ result: CanonicalHierarchy.Result,
                                    screenNeverRecord: Bool) -> CapturePrivacyEvidence {
        CapturePrivacyEvidence(allowedViewCount: result.allowedViewCount,
                               screenNeverRecord: screenNeverRecord)
    }

    public static func nonHierarchy(screenNeverRecord: Bool = false) -> CapturePrivacyEvidence {
        CapturePrivacyEvidence(allowedViewCount: 0, screenNeverRecord: screenNeverRecord)
    }

    public static func forMutation(added: [WireNode],
                                   updated: [WireNode]) -> CapturePrivacyEvidence {
        var ids = Set<Int>()
        for n in added where n.privacy == .allowed { ids.insert(n.id) }
        for n in updated where n.privacy == .allowed { ids.insert(n.id) }
        return CapturePrivacyEvidence(allowedViewCount: ids.count, screenNeverRecord: false)
    }
}

extension PrivacyPosture {
    func withEvidence(_ e: CapturePrivacyEvidence) -> PrivacyPosture {
        PrivacyPosture(level: level, maskText: maskText, maskInputs: maskInputs,
                       maskAccessibilityLabels: maskAccessibilityLabels,
                       blockImages: blockImages,
                       blockCameraSurfaces: blockCameraSurfaces,
                       allowedViewCount: e.allowedViewCount,
                       screenNeverRecord: e.screenNeverRecord)
    }
}
