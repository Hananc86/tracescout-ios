import Foundation

#if canImport(UIKit)
import UIKit

public enum ViewWalk {
    public enum Tag {
        public static let block = "ts-block"

        /// Withhold this view and its subtree and do not retain structure
        /// below it. Stronger than `block`.
        public static let neverRecord = "ts-never-record"

        public static let allow = "ts-allow"

        public static let positionSafe = InteractionPolicy.positionToken

        static let all = [block, neverRecord, allow, positionSafe]

        static func parse(_ identifier: String?) -> Set<String> {
            InteractionPolicy.parseDeclarationTokens(identifier)
        }

        static func userTag(_ identifier: String?) -> String? {
            parse(identifier).subtracting(all).sorted().first
        }
    }

    public struct Options {
        public var maxNodes: Int = 2000

        public var minSize: Double = 0.5
        public var classDefaults: [String: Treatment] = [:]

        public init(maxNodes: Int = 2000, minSize: Double = 0.5,
                    classDefaults: [String: Treatment] = [:]) {
            self.maxNodes = maxNodes; self.minSize = minSize
            self.classDefaults = classDefaults
        }
    }

    public struct Snapshot {
        public let classified: [CanonicalHierarchy.Classified]

        /// True when `maxNodes` cut the traversal short, so the event can
        /// declare `degraded` rather than present a partial tree as complete.
        public let degraded: Bool

        public var droppedBounds: [Bounds] = []

        public var drawnBounds: [Int: Bounds] = [:]

        public var skipped: [FrameCoverage.Skipped] = []

        public var layerOverflow: [FrameCoverage.Overflow] = []

        public var regionPlaceholders: Set<Int> = []

        var fieldMargins: [Int: Double] = [:]
    }

    public final class NodeIdentity {
        private struct Entry { weak var view: UIView?; let id: Int }

        private var ids: [ObjectIdentifier: Entry] = [:]
        private var next = 0

        public init() {}

        func id(for view: UIView) -> Int {
            let key = ObjectIdentifier(view)
            if let existing = ids[key], existing.view === view { return existing.id }
            let fresh = next
            next += 1
            ids[key] = Entry(view: view, id: fresh)
            return fresh
        }

        func retain(only live: Set<ObjectIdentifier>) {
            ids = ids.filter { live.contains($0.key) }
        }

        var trackedCount: Int { ids.count }
    }

    public static func snapshot(_ root: UIView, options: Options = Options(),
                                identity: NodeIdentity? = nil) -> Snapshot {
        snapshot(root, options: options, identity: identity, shown: nil)
    }

    static func snapshot(_ root: UIView, options: Options, identity: NodeIdentity?,
                         shown: ShownGeometry?) -> Snapshot {
        if isInsideSwiftUIWithholdingRegion(root)
            || isWithheldByAncestorForWalk(root, classDefaults: options.classDefaults) {
            return Snapshot(classified: [], degraded: false)
        }
        var out: [CanonicalHierarchy.Classified] = []
        var nextId = 0
        var degraded = false
        var live = Set<ObjectIdentifier>()

        var regionEntries: [SwiftUISurfacePolicy.RegionEntry] = []

        let rootInSwiftUI = isWithinSwiftUI(root)

        let rootSurfaceViews = rootInSwiftUI || isSwiftUIRendered(root)
            ? (swiftUISurfaceChain(of: root) ?? []) : []
        var regions: [SwiftUISurfacePolicy.Region] = []
        var unmeasured = Set<Int>()
        var scannedSurfaces = Set<Int>()
        func enterSurface(_ surface: UIView) -> Int {
            let key = ObjectIdentifier(surface).hashValue
            if scannedSurfaces.insert(key).inserted {
                if let found = withholdingMarkers(on: surface, shown: shown) {
                    regions.append(contentsOf: found.map {
                        SwiftUISurfacePolicy.Region(surface: key, bounds: $0.bounds,
                                                    markerKey: ObjectIdentifier($0.marker).hashValue) })
                } else {
                    unmeasured.insert(key)
                }
            }
            return key
        }
        let rootChain = rootSurfaceViews.map(enterSurface)
        var drawnBounds: [Int: Bounds] = [:]
        var skipped: [FrameCoverage.Skipped] = []
        var layerOverflow: [FrameCoverage.Overflow] = []
        var fieldMargins: [Int: Double] = [:]
        var skippedScanned = 0
        func bounds(_ r: CGRect) -> Bounds {
            Bounds(x: Double(r.origin.x), y: Double(r.origin.y),
                   w: Double(r.width), h: Double(r.height))
        }
        func drawsNothing(_ v: UIView) -> Bool {
            (v.isHidden || v.alpha <= 0.01) && !(shown?.fades(v.layer) ?? false)
        }
        func childClip(_ v: UIView, _ rect: CGRect, _ clip: CGRect) -> CGRect {
            (v.clipsToBounds || v.layer.masksToBounds) ? clip.intersection(rect) : clip
        }

        func recordSkipped(_ top: UIView, clip: CGRect, parentId: Int?) {
            var stack: [(UIView, CGRect, Bool)] = [(top, clip, false)]
            while let (v, c, above) = stack.popLast() {
                skippedScanned += 1
                if skippedScanned > maxRegionScan { degraded = true; return }
                if drawsNothing(v) { continue }
                let withheld = above || isLocallyWithheld(v)
                    || isWithheldByClassDefault(v, classDefaults: options.classDefaults)
                let r = windowRect(of: v, shown: shown)
                let d = r.intersection(c)
                if !d.isNull && d.width > 0 && d.height > 0 {
                    skipped.append(FrameCoverage.Skipped(bounds: bounds(d), parentId: parentId,
                                                         withheld: withheld))
                }
                guard let lo = layerOverflowRects(of: v, viewRect: r, clip: c,
                                                  scanned: &skippedScanned, shown: shown)
                else { degraded = true; return }
                for o in lo {
                    skipped.append(FrameCoverage.Skipped(bounds: bounds(o.rect), parentId: parentId,
                                                         withheld: withheld))
                }
                let cc = childClip(v, r, c)
                for sub in v.subviews { stack.append((sub, cc, withheld)) }
            }
        }
        func visit(_ view: UIView, parentId: Int?, inSwiftUI: Bool? = nil,
                   chain: [Int]? = nil, clip: CGRect? = nil, hidden: Bool = false,
                   underLayerMask: Bool? = nil, privacyClip: CGRect? = nil) {
            if out.count >= options.maxNodes {
                degraded = true
                return
            }

            let layerMasked = (underLayerMask ?? hasLayerMaskAbove(view))
                || view.layer.mask != nil
            let rect = windowRect(of: view, shown: shown)

            let clipRect = clip ?? ancestorClip(of: view).map { rect.intersection($0) } ?? rect

            let privClip = privacyClip ?? privacyClipRect(above: view)
            let w = Double(rect.width), h = Double(rect.height)
            if w < options.minSize || h < options.minSize {
                if !hidden { recordSkipped(view, clip: clipRect, parentId: parentId) }
                return
            }

            let id: Int

            if let identity = identity {
                id = identity.id(for: view)
                live.insert(ObjectIdentifier(view))
            } else {
                id = nextId
                nextId += 1
            }

            let identifier = view.accessibilityIdentifier
            let parsedTags = Tag.parse(identifier)

            let rendered = isSwiftUIRendered(view)
            let swiftUI = (inSwiftUI ?? rootInSwiftUI) || rendered

            var nodeChain = chain ?? rootChain
            if chain != nil && rendered && startsSwiftUISurface(view) {
                nodeChain.append(enterSurface(view))
            }
            let surfaceKey = swiftUI ? nodeChain.last : nil

            let classDefault: Treatment? = swiftUI
                ? options.classDefaults[String(describing: Swift.type(of: view))] : nil

            var tags = parsedTags
            if classDefault == .blocked { tags.insert(Tag.block) }
            if classDefault == .neverRecord { tags.insert(Tag.neverRecord) }
            let secure = isPlatformSecure(view)
            let role = roleOf(view)

            let platformBlocked = platformBlockedReason(view)

            let locallyWithheld = isLocallyWithheld(secure: secure, tags: tags,
                                                    platformBlocked: platformBlocked != nil)
            let text = locallyWithheld ? nil : textOf(view)

            let node = PolicyNode(
                nodeId: id,

                type: swiftUI ? SwiftUISurfacePolicy.hostedType
                              : String(describing: Swift.type(of: view)),
                platformSecure: secure,
                neverRecord: tags.contains(Tag.neverRecord),

                block: tags.contains(Tag.block) || platformBlocked != nil,

                allow: !swiftUI && tags.contains(Tag.allow),
                text: text,
                bounds: Bounds(x: Double(rect.origin.x), y: Double(rect.origin.y),
                               w: w, h: h),

                blockedReason: secure ? "platform_secure" : platformBlocked)

            let userTag = (locallyWithheld
                           || isWithheldByClassDefault(view, classDefaults: options.classDefaults))
                ? nil : Tag.userTag(identifier)

            if let field = view as? UITextField, !field.adjustsFontSizeToFitWidth, let size = field.font?.pointSize {
                fieldMargins[id] = FrameCoverage.textFieldMargin(fontSize: Double(size))
            }
            let nodeHidden = hidden || drawsNothing(view)
            let drawn = rect.intersection(clipRect)
            drawnBounds[id] = (nodeHidden || drawn.isNull)
                ? Bounds(x: Double(rect.origin.x), y: Double(rect.origin.y), w: 0, h: 0)
                : bounds(drawn)
            let privDrawn = rect.intersection(privClip)
            let privacyDrawn = (nodeHidden || privDrawn.isNull)
                ? Bounds(x: Double(rect.origin.x), y: Double(rect.origin.y), w: 0, h: 0)
                : bounds(privDrawn)
            if !nodeHidden {
                guard let lo = layerOverflowRects(of: view, viewRect: rect, clip: clipRect,
                                                  scanned: &skippedScanned, shown: shown)
                else { degraded = true; return }
                for o in lo {
                    layerOverflow.append(FrameCoverage.Overflow(id: id, bounds: bounds(o.rect),
                                                                castShadow: o.shadow))
                }
            }
            regionEntries.append(SwiftUISurfacePolicy.RegionEntry(
                id: id, parentId: parentId,
                bounds: Bounds(x: Double(rect.origin.x), y: Double(rect.origin.y), w: w, h: h),
                inSwiftUI: swiftUI,
                isWithholdingMarker: view is TraceScoutPrivacyMarkerView
                    && (tags.contains(Tag.block) || tags.contains(Tag.neverRecord)),
                surface: surfaceKey,
                enclosingSurfaces: swiftUI ? Array(nodeChain.dropLast()) : [],
                drawn: privacyDrawn,
                layerMasked: layerMasked,

                markerKey: ObjectIdentifier(view).hashValue))
            out.append(CanonicalHierarchy.Classified(
                node: node, parentId: parentId, role: role,
                visible: !view.isHidden && view.alpha > 0.01, testTag: userTag,

                scroll: scrollOf(view)))

            let subClip = childClip(view, rect, clipRect)
            let subPrivacyClip = childClip(view, rect, privClip)
            for sub in view.subviews {
                visit(sub, parentId: id, inSwiftUI: swiftUI, chain: nodeChain,
                      clip: subClip, hidden: nodeHidden, underLayerMask: layerMasked,
                      privacyClip: subPrivacyClip)
            }
        }

        visit(root, parentId: nil)

        if !unmeasured.isEmpty { degraded = true }

        let region = SwiftUISurfacePolicy.regionDecision(regionEntries, regions: regions,
                                                         unmeasuredSurfaces: unmeasured)
        if !region.dropped.isEmpty || !region.anonymised.isEmpty {
            out.removeAll { region.dropped.contains($0.node.nodeId) }

            for i in out.indices where region.anonymised.contains(out[i].node.nodeId) {
                out[i].testTag = nil
                out[i].scroll = nil
                out[i].node.text = nil
            }
        }

        if shown == nil {
            if !degraded && !out.isEmpty { identity?.retain(only: live) }
        }
        return Snapshot(
            classified: out, degraded: degraded,
            droppedBounds: SwiftUISurfacePolicy.droppedBounds(regionEntries, decision: region),
            drawnBounds: drawnBounds, skipped: skipped, layerOverflow: layerOverflow,
            regionPlaceholders: region.placeholderOnly, fieldMargins: fieldMargins)
    }

    static func isSwiftUIRendered(_ view: UIView) -> Bool {
        var names: [String] = []
        var cls: AnyClass? = Swift.type(of: view)
        while let c = cls, ObjectIdentifier(c) != ObjectIdentifier(UIView.self) {
            names.append(String(reflecting: c))
            names.append(NSStringFromClass(c))
            cls = class_getSuperclass(c)
        }
        return SwiftUISurfacePolicy.isSwiftUIClassChain(names)
    }

    static func isWithinSwiftUI(_ view: UIView) -> Bool {
        var depth = 0
        var cur = view.superview
        while let v = cur {
            depth += 1
            if depth > maxAncestorDepth { return true }
            if isSwiftUIRendered(v) { return true }
            cur = v.superview
        }
        return false
    }

    static func isPlatformSecure(_ view: UIView) -> Bool {
        if objc_getAssociatedObject(view, &secretKey) != nil { return true }
        guard let field = view as? UITextInputTraits else { return false }
        let declared: UITextContentType? = field.textContentType ?? nil
        guard field.isSecureTextEntry == true || isSecretContentType(declared?.rawValue) else { return false }

        objc_setAssociatedObject(view, &secretKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return true
    }
    private static var secretKey: UInt8 = 0

    static func isSecretContentType(_ raw: String?) -> Bool {
        guard let raw = raw?.lowercased() else { return false }
        return raw.contains("password") || raw.contains("one-time-code")
            || raw.hasPrefix("cc-") || raw.contains("credit-card") || raw.contains("creditcard")
    }

    static let secretFieldWatch: [NSObjectProtocol] = [
        UITextField.textDidBeginEditingNotification, UITextField.textDidChangeNotification,
        UITextField.textDidEndEditingNotification, UITextView.textDidBeginEditingNotification,
        UITextView.textDidChangeNotification, UITextView.textDidEndEditingNotification,
    ].map { name in
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
            if let view = note.object as? UIView { _ = isPlatformSecure(view) }
        }
    }

    private static let webViewClassNames = ["WKWebView", "UIWebView"]

    static func isWebViewSurface(_ view: UIView) -> Bool {
        for name in webViewClassNames {
            if let cls = NSClassFromString(name), view.isKind(of: cls) { return true }
        }
        return false
    }

    static func platformBlockedReason(_ view: UIView) -> String? {
        isWebViewSurface(view) ? "third_party_webview" : nil
    }

    static func isLocallyWithheld(secure: Bool, tags: Set<String>,
                                  platformBlocked: Bool) -> Bool {
        secure || platformBlocked
            || tags.contains(Tag.block) || tags.contains(Tag.neverRecord)
    }

    static func isLocallyWithheld(_ view: UIView) -> Bool {
        isLocallyWithheld(secure: isPlatformSecure(view),
                          tags: Tag.parse(view.accessibilityIdentifier),
                          platformBlocked: isWebViewSurface(view))
    }

    static let maxAncestorDepth = 200

    static func isWithheldByAncestor(_ view: UIView,
                                     classDefaults: [String: Treatment] = [:]) -> Bool {
        var depth = 0
        var cur = view.superview
        while let v = cur {
            depth += 1
            if depth > maxAncestorDepth { return true }
            if isLocallyWithheld(v) { return true }

            if isWithheldByClassDefault(v, classDefaults: classDefaults) { return true }
            cur = v.superview
        }

        return isInsideSwiftUIWithholdingRegion(view, overlapWithholds: true)
    }

    static func ancestorClip(of view: UIView) -> CGRect? {
        var clip: CGRect?
        var depth = 0
        var cur = view.superview
        while let v = cur {
            depth += 1
            if depth > maxAncestorDepth { return nil }
            if v.clipsToBounds || v.layer.masksToBounds {
                let r = windowRect(of: v)
                clip = clip.map { $0.intersection(r) } ?? r
            }
            cur = v.superview
        }
        return clip
    }

    static func hasLayerMaskAbove(_ view: UIView) -> Bool {
        var depth = 0
        var cur = view.superview
        while let v = cur {
            depth += 1
            if depth > maxAncestorDepth { return true }
            if v.layer.mask != nil { return true }
            cur = v.superview
        }
        return false
    }

    static func containmentRect(of view: UIView) -> CGRect {
        let r = windowRect(of: view)
        let p = SwiftUISurfacePolicy.privacyRect(
            windowBounds(r), ancestorClip: ancestorClip(of: view).map(windowBounds),
            window: view.window.map { windowBounds($0.bounds) })
        return CGRect(x: p.x, y: p.y, width: p.w, height: p.h)
    }

    static func privacyClipRect(above view: UIView) -> CGRect {
        let a = ancestorClip(of: view)
        let w = view.window?.bounds
        switch (a, w) {
        case let (a?, w?): return a.intersection(w)
        case let (a?, nil): return a
        case let (nil, w?): return w
        default: return .infinite
        }
    }

    private static func windowBounds(_ r: CGRect) -> Bounds {
        Bounds(x: Double(r.origin.x), y: Double(r.origin.y),
               w: Double(r.width), h: Double(r.height))
    }

    static func drawableExtent(of l: CALayer, shown: ShownGeometry? = nil) -> CGRect? {
        if l.masksToBounds { return l.bounds }
        if l is CAReplicatorLayer || l is CAEmitterLayer { return nil }
        var e = l.bounds
        if let pb = pathExtent(of: l) { e = e.union(pb) }

        let images = (l.delegate as? UIImageView).map { v in
            [v.image, v.highlightedImage].compactMap { $0 }
                + (v.animationImages ?? []) + (v.highlightedAnimationImages ?? [])
        } ?? []
        if l.contentsGravity != .resize && l.contentsGravity != .resizeAspect {
            for i in images { e = e.union(placed(i.size, in: l)) }
        }
        if l.contentsGravity != .resize && l.contentsGravity != .resizeAspect {
            for c in shown?.pictures(of: l) ?? [] {
                guard let size = pictureSize(c) else { return nil }
                let k = 1 / max(l.contentsScale, 0.0001)
                e = e.union(placed(CGSize(width: size.width * k, height: size.height * k), in: l))
            }
        }
        if let c = l.contents,
           l.contentsGravity != .resize && l.contentsGravity != .resizeAspect {
            let scale = max(l.contentsScale, 0.0001)
            if CFGetTypeID(c as CFTypeRef) == CGImage.typeID {
                let img = c as! CGImage
                e = e.union(placed(CGSize(width: CGFloat(img.width) / scale,
                                          height: CGFloat(img.height) / scale), in: l))
            } else if let kept = keptSize(String(describing: c)) {
                e = e.union(placed(CGSize(width: kept.width / scale, height: kept.height / scale), in: l))
            } else if !(l.delegate is UILabel) && images.isEmpty && isFilledByAView(l) {
                return nil
            }
        }
        return e
    }

    private static func pictureSize(_ c: Any) -> CGSize? {
        if CFGetTypeID(c as CFTypeRef) == CGImage.typeID {
            let i = c as! CGImage
            return CGSize(width: i.width, height: i.height)
        }
        return keptSize(String(describing: c))
    }

    static func isFilledByAView(_ l: CALayer) -> Bool {
        backsAView(l) || !isSwiftUIs(type(of: l))
    }

    private static func isSwiftUIs(_ c: AnyClass) -> Bool {
        guard let image = class_getImageName(c) else { return false }
        return ["SwiftUI", "SwiftUICore", "RenderBox"].contains((String(cString: image) as NSString).lastPathComponent)
    }

    static func keptSize(_ description: String) -> CGSize? {
        var out: CGSize?
        for part in description.components(separatedBy: "buffer [").dropFirst() {
            let n = part.prefix { $0 != "]" }.split(separator: " ").compactMap { Double($0) }
            guard n.count == 2 else { return nil }
            out = CGSize(width: max(out?.width ?? 0, n[0]), height: max(out?.height ?? 0, n[1]))
        }
        return out
    }

    private static func placed(_ size: CGSize, in l: CALayer) -> CGRect {
        let b = l.bounds
        if l.contentsGravity == .resizeAspectFill {
            let f = max(b.width / max(size.width, 0.0001), b.height / max(size.height, 0.0001))
            let w = size.width * f, h = size.height * f
            return CGRect(x: b.midX - w / 2, y: b.midY - h / 2, width: w, height: h)
        }

        return b.insetBy(dx: -max(0, size.width - b.width), dy: -max(0, size.height - b.height))
    }

    static func backsAView(_ l: CALayer) -> Bool {
        (l.delegate as? UIView).map { $0.layer === l } ?? false
    }

    static func replicatesContent(_ l: CALayer, shown: ShownGeometry? = nil) -> Bool {
        guard let r = l as? CAReplicatorLayer else { return false }
        return r.instanceCount > 1 && (!r.isHidden && r.opacity > 0.01 || shown?.fades(r) ?? false)
    }

    static func isWalkedSubviewLayer(_ l: CALayer, of view: UIView) -> Bool {
        guard let v = l.delegate as? UIView else { return false }
        return v.layer === l && v.superview === view
    }

    static func subtreeExtent(of l: CALayer, scanned: inout Int,
                              shown: ShownGeometry? = nil) -> CGRect? {
        guard var e = drawableExtent(of: l, shown: shown) else { return nil }
        if l.masksToBounds { return l.bounds }
        var stack: [CALayer] = l.sublayers ?? []
        while let s = stack.popLast() {
            scanned += 1
            if scanned > maxRegionScan { return nil }
            if (s.isHidden || s.opacity <= 0.01) && !(shown?.fades(s) ?? false) { continue }
            guard let se = drawableExtent(of: s, shown: shown) else { return nil }
            if let g = shown, g.moves(s) {
                e = e.union(g.rect(se, of: s, in: l))
            } else {
                e = e.union(l.convert(se, from: s))
            }
            if !s.masksToBounds { stack.append(contentsOf: s.sublayers ?? []) }
        }
        return e
    }

    static func shadowExtent(of l: CALayer, scanned: inout Int,
                             shown: ShownGeometry? = nil) -> CGRect?? {
        if let s = shown, s.shadowMoves(l), !l.masksToBounds { return .some(nil) }
        guard l.shadowOpacity > 0, !l.masksToBounds else { return nil }
        let base: CGRect?
        if let sp = l.shadowPath { base = sp.boundingBoxOfPath } else {
            base = subtreeExtent(of: l, scanned: &scanned, shown: shown)
        }
        guard let b = base else { return .some(nil) }
        let blur = l.shadowRadius * 3 + 1
        return .some(b.offsetBy(dx: l.shadowOffset.width, dy: l.shadowOffset.height)
            .insetBy(dx: -blur, dy: -blur))
    }

    static func layerOverflowRects(of view: UIView, viewRect: CGRect, clip: CGRect,
                                   scanned: inout Int,
                                   shown: ShownGeometry? = nil) -> [(rect: CGRect, shadow: Bool)]? {
        let clips = view.clipsToBounds || view.layer.masksToBounds
        let own = viewRect.insetBy(dx: -1e-6, dy: -1e-6)
        var out: [(rect: CGRect, shadow: Bool)] = []
        func recordReplicas(_ layer: CALayer, _ c: CGRect) {
            guard replicatesContent(layer, shown: shown) else { return }
            let d = clips ? c.intersection(viewRect) : c
            if !d.isNull && d.width > 0 && d.height > 0 { out.append((d, true)) }
        }

        func record(_ extent: CGRect?, _ layer: CALayer, _ c: CGRect, shadow: Bool = false) {
            let d: CGRect
            if let e = extent {
                d = windowRect(e, of: layer, in: view, shown: shown).intersection(c)
            } else {
                d = c
            }
            if !d.isNull && d.width > 0 && d.height > 0 && (shadow || !own.contains(d)) {
                out.append((d, shadow))
            }
        }
        func recordShadow(_ layer: CALayer, _ c: CGRect) -> Bool {
            switch shadowExtent(of: layer, scanned: &scanned, shown: shown) {
            case .none: return true
            case .some(let ext):
                record(ext, layer, c, shadow: true)
                return scanned <= maxRegionScan
            }
        }
        recordReplicas(view.layer, clip)
        if !clips {
            record(drawableExtent(of: view.layer, shown: shown), view.layer, clip)
            if !recordShadow(view.layer, clip) { return nil }
        }

        var stack: [(CALayer, CGRect, Bool)] = (view.layer.sublayers ?? [])
            .filter { !isWalkedSubviewLayer($0, of: view) }.map { ($0, clip, false) }
        while let (l, c, above) = stack.popLast() {
            scanned += 1
            if scanned > maxRegionScan { return nil }
            if (l.isHidden || l.opacity <= 0.01) && !(shown?.fades(l) ?? false) { continue }
            recordReplicas(l, c)
            let foreign = above || backsAView(l), seen = clips ? c.intersection(viewRect) : c
            if foreign {
                record(drawableExtent(of: l, shown: shown), l, seen, shadow: true)
            } else if !clips {
                record(drawableExtent(of: l, shown: shown), l, c)
            }

            if !recordShadow(l, seen) { return nil }
            let cc = l.masksToBounds
                ? c.intersection(windowRect(l.bounds, of: l, in: view, shown: shown)) : c
            for sub in l.sublayers ?? [] where !isWalkedSubviewLayer(sub, of: view) {
                stack.append((sub, cc, foreign))
            }
        }
        return out
    }

    static func isWithheldByAncestorForWalk(_ view: UIView,
                                            classDefaults: [String: Treatment]) -> Bool {
        var depth = 0
        var cur = view.superview
        while let v = cur {
            depth += 1
            if depth > maxAncestorDepth { return true }
            if isLocallyWithheld(v) { return true }
            if isWithheldByClassDefault(v, classDefaults: classDefaults) { return true }
            cur = v.superview
        }
        return false
    }

    static func isWithheldByClassDefault(_ view: UIView,
                                         classDefaults: [String: Treatment]) -> Bool {
        switch classDefaults[String(describing: Swift.type(of: view))] {
        case .blocked?, .neverRecord?:
            let allowHonoured = Tag.parse(view.accessibilityIdentifier).contains(Tag.allow)
                && !(isSwiftUIRendered(view) || isWithinSwiftUI(view))
            return !allowHonoured
        default:
            return false
        }
    }

    static let maxRegionScan = 50_000

    static func startsSwiftUISurface(_ view: UIView) -> Bool {
        guard isSwiftUIRendered(view) else { return false }
        return isSwiftUIHostingView(view)
            || view.next is UIViewController
            || !(view.superview.map { isSwiftUIRendered($0) } ?? false)
    }

    static func isSwiftUIHostingView(_ view: UIView) -> Bool {
        var cls: AnyClass? = Swift.type(of: view)
        while let c = cls, ObjectIdentifier(c) != ObjectIdentifier(UIView.self) {
            if SwiftUISurfacePolicy.isHostingViewTypeName(String(reflecting: c))
                || SwiftUISurfacePolicy.isHostingViewTypeName(NSStringFromClass(c)) {
                return true
            }
            cls = class_getSuperclass(c)
        }
        return false
    }

    static func swiftUISurfaceChain(of view: UIView) -> [UIView]? {
        var chain: [UIView] = []
        var cur: UIView? = view
        var depth = 0
        while let v = cur {
            depth += 1
            if depth > maxAncestorDepth { return nil }
            if startsSwiftUISurface(v) { chain.insert(v, at: 0) }
            cur = v.superview
        }
        return chain
    }

    static func withholdingMarkers(on surface: UIView, includingNested: Bool = false,
                                   shown: ShownGeometry? = nil)
    -> [(marker: UIView, bounds: Bounds)]? {
        var out: [(marker: UIView, bounds: Bounds)] = []
        var scanned = 0
        var stack: [UIView] = [surface]
        while let v = stack.popLast() {
            scanned += 1
            if scanned > maxRegionScan { return nil }
            if v is TraceScoutPrivacyMarkerView {
                let tags = Tag.parse(v.accessibilityIdentifier)
                if tags.contains(Tag.block) || tags.contains(Tag.neverRecord) {
                    let r = windowRect(of: v, shown: shown)
                    out.append((marker: v,
                                bounds: Bounds(x: Double(r.origin.x), y: Double(r.origin.y),
                                               w: Double(r.width), h: Double(r.height))))
                }
            }

            for c in v.subviews where includingNested || !startsSwiftUISurface(c) {
                stack.append(c)
            }
        }
        return out
    }

    static func isInsideSwiftUIWithholdingRegion(_ view: UIView,
                                                 overlapWithholds: Bool = false) -> Bool {
        guard isSwiftUIRendered(view) || isWithinSwiftUI(view) else { return false }
        guard let chain = swiftUISurfaceChain(of: view), let outermost = chain.first
        else { return true }
        var bySurface: [(surface: UIView, markers: [(marker: UIView, bounds: Bounds)])] = []
        for surface in chain {
            guard let m = withholdingMarkers(on: surface) else { return true }
            bySurface.append((surface: surface, markers: m))
        }
        if bySurface.allSatisfy({ $0.markers.isEmpty }) { return false }
        var cur: UIView? = view
        var depth = 0
        while let v = cur {
            depth += 1
            if depth > maxAncestorDepth { return true }

            let r = containmentRect(of: v)
            let b = Bounds(x: Double(r.origin.x), y: Double(r.origin.y),
                           w: Double(r.width), h: Double(r.height))

            let masked = v.layer.mask != nil || hasLayerMaskAbove(v)
            for entry in bySurface where v.isDescendant(of: entry.surface) {
                for m in entry.markers where v !== view || !m.marker.isDescendant(of: v) {
                    if SwiftUISurfacePolicy.isInsideAnyRegion(b, regions: [m.bounds],
                                                              overlapSuffices: masked) { return true }
                    if overlapWithholds, v === view, (isSwiftUIRendered(v) || isWithinSwiftUI(v)),
                       SwiftUISurfacePolicy.overlaps(m.bounds, b,
                                                     slack: SwiftUISurfacePolicy.containmentSlack) {
                        return true
                    }
                }
            }
            if v === outermost { break }
            cur = v.superview
        }
        return false
    }

    static func isPointInsideSwiftUIWithholdingRegion(_ point: CGPoint, in view: UIView) -> Bool {
        guard let scanRoot = pointScanRoot(of: view) else { return true }
        guard let markers = withholdingMarkers(on: scanRoot, includingNested: true)
        else { return true }
        if markers.isEmpty { return false }
        let regions = markers.map { $0.bounds }
        let w = view.convert(point, to: nil)
        guard w.x.isFinite, w.y.isFinite else { return true }
        return SwiftUISurfacePolicy.isInsideAnyRegion(
            Bounds(x: Double(w.x), y: Double(w.y), w: 0, h: 0), regions: regions)
    }

    static func pointScanRoot(of view: UIView) -> UIView? {
        if let window = view.window { return window }
        var cur = view
        var depth = 0
        while let up = cur.superview {
            depth += 1
            if depth > maxAncestorDepth { return nil }
            cur = up
        }
        return cur
    }

    static func roleOf(_ view: UIView) -> WireNode.Role {
        switch view {
        case is UITextField, is UITextView: return .input
        case is UIButton: return .button
        case is UISwitch: return .switch
        case is UISlider: return .slider
        case is UIProgressView, is UIActivityIndicatorView: return .progress
        case is UILabel: return .text
        case is UIImageView: return .image
        case is UITabBar: return .tabBar
        case is UINavigationBar: return .navBar
        case is UITableViewCell, is UICollectionViewCell: return .listItem
        case is UITableView, is UICollectionView: return .list
        case is UIScrollView: return .scroll
        default:

            if isWebViewSurface(view) { return .webView }
            let name = String(describing: Swift.type(of: view))
            if name.contains("AVPlayerLayerView") || name.contains("AVPlayerView") {
                return .video
            }
            return view.subviews.isEmpty ? .unknown : .container
        }
    }

    static func scrollOf(_ view: UIView) -> WireNode.WireScroll? {
        guard let sv = view as? UIScrollView else { return nil }
        let inset = sv.adjustedContentInset
        let x = Double(sv.contentOffset.x) + Double(inset.left)
        let y = Double(sv.contentOffset.y) + Double(inset.top)
        let w = Double(sv.contentSize.width) + Double(inset.left) + Double(inset.right)
        let h = Double(sv.contentSize.height) + Double(inset.top) + Double(inset.bottom)
        guard x.isFinite, y.isFinite, w.isFinite, h.isFinite else { return nil }
        return WireNode.WireScroll(scrollX: x, scrollY: y,
                                   contentWidth: max(0, w), contentHeight: max(0, h))
    }

    static func textOf(_ view: UIView) -> String? {
        if let l = view as? UILabel { return l.text }
        if let tf = view as? UITextField { return tf.text }
        if let tv = view as? UITextView { return tv.text }
        if let b = view as? UIButton { return b.titleLabel?.text }
        return nil
    }
}

public final class TraceScoutPrivacyMarkerView: UIView {
    init(tag: String) {
        super.init(frame: .zero)
        apply(tag: tag)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(tag: String) {
        accessibilityIdentifier = tag
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }
}

#endif
