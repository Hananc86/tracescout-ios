import Foundation

public enum SwiftUISurfacePolicy {
    public static let hostedType = "TraceScout.SwiftUIHostedSurface"

    public static func isSwiftUITypeName(_ name: String) -> Bool {
        name.hasPrefix("SwiftUI.") || name.contains("7SwiftUI")
    }

    public static func isHostingViewTypeName(_ name: String) -> Bool {
        name == "SwiftUI._UIHostingView" || name.hasPrefix("SwiftUI._UIHostingView<")
            || name.contains("7SwiftUI14_UIHostingView")
    }

    /// Any of `names` (a class and its superclasses) is a SwiftUI type.
    public static func isSwiftUIClassChain(_ names: [String]) -> Bool {
        names.contains(where: isSwiftUITypeName)
    }

    /// One walked node, as the region rule needs to see it.
    public struct RegionEntry: Equatable {
        public let id: Int
        public let parentId: Int?
        public let bounds: Bounds

        /// The node is inside a SwiftUI-rendered surface.
        public let inSwiftUI: Bool

        /// The node is a `traceScoutPrivacy(.block | .neverRecord)` marker.
        public let isWithholdingMarker: Bool

        public let surface: Int?

        /// The surfaces enclosing `surface`, outermost first.
        public let enclosingSurfaces: [Int]

        public let drawn: Bounds?

        public let layerMasked: Bool

        public let markerKey: Int?

        public init(id: Int, parentId: Int?, bounds: Bounds,
                    inSwiftUI: Bool, isWithholdingMarker: Bool, surface: Int? = nil,
                    enclosingSurfaces: [Int] = [], drawn: Bounds? = nil,
                    layerMasked: Bool = false, markerKey: Int? = nil) {
            self.id = id; self.parentId = parentId; self.bounds = bounds
            self.inSwiftUI = inSwiftUI; self.isWithholdingMarker = isWithholdingMarker
            self.surface = surface; self.enclosingSurfaces = enclosingSurfaces
            self.drawn = drawn
            self.layerMasked = layerMasked
            self.markerKey = markerKey
        }

        var provenanceKey: Int { markerKey ?? id }

        public var containmentBounds: Bounds {
            if let d = drawn, d.w > 0, d.h > 0 { return d }
            return bounds
        }
    }

    /// One declared region, in window space, on one hosted surface.
    public struct Region: Equatable {
        public let surface: Int?
        public let bounds: Bounds

        public let markerKey: Int?
        public init(surface: Int?, bounds: Bounds, markerKey: Int? = nil) {
            self.surface = surface; self.bounds = bounds; self.markerKey = markerKey
        }
    }

    static let containmentSlack = 0.5

    /// What a SwiftUI privacy declaration does to the walked nodes.
    public struct RegionDecision: Equatable {
        /// Removed from the hierarchy, with their whole subtree.
        public var dropped: Set<Int> = []

        public var anonymised: Set<Int> = []

        public var placeholderOnly: Set<Int> = []
    }

    public static func regionDecision(_ entries: [RegionEntry]) -> RegionDecision {
        let regions = entries.filter { $0.isWithholdingMarker && $0.inSwiftUI }
            .map { Region(surface: $0.surface, bounds: $0.bounds, markerKey: $0.provenanceKey) }
        return regionDecision(entries, regions: regions)
    }

    public static func regionDecision(_ entries: [RegionEntry], regions: [Region],
                                      unmeasuredSurfaces: Set<Int> = []) -> RegionDecision {
        guard !regions.isEmpty || !unmeasuredSurfaces.isEmpty else { return RegionDecision() }
        let parentOf = Dictionary(entries.map { ($0.id, $0.parentId) },
                                  uniquingKeysWith: { first, _ in first })

        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let markerByKey = Dictionary(entries.filter { $0.isWithholdingMarker }
                                        .map { ($0.provenanceKey, $0) },
                                     uniquingKeysWith: { first, _ in first })

        var holdingCache: [Int: [Int]] = [:]
        func holding(_ x: RegionEntry) -> [Int] {
            if let c = holdingCache[x.id] { return c }
            var out: [Int] = []
            if x.inSwiftUI {
                for (i, r) in regions.enumerated() {
                    let applies = r.surface == x.surface
                        || (r.surface.map { x.enclosingSurfaces.contains($0) } ?? false)
                    guard applies else { continue }
                    if contains(r.bounds, x.containmentBounds)
                        || (x.layerMasked && overlaps(r.bounds, x.containmentBounds)) {
                        out.append(i)
                    }
                }
            }
            holdingCache[x.id] = out
            return out
        }

        func adds(_ m: RegionEntry, beyond r: Region) -> Bool {
            if contains(r.bounds, m.bounds) && contains(m.bounds, r.bounds) { return false }
            if let k = r.markerKey, let t = markerByKey[k],
               contains(t.bounds, m.bounds) && contains(m.bounds, t.bounds),
               contains(t.containmentBounds, m.containmentBounds)
                && contains(m.containmentBounds, t.containmentBounds) {
                return m.id > t.id
            }
            return true
        }

        func coveringRegions(of m: RegionEntry) -> [Int] {
            var out: [Int] = []

            var seen = Set<Int>()
            func add(_ x: RegionEntry) {
                for i in holding(x) where !seen.contains(i) {
                    seen.insert(i)
                    let r = regions[i]
                    if r.markerKey != m.provenanceKey && adds(m, beyond: r) { out.append(i) }
                }
            }
            add(m)
            var p = m.parentId
            var depth = 0
            while let x = p, depth <= entries.count {
                if let a = byId[x] { add(a) }
                p = parentOf[x] ?? nil
                depth += 1
            }
            return out
        }

        let markers = entries.filter { $0.isWithholdingMarker }
        var covering: [Int: [Int]] = [:]
        for m in markers { covering[m.id] = coveringRegions(of: m) }
        var state: [Int: Bool] = [:]

        var shut = Set<Int>()
        func covers(_ o: RegionEntry) -> Bool { state[o.id] == false || shut.contains(o.id) }
        func owner(_ i: Int) -> RegionEntry? {
            regions[i].markerKey.flatMap { markerByKey[$0] }
        }
        func settle() {
            var changed = true
            while changed {
                changed = false
                for m in markers where state[m.id] == nil {
                    let regs = covering[m.id] ?? []
                    var nestedNow = false
                    var allOwnersNested = true
                    for i in regs {
                        guard let o = owner(i), o.id != m.id else { nestedNow = true; break }
                        if covers(o) { nestedNow = true }
                        else if state[o.id] == nil { allOwnersNested = false }
                        if nestedNow { break }
                    }
                    if nestedNow { state[m.id] = true; changed = true }
                    else if allOwnersNested { state[m.id] = false; changed = true }
                }
            }
        }
        func area(_ b: Bounds) -> Double { max(0, b.w) * max(0, b.h) }

        func waitsOn(_ m: RegionEntry) -> [Int] {
            var out: [Int] = []
            var seen = Set<Int>()
            for i in covering[m.id] ?? [] {
                if let o = owner(i), o.id != m.id, state[o.id] == nil, seen.insert(o.id).inserted {
                    out.append(o.id)
                }
            }
            return out
        }

        func closedGroup(_ open: [RegionEntry]) -> Set<Int> {
            var edges: [Int: [Int]] = [:]
            for m in open { edges[m.id] = waitsOn(m) }
            var index = 0
            var idx: [Int: Int] = [:], low: [Int: Int] = [:]
            var stack: [Int] = [], onStack = Set<Int>()
            var comps: [Set<Int>] = []
            for root in open.map({ $0.id }) where idx[root] == nil {
                var work: [(Int, Int)] = [(root, 0)]
                idx[root] = index; low[root] = index; index += 1
                stack.append(root); onStack.insert(root)
                while let (v, next) = work.last {
                    let succ = edges[v] ?? []
                    if next < succ.count {
                        work[work.count - 1].1 = next + 1
                        let w = succ[next]
                        if idx[w] == nil {
                            idx[w] = index; low[w] = index; index += 1
                            stack.append(w); onStack.insert(w)
                            work.append((w, 0))
                        } else if onStack.contains(w) {
                            low[v] = min(low[v]!, idx[w]!)
                        }
                    } else {
                        work.removeLast()
                        if let (u, _) = work.last { low[u] = min(low[u]!, low[v]!) }
                        if low[v] == idx[v] {
                            var c = Set<Int>()
                            while let w = stack.popLast() {
                                onStack.remove(w); c.insert(w)
                                if w == v { break }
                            }
                            comps.append(c)
                        }
                    }
                }
            }

            return comps.first ?? []
        }
        func hasAncestor(_ m: RegionEntry, in group: Set<Int>) -> Bool {
            var p = m.parentId
            var depth = 0
            while let x = p, depth <= entries.count {
                if group.contains(x) { return true }
                p = parentOf[x] ?? nil
                depth += 1
            }
            return false
        }
        settle()
        while true {
            let open = markers.filter { state[$0.id] == nil }
            if open.isEmpty { break }
            let group = closedGroup(open)
            let members = open.filter { group.contains($0.id) }
            let outermost = members.filter { !hasAncestor($0, in: group) }
            if members.isEmpty { break }
            let pool = outermost.isEmpty ? members : outermost
            let eligible = pool.count == 1 ? pool
                : pool.filter { area($0.bounds) - area($0.containmentBounds) <= 0 }
            if let pick = eligible.min(by: { a, b in
                let ca = area(a.containmentBounds), cb = area(b.containmentBounds)
                if ca != cb { return ca > cb }
                return a.id < b.id
            }) {
                state[pick.id] = false
            } else {
                for m in members { state[m.id] = true; shut.insert(m.id) }
            }
            settle()
        }

        for m in markers.sorted(by: { $0.id < $1.id }) where state[m.id] == false {
            for i in covering[m.id] ?? [] {
                if let o = owner(i) {
                    if o.id != m.id && covers(o) { state[m.id] = true; break }
                } else { state[m.id] = true; break }
            }
        }
        let nested: Set<Int> = Set(markers.filter { state[$0.id] == true }.map { $0.id })
        var markerAncestors = Set<Int>()

        var ownMarkers: [Int: Set<Int>] = [:]
        for m in entries where m.isWithholdingMarker {
            var p = m.parentId
            var depth = 0
            while let x = p, depth <= entries.count {
                if !nested.contains(m.id) { markerAncestors.insert(x) }
                ownMarkers[x, default: []].insert(m.provenanceKey)
                p = parentOf[x] ?? nil
                depth += 1
            }
        }
        var d = RegionDecision()

        var identityOnly = Set<Int>()
        for e in entries {
            if e.isWithholdingMarker && !nested.contains(e.id) { continue }
            let inside = e.inSwiftUI && isInside(e.containmentBounds, surface: e.surface,
                                                 enclosing: e.enclosingSurfaces,
                                                 regions: regions,
                                                 unmeasuredSurfaces: unmeasuredSurfaces,
                                                 overlapSuffices: e.layerMasked)

            let parentWithheld = e.parentId.map {
                d.dropped.contains($0) || (d.anonymised.contains($0) && !identityOnly.contains($0))
            } ?? false
            if markerAncestors.contains(e.id) {
                if inside || parentWithheld {
                    d.anonymised.insert(e.id)
                    d.placeholderOnly.insert(e.id)
                } else if e.inSwiftUI, overlapsRegion(e.containmentBounds, surface: e.surface,
                                                     enclosing: e.enclosingSurfaces,
                                                     regions: regions,
                                                     excludingMarkers: ownMarkers[e.id] ?? []) {
                    d.anonymised.insert(e.id)
                    identityOnly.insert(e.id)
                }
                continue
            }
            if inside || parentWithheld { d.dropped.insert(e.id); continue }

            if e.inSwiftUI && overlapsRegion(e.containmentBounds, surface: e.surface,
                                             enclosing: e.enclosingSurfaces, regions: regions) {
                d.anonymised.insert(e.id)
                identityOnly.insert(e.id)
            }
        }
        return d
    }

    static func overlapsRegion(_ bounds: Bounds, surface: Int?, enclosing: [Int],
                               regions: [Region], excludingMarkers: Set<Int> = []) -> Bool {
        regions.contains { r in
            (r.surface == surface || (r.surface.map { enclosing.contains($0) } ?? false))
                && overlaps(r.bounds, bounds, slack: containmentSlack)
                && !(r.markerKey.map { excludingMarkers.contains($0) } ?? false)
        }
    }

    public static func privacyRect(_ rect: Bounds, ancestorClip: Bounds?,
                                   window: Bounds?) -> Bounds {
        var r = rect
        for c in [ancestorClip, window].compactMap({ $0 }) {
            guard let i = intersection(r, c) else { return rect }
            r = i
        }
        return r
    }

    static func intersection(_ a: Bounds, _ b: Bounds) -> Bounds? {
        let x = max(a.x, b.x), y = max(a.y, b.y)
        let w = min(a.x + a.w, b.x + b.w) - x
        let h = min(a.y + a.h, b.y + b.h) - y
        return (w > 0 && h > 0) ? Bounds(x: x, y: y, w: w, h: h) : nil
    }

    public static func droppedBounds(_ entries: [RegionEntry],
                                     decision: RegionDecision) -> [Bounds] {
        guard !decision.dropped.isEmpty, let root = entries.first?.bounds else { return [] }
        var out: [Bounds] = []

        for e in entries where decision.dropped.contains(e.id) {
            let b = e.drawn ?? e.bounds
            let x = max(b.x, root.x), y = max(b.y, root.y)
            let w = min(b.x + b.w, root.x + root.w) - x
            let h = min(b.y + b.h, root.y + root.h) - y
            if w > 0 && h > 0 { out.append(Bounds(x: x, y: y, w: w, h: h)) }
        }
        return out
    }

    public static func leavesUncovered(dropped: [Bounds], painted: [Bounds]) -> Bool {
        dropped.contains { d in !painted.contains { contains($0, d, slack: 1e-6) } }
    }

    public static func isInside(_ bounds: Bounds, surface: Int?, enclosing: [Int] = [],
                                regions: [Region],
                                unmeasuredSurfaces: Set<Int> = [],
                                overlapSuffices: Bool = false) -> Bool {
        if let s = surface, unmeasuredSurfaces.contains(s) { return true }
        if enclosing.contains(where: { unmeasuredSurfaces.contains($0) }) { return true }
        return regions.contains { r in
            let applies = r.surface == surface
                || (r.surface.map { enclosing.contains($0) } ?? false)
            return applies && (contains(r.bounds, bounds)
                               || (overlapSuffices && overlaps(r.bounds, bounds)))
        }
    }

    public static func isInsideAnyRegion(_ bounds: Bounds, regions: [Bounds],
                                         overlapSuffices: Bool = false) -> Bool {
        regions.contains(where: {
            contains($0, bounds) || (overlapSuffices && overlaps($0, bounds))
        })
    }

    static func overlaps(_ a: Bounds, _ b: Bounds, slack: Double = 1e-6) -> Bool {
        let w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
        let h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
        return w > slack && h > slack
    }

    static func contains(_ outer: Bounds, _ inner: Bounds,
                         slack s: Double = containmentSlack) -> Bool {
        return inner.x >= outer.x - s && inner.y >= outer.y - s
            && inner.x + inner.w <= outer.x + outer.w + s
            && inner.y + inner.h <= outer.y + outer.h + s
    }

    /// A host's class defaults with the reserved hosted type removed, so no
    /// configuration can turn a SwiftUI surface `allowed`.
    public static func sanitized(classDefaults: [String: Treatment]) -> [String: Treatment] {
        var out = classDefaults
        out[hostedType] = nil
        return out
    }
}

public enum FrameCoverage {
    /// A skipped subtree's drawable rectangle and its nearest visited
    /// ancestor (nil when the walk's root itself was skipped).
    public struct Skipped: Equatable {
        public let bounds: Bounds
        public let parentId: Int?

        public let withheld: Bool
        public init(bounds: Bounds, parentId: Int?, withheld: Bool = false) {
            self.bounds = bounds; self.parentId = parentId; self.withheld = withheld
        }
    }

    public struct Overflow: Equatable {
        public let id: Int
        public let bounds: Bounds

        public let castShadow: Bool
        public init(id: Int, bounds: Bounds, castShadow: Bool = false) {
            self.id = id; self.bounds = bounds; self.castShadow = castShadow
        }
    }

    public enum Decision: Equatable {
        /// Rasterize, painting `extraMasks` with the mask colour.
        case paint(extraMasks: [Bounds])
        case refuse(String)
    }

    public static let withheldOverflowMargin = 10.0

    static func textFieldMargin(fontSize: Double) -> Double {
        guard fontSize.isFinite, fontSize > 0 else { return withheldOverflowMargin }
        return max(withheldOverflowMargin, (fontSize * 0.6).rounded(.up))
    }

    public static func withheldExtents(emitted: [Int: Treatment],
                                       emittedBounds: [Int: Bounds],
                                       margin: Double = withheldOverflowMargin,
                                       fieldMargins: [Int: Double] = [:]) -> [Int: Bounds] {
        var out: [Int: Bounds] = [:]
        for (id, t) in emitted where t == .blocked || t == .neverRecord {
            guard let base = emittedBounds[id], base.w > 0, base.h > 0 else { continue }
            let margin = max(margin, fieldMargins[id] ?? 0)
            out[id] = Bounds(x: base.x - margin, y: base.y - margin,
                             w: base.w + 2 * margin, h: base.h + 2 * margin)
        }
        return out
    }

    @available(*, deprecated, message: "use withheldExtents(emitted:emittedBounds:margin:)")
    public static func withheldExtents(pruned: [Int],
                                       parentOf: [Int: Int],
                                       emitted: [Int: Treatment],
                                       emittedBounds: [Int: Bounds],
                                       margin: Double = withheldOverflowMargin) -> [Int: Bounds] {
        withheldExtents(emitted: emitted, emittedBounds: emittedBounds, margin: margin)
    }

    public static func decide(droppedRegion: [Bounds], pruned: [Bounds],
                              skipped: [Skipped], emitted: [Int: Treatment],
                              painted: [Bounds], overflow: [Overflow] = [],
                              placeholderOnly: Set<Int> = []) -> Decision {
        var mustBeCovered = droppedRegion + pruned
        var masks: [Bounds] = []
        for o in overflow {
            if placeholderOnly.contains(o.id) { mustBeCovered.append(o.bounds); continue }
            switch emitted[o.id] {
            case .allowed? where !o.castShadow: continue
            case .allowed?, .masked?: masks.append(o.bounds)
            default: mustBeCovered.append(o.bounds)
            }
        }
        for s in skipped {
            if s.withheld || (s.parentId.map { placeholderOnly.contains($0) } ?? false) {
                mustBeCovered.append(s.bounds); continue
            }
            switch s.parentId.flatMap({ emitted[$0] }) {
            case .allowed?, .masked?: masks.append(s.bounds)
            default: mustBeCovered.append(s.bounds)
            }
        }

        if SwiftUISurfacePolicy.leavesUncovered(dropped: mustBeCovered, painted: painted + masks) {
            return .refuse("redaction_incomplete")
        }
        return .paint(extraMasks: masks.filter { m in
            !painted.contains { SwiftUISurfacePolicy.contains($0, m, slack: 1e-6) }
        })
    }
}
