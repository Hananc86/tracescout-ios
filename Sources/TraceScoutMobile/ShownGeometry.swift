import Foundation

#if canImport(UIKit)
import UIKit

final class ShownGeometry {
    struct Span: Equatable {
        var lo: Double, hi: Double
        init(_ v: Double) { lo = v; hi = v }
        init(_ a: Double, _ b: Double) { lo = min(a, b); hi = max(a, b) }
        func union(_ o: Span) -> Span { Span(min(lo, o.lo), max(hi, o.hi)) }
        static func + (a: Span, b: Span) -> Span { Span(a.lo + b.lo, a.hi + b.hi) }
        static func - (a: Span, b: Span) -> Span { Span(a.lo - b.hi, a.hi - b.lo) }
        static func * (a: Span, b: Span) -> Span {
            let p = [a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi]
            return Span(p.min()!, p.max()!)
        }

        func beyond(_ share: Double) -> Span { Span(lo - share * (hi - lo), hi + share * (hi - lo)) }
        var reach: Double { max(abs(lo), abs(hi)) }
    }

    struct Sweep {
        var x, y: Span
        var ox, oy, w, h: Span
        var ax, ay: Span
        var tx, ty: Span
        var sx, sy: Span

        var norm: Double
        var turned: Bool

        var slanted: Bool
        var transform: CATransform3D
        var transformMoves = false

        var path: CGRect?

        var line = 0.0, corner = 1.0
        var moves = false, resized = false, fades = false, shadow = false

        var unknown = false

        var follows = false

        var ownMotion = false

        init(_ l: CALayer) {
            x = Span(l.position.x); y = Span(l.position.y)
            ox = Span(l.bounds.minX); oy = Span(l.bounds.minY)
            w = Span(l.bounds.width); h = Span(l.bounds.height)
            ax = Span(l.anchorPoint.x); ay = Span(l.anchorPoint.y)
            transform = l.transform
            tx = Span(transform.m41); ty = Span(transform.m42)
            sx = Span(transform.m11); sy = Span(transform.m22)
            norm = ShownGeometry.norm(transform)
            turned = ShownGeometry.isTurned(transform)
            slanted = ShownGeometry.isSlanted(transform)
            path = ViewWalk.pathExtent(of: l)
        }

        mutating func join(_ o: Sweep) {
            x = x.union(o.x); y = y.union(o.y); ox = ox.union(o.ox); oy = oy.union(o.oy)
            w = w.union(o.w); h = h.union(o.h); ax = ax.union(o.ax); ay = ay.union(o.ay)
            tx = tx.union(o.tx); ty = ty.union(o.ty); sx = sx.union(o.sx); sy = sy.union(o.sy)
            norm = max(norm, o.norm); turned = turned || o.turned; slanted = slanted || o.slanted
            transformMoves = transformMoves || o.transformMoves
                || !CATransform3DEqualToTransform(transform, o.transform)
            if let p = o.path { path = path.map { $0.union(p) } ?? p }
            moves = moves || o.moves; resized = resized || o.resized
            fades = fades || o.fades; shadow = shadow || o.shadow; unknown = unknown || o.unknown
            follows = follows || o.follows; ownMotion = ownMotion || o.ownMotion
        }
    }

    private let root: UIView

    private var layers: [ObjectIdentifier: CALayer] = [:]
    private var sweeps: [ObjectIdentifier: Sweep] = [:]

    private var earlier: [ObjectIdentifier: [Any]] = [:]
    private var chains: [ObjectIdentifier: Bool] = [:]
    private var overrun = false

    private var oldContent = false

    init(root: UIView) {
        self.root = root
        read()
    }

    func finish() -> Bool {
        read(drawn: true)
        findWhatIsFollowed()

        let key = ObjectIdentifier(root.layer)
        if sweeps[key]?.resized ?? false { sweeps[key]?.unknown = true }
        return !overrun && !oldContent
    }

    private func read(drawn: Bool = false) {
        var scanned = 0
        var stack: [CALayer] = [root.layer]
        while let l = stack.popLast() {
            scanned += 1
            if scanned > ViewWalk.maxRegionScan { overrun = true; return }
            let keys = l.animationKeys() ?? []
            if keys.contains(where: { l.animation(forKey: $0).map { Self.showsOldContent($0, on: l) } ?? false }) {
                oldContent = true
            }
            let old = keys.compactMap { l.animation(forKey: $0) }.flatMap(Self.replaced)
            if !old.isEmpty {
                layers[ObjectIdentifier(l)] = l
                earlier[ObjectIdentifier(l), default: []] += old
            }
            let own = keys.isEmpty ? nil : Self.sweep(l, keys.compactMap { l.animation(forKey: $0) })

            let hidden = drawn ? Self.hiddenMotion(l, besides: own) : nil
            if var s = own ?? hidden {
                if let h = hidden, own != nil { s.join(h) }
                if s.moves || s.fades || s.shadow || s.unknown {
                    let key = ObjectIdentifier(l)
                    layers[key] = l
                    if let old = sweeps[key] { s.join(old) }
                    sweeps[key] = s
                }
            }
            stack.append(contentsOf: l.sublayers ?? [])
        }
    }

    static func showsOldContent(_ a: CAAnimation, on l: CALayer) -> Bool {
        return hasTransition(a) && !isOver(a, on: l)
    }

    private static func hasTransition(_ a: CAAnimation) -> Bool {
        a is CATransition || (a as? CAAnimationGroup)?.animations?.contains(where: hasTransition) ?? false
    }

    private static func isOver(_ a: CAAnimation, on l: CALayer) -> Bool {
        guard a.beginTime > 0, a.speed > 0 else { return false }

        return staysNew(a) && l.convertTime(CACurrentMediaTime(), from: nil) > a.beginTime + length(a) + 1
    }

    private static func once(_ a: CAAnimation) -> Double { a.duration > 0 ? a.duration : 0.25 }

    private static func length(_ a: CAAnimation) -> Double {
        let turn = once(a) * (a.autoreverses ? 2 : 1)
        let all = a.repeatDuration > 0 ? a.repeatDuration : turn * Double(max(1, a.repeatCount))
        return (all + abs(a.timeOffset)) / Double(a.speed)
    }

    private static func staysNew(_ a: CAAnimation) -> Bool {
        guard a.fillMode == .forwards || a.fillMode == .both else { return true }
        let turns = a.repeatDuration > 0 ? a.repeatDuration / once(a) : Double(a.repeatCount)
        guard !a.autoreverses, turns == turns.rounded() else { return false }
        if let t = a as? CATransition { return t.endProgress >= 1 }
        return ((a as? CAAnimationGroup)?.animations ?? []).filter(hasTransition).allSatisfy {
            $0.speed > 0 && $0.beginTime + length($0) <= once(a) && staysNew($0)
        }
    }

    private static func seen(_ l: CALayer) -> CALayer? { l.presentation() }

    static func hiddenMotion(_ l: CALayer, besides known: Sweep?) -> Sweep? {
        guard !(known?.unknown ?? false), let p = seen(l) else { return nil }
        func off(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) > 0.01 }
        func out(_ v: CGFloat, _ of: Span) -> Bool { Double(v) < of.lo - 0.01 || Double(v) > of.hi + 0.01 }
        let k = known ?? Sweep(l), b = p.bounds
        var s = Sweep(l)
        s.unknown = out(p.position.x, k.x) || out(p.position.y, k.y)
            || out(b.minX, k.ox) || out(b.minY, k.oy) || out(b.width, k.w) || out(b.height, k.h)
            || out(p.anchorPoint.x, k.ax) || out(p.anchorPoint.y, k.ay)
            || !k.transformMoves && !same(k.transform, p.transform) || !same(l.sublayerTransform, p.sublayerTransform)
        s.moves = s.unknown
        s.fades = abs(l.opacity - p.opacity) > 0.001 || l.isHidden != p.isHidden
        s.shadow = abs(l.shadowOpacity - p.shadowOpacity) > 0.001 || off(l.shadowRadius, p.shadowRadius)
            || off(l.shadowOffset.width, p.shadowOffset.width) || off(l.shadowOffset.height, p.shadowOffset.height)
        return s.unknown || s.fades || s.shadow ? s : nil
    }

    private static func following(_ l: CALayer, _ s: inout Sweep, alone: Bool) {
        guard let p = seen(l) else { s.unknown = true; return }
        let own = s.moves
        var q = Sweep(p)
        q.resized = p.bounds.size != l.bounds.size
        q.fades = l.opacity != p.opacity || l.isHidden != p.isHidden
        if alone { s = q } else { s.join(q) }
        s.follows = true; s.moves = true; s.ownMotion = own
    }

    private func findWhatIsFollowed() {
        let followers = sweeps.filter { $0.value.follows && !$0.value.unknown }.map(\.key)
        var movers = sweeps.filter {
            $0.value.unknown || $0.value.moves && (!$0.value.follows || $0.value.ownMotion)
        }.compactMap { layers[$0.key] }
        guard !followers.isEmpty, !movers.isEmpty else { return }
        guard let top = Self.seen(root.layer) else { followers.forEach { sweeps[$0]?.unknown = true }; return }
        var scanned = 0

        let around = followers.map { f -> Set<ObjectIdentifier> in
            var up: Set<ObjectIdentifier> = [], cur = layers[f]
            while let c = cur, c !== root.layer { up.insert(ObjectIdentifier(c)); cur = c.superlayer }
            return up
        }
        while !movers.isEmpty {
            var next: [CALayer] = []
            for (i, f) in followers.enumerated() where !(sweeps[f]?.unknown ?? true) {
                guard let l = layers[f] else { continue }
                if mayFollow(l, one: movers.filter { !around[i].contains(ObjectIdentifier($0)) }, top, &scanned) {
                    sweeps[f]?.unknown = true
                    next.append(l)
                }
            }
            movers = next
        }
    }

    private func mayFollow(_ l: CALayer, one movers: [CALayer], _ top: CALayer, _ scanned: inout Int) -> Bool {
        guard let p = Self.seen(l) else { return true }
        let b = p.bounds, at = p.convert(CGPoint(x: b.minX + p.anchorPoint.x * b.width, y: b.minY + p.anchorPoint.y * b.height), to: top)
        var stack = movers
        while let c = stack.popLast() {
            scanned += 1
            guard scanned <= ViewWalk.maxRegionScan, let q = Self.seen(c) else { return true }
            let size = q.bounds.size
            if q.convert(q.bounds, to: top).insetBy(dx: -1, dy: -1).contains(at)
                || size.width > 0 && abs(size.width - b.width) < 1 && abs(size.height - b.height) < 1 { return true }
            stack.append(contentsOf: c.sublayers ?? [])
        }
        return false
    }

    private static func same(_ a: CATransform3D, _ b: CATransform3D) -> Bool {
        if CATransform3DEqualToTransform(a, b) { return true }
        func n(_ m: CATransform3D) -> [CGFloat] {
            [m.m11, m.m12, m.m13, m.m14, m.m21, m.m22, m.m23, m.m24, m.m31, m.m32, m.m33, m.m34, m.m41, m.m42, m.m43, m.m44]
        }
        return !zip(n(a), n(b)).contains { abs($0 - $1) > 0.0001 }
    }

    static func sweep(_ l: CALayer, _ animations: [CAAnimation]) -> Sweep {
        var s = Sweep(l)
        var flat: [CAPropertyAnimation] = [], follows = false
        var stack = animations
        while let a = stack.popLast() {
            if let g = a as? CAAnimationGroup { stack.append(contentsOf: g.animations ?? []); continue }

            if a is CATransition { continue }
            guard let p = a as? CAPropertyAnimation else { follows = true; continue }
            flat.append(p)
        }

        func scales(_ p: CAPropertyAnimation) -> Bool { p.keyPath?.hasPrefix("transform.scale") ?? false }
        func rank(_ p: CAPropertyAnimation) -> Int {
            if p.isAdditive { return scales(p) ? 3 : 4 }
            return scales(p) ? ((p as? CABasicAnimation)?.byValue == nil ? 1 : 2) : 0
        }
        for turn in 0...4 { for p in flat where rank(p) == turn { apply(p, to: &s, l) } }
        if s.slanted && flat.contains(where: scales) { s.unknown = true }
        if follows && !s.unknown { following(l, &s, alone: flat.isEmpty) }
        return s
    }

    private static func apply(_ p: CAPropertyAnimation, to s: inout Sweep, _ l: CALayer) {
        guard let path = p.keyPath else { s.unknown = true; return }
        let parts = path.split(separator: ".").map(String.init), sub = parts.dropFirst().joined(separator: ".")
        switch parts.first ?? "" {
        case "opacity", "hidden": s.fades = true; return
        case let n where n.hasPrefix("shadow"): s.shadow = true; return
        case "sublayerTransform": s.moves = true; s.unknown = true; return

        case "masksToBounds": s.moves = true; s.unknown = true; return
        case "position", "bounds", "anchorPoint", "transform", "path", "lineWidth", "zPosition": break

        case "instanceCount":
            if let r = l as? CAReplicatorLayer, r.instanceCount <= 1 { s.moves = true; s.unknown = true }
            return

        case "strokeColor":
            guard let shape = l as? CAShapeLayer, shape.strokeColor == nil else { return }
        case "miterLimit": guard l is CAShapeLayer else { return }

        case "anchorPointZ": s.moves = true; s.unknown = true; return

        default: return
        }
        s.moves = true

        if p.isCumulative && (p.repeatCount > 1 || p.repeatDuration > 0) { s.unknown = true; return }
        let over = overshoot(p), add = p.isAdditive

        if (p as? CAKeyframeAnimation)?.rotationMode != nil { s.transformMoves = true; s.turned = true }

        func change(_ current: Span, _ i: Int, _ n: Int) -> Span {
            guard let v = values(p, i, of: n, current: current) else { s.unknown = true; return current }
            return add ? current + v.beyond(over).union(Span(0)) : current.union(v.beyond(over))
        }
        switch (parts[0], sub) {
        case ("position", ""): s.x = change(s.x, 0, 2); s.y = change(s.y, 1, 2)
        case ("position", "x"): s.x = change(s.x, 0, 1)
        case ("position", "y"): s.y = change(s.y, 0, 1)
        case ("anchorPoint", ""): s.ax = change(s.ax, 0, 2); s.ay = change(s.ay, 1, 2)
        case ("anchorPoint", "x"): s.ax = change(s.ax, 0, 1)
        case ("anchorPoint", "y"): s.ay = change(s.ay, 0, 1)
        case ("bounds", ""):
            s.ox = change(s.ox, 0, 4); s.oy = change(s.oy, 1, 4)
            s.w = change(s.w, 2, 4); s.h = change(s.h, 3, 4); s.resized = true
        case ("bounds", "origin"): s.ox = change(s.ox, 0, 2); s.oy = change(s.oy, 1, 2)
        case ("bounds", "origin.x"): s.ox = change(s.ox, 0, 1)
        case ("bounds", "origin.y"): s.oy = change(s.oy, 0, 1)
        case ("bounds", "size"): s.w = change(s.w, 0, 2); s.h = change(s.h, 1, 2); s.resized = true
        case ("bounds", "size.width"): s.w = change(s.w, 0, 1); s.resized = true
        case ("bounds", "size.height"): s.h = change(s.h, 0, 1); s.resized = true
        case ("transform", ""): matrices(p, over, &s)
        case ("transform", let t) where t.hasPrefix("rotation"): s.transformMoves = true; s.turned = true
        case ("transform", let t) where t.hasPrefix("scale"):
            s.transformMoves = true

            let own = s.transform, far = max(s.norm, Self.length(own.m31, own.m32, own.m33))
            let base = s.turned ? Span(-far, far) : t.hasSuffix(".x") ? s.sx : t.hasSuffix(".y") ? s.sy
                : s.sx.union(s.sy).union(Span(own.m33))
            let one = change(base, 0, 1)
            if !t.hasSuffix(".y") { s.sx = s.sx.union(one) }
            if !t.hasSuffix(".x") { s.sy = s.sy.union(one) }
            s.norm = max(s.norm, one.reach)
        case ("transform", "translation"): s.transformMoves = true; s.tx = change(s.tx, 0, 2); s.ty = change(s.ty, 1, 2)
        case ("transform", "translation.x"): s.transformMoves = true; s.tx = change(s.tx, 0, 1)
        case ("transform", "translation.y"): s.transformMoves = true; s.ty = change(s.ty, 0, 1)
        case ("transform", "translation.z"): break

        case ("zPosition", ""): break
        case ("path", ""), ("lineWidth", ""), ("strokeColor", ""), ("miterLimit", ""): shape(p, over, &s, l)
        default: s.unknown = true
        }
    }

    private static func values(_ p: CAPropertyAnimation, _ i: Int, of n: Int, current: Span) -> Span? {
        if p.valueFunction != nil { return nil }
        func one(_ v: Any) -> Double? {
            let c = numbers(v)
            return c.count == n && c[i].isFinite ? c[i] : nil
        }
        if let k = p as? CAKeyframeAnimation {
            if let path = k.path {
                let b = path.boundingBox
                guard n == 2, !b.isNull else { return nil }
                return i == 0 ? Span(b.minX, b.maxX) : Span(b.minY, b.maxY)
            }
            let all = (k.values ?? []).map(one)
            guard let first = all.first, first != nil, !all.contains(where: { $0 == nil }) else { return nil }
            return all.reduce(Span(first!)) { $0.union(Span($1!)) }
        }
        guard let b = p as? CABasicAnimation else { return nil }
        let from = b.fromValue.map(one), to = b.toValue.map(one), by = b.byValue.map(one)
        for v in [from, to, by] { if let v = v, v == nil { return nil } }
        switch (from ?? nil, to ?? nil, by ?? nil) {
        case (let f?, let t?, _): return Span(f, t)
        case (let f?, nil, let d?): return Span(f, f + d)
        case (nil, let t?, let d?): return Span(t - d, t)
        case (let v?, nil, nil), (nil, let v?, nil): return current.union(Span(v))
        case (nil, nil, let d?): return current.union(current + Span(d))
        case (nil, nil, nil): return current
        }
    }

    static func overshoot(_ p: CAPropertyAnimation) -> Double {
        var out = 0.0
        for f in ((p as? CAKeyframeAnimation)?.timingFunctions ?? []) + [p.timingFunction].compactMap({ $0 }) {
            for i in 1...2 {
                var c: [Float] = [0, 0]
                f.getControlPoint(at: i, values: &c)
                out = max(out, Double(-c[1]), Double(c[1]) - 1)
            }
        }

        if let k = p as? CAKeyframeAnimation, k.calculationMode == .cubic || k.calculationMode == .cubicPaced {
            out = max(out, 1)
        }
        if let s = p as? CASpringAnimation {
            let w = (Double(s.stiffness) / max(Double(s.mass), 1e-9)).squareRoot()
            guard w > 0 else { return .infinity }
            let z = Double(s.damping) / (2 * max(Double(s.mass), 1e-9) * w)
            let swing = z >= 1 ? 0 : z <= 0 ? 1 : exp(-Double.pi * z / (1 - z * z).squareRoot())
            out = max(out, swing + abs(Double(s.initialVelocity)) / w)
        }
        return out
    }

    private static func matrices(_ p: CAPropertyAnimation, _ over: Double, _ s: inout Sweep) {
        s.transformMoves = true
        var all: [CATransform3D] = []
        func take(_ v: Any?) {
            guard let v = v else { return }
            guard let n = v as? NSValue, String(cString: n.objCType).hasPrefix("{CATransform3D") else { s.unknown = true; return }
            all.append(n.caTransform3DValue)
        }
        if p.valueFunction != nil { s.unknown = true; return }
        if let k = p as? CAKeyframeAnimation {
            if k.path != nil { s.unknown = true }
            (k.values ?? []).forEach(take)
        } else if let b = p as? CABasicAnimation {
            take(b.fromValue); take(b.toValue)

            if b.byValue != nil { s.unknown = true }
            if b.fromValue == nil || b.toValue == nil { all.append(s.transform) }
        } else { s.unknown = true }
        guard !s.unknown, !all.isEmpty else { return }
        if all.contains(where: { !isFlat($0) }) { s.unknown = true; return }
        func span(_ f: (CATransform3D) -> CGFloat) -> Span {
            all.reduce(Span(f(all[0]))) { $0.union(Span(f($1))) }.beyond(over)
        }
        let n = all.map(norm).max()! * (1 + 2 * over)
        let tx = span { $0.m41 }, ty = span { $0.m42 }, sx = span { $0.m11 }, sy = span { $0.m22 }
        let turned = all.contains(where: isTurned)
        if p.isAdditive {
            let own = Span(-s.norm, s.norm).union(Span(1)), far = max(s.tx.reach, s.ty.reach) * (n + 1)
            let swing = far > 0 ? Span(-far * 1.5, far * 1.5) : Span(0)
            let wide = tx.reach > 0 || ty.reach > 0
            let plain = !s.turned && !turned
            let ex = plain ? tx.union(tx * s.sx) : (wide ? Span(-1, 1) * Span(max(tx.reach, ty.reach) * 1.5) * own : Span(0))
            let ey = plain ? ty.union(ty * s.sy) : ex
            s.tx = (s.tx + ex.union(Span(0))).union(swing); s.ty = (s.ty + ey.union(Span(0))).union(swing)
            s.sx = s.sx.union(s.sx * sx); s.sy = s.sy.union(s.sy * sy)
            s.norm = max(s.norm, s.norm * n)
        } else {
            s.tx = s.tx.union(tx); s.ty = s.ty.union(ty); s.sx = s.sx.union(sx); s.sy = s.sy.union(sy)
            s.norm = max(s.norm, n)
        }
        s.turned = s.turned || turned

        s.slanted = s.slanted || all.contains(where: isSlanted) || p.isAdditive && s.turned
    }

    private static func shape(_ p: CAPropertyAnimation, _ over: Double, _ s: inout Sweep, _ l: CALayer) {
        guard let shape = l as? CAShapeLayer else { return }
        var box = s.path
        func take(_ v: Any?) {
            guard let v = v, p.keyPath == "path" else { return }
            guard CFGetTypeID(v as CFTypeRef) == CGPath.typeID else { s.unknown = true; return }
            let b = (v as! CGPath).boundingBoxOfPath
            if !b.isNull { box = box.map { $0.union(b) } ?? b }
        }
        if let k = p as? CAKeyframeAnimation { (k.values ?? []).forEach(take) }
        if let b = p as? CABasicAnimation { take(b.fromValue); take(b.toValue); if b.byValue != nil { s.unknown = true } }

        let line = Double(shape.lineWidth), corner = Double(shape.miterLimit)
        s.line = max(s.line, line); s.corner = max(s.corner, corner)
        if p.keyPath == "lineWidth" {
            guard let v = values(p, 0, of: 1, current: Span(line)) else { s.unknown = true; return }
            s.line = max(s.line, line + v.beyond(over).reach)
        }
        if p.keyPath == "miterLimit" {
            guard let v = values(p, 0, of: 1, current: Span(corner)) else { s.unknown = true; return }
            s.corner = max(s.corner, corner + v.beyond(over).reach)
        }
        guard var out = box else { return }

        let grow = CGFloat(s.line * s.corner)
        out = out.insetBy(dx: -grow - out.width * CGFloat(over), dy: -grow - out.height * CGFloat(over))
        s.path = out
    }

    private static func numbers(_ v: Any) -> [Double] {
        if let n = v as? NSNumber { return [n.doubleValue] }
        guard let v = v as? NSValue else { return [] }
        switch String(cString: v.objCType) {
        case let t where t.hasPrefix("{CGPoint"):
            return [Double(v.cgPointValue.x), Double(v.cgPointValue.y)]
        case let t where t.hasPrefix("{CGSize"):
            return [Double(v.cgSizeValue.width), Double(v.cgSizeValue.height)]
        case let t where t.hasPrefix("{CGRect"):
            let r = v.cgRectValue
            return [r.minX, r.minY, r.width, r.height].map { Double($0) }
        default: return []
        }
    }

    static func isFlat(_ m: CATransform3D) -> Bool {
        m.m14 == 0 && m.m24 == 0 && m.m34 == 0 && m.m44 == 1
    }

    static func isTurned(_ m: CATransform3D) -> Bool {
        [m.m12, m.m21, m.m13, m.m23, m.m31, m.m32].contains { abs($0) > 1e-9 } || m.m11 < 0 || m.m22 < 0
    }
    private static func length(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat) -> Double { Double(x * x + y * y + z * z).squareRoot() }
    private static func between(_ m: CATransform3D) -> Double { Double(m.m11 * m.m21 + m.m12 * m.m22 + m.m13 * m.m23) }

    static func isSlanted(_ m: CATransform3D) -> Bool {
        abs(between(m)) > 1e-6 * max(1e-9, length(m.m11, m.m12, m.m13) * length(m.m21, m.m22, m.m23))
    }

    static func norm(_ m: CATransform3D) -> Double {
        let a = length(m.m11, m.m12, m.m13), b = length(m.m21, m.m22, m.m23), g = between(m)
        let e = (a * a + b * b) / 2, f = (a * a - b * b) / 2
        return (e + (f * f + g * g).squareRoot()).squareRoot()
    }

    func fades(_ l: CALayer) -> Bool { sweeps[ObjectIdentifier(l)]?.fades ?? false }

    func pictures(of l: CALayer) -> [Any] { earlier[ObjectIdentifier(l)] ?? [] }

    private static func replaced(_ a: CAAnimation) -> [Any] {
        if let g = a as? CAAnimationGroup { return (g.animations ?? []).flatMap(replaced) }
        guard let p = a as? CAPropertyAnimation else { return [] }

        if p.keyPath == "contentsScale" || p.keyPath == "contentsRect" { return ["of no known size"] }
        guard p.keyPath == "contents" else { return [] }

        let all = (p as? CAKeyframeAnimation)?.values
            ?? (p as? CABasicAnimation).map { [$0.fromValue ?? "of no known size", $0.toValue].compactMap { $0 } }
        return all?.filter { !($0 is NSNull) } ?? ["of no known size"]
    }

    func shadowMoves(_ l: CALayer) -> Bool { sweeps[ObjectIdentifier(l)]?.shadow ?? false }

    func moves(_ l: CALayer) -> Bool {
        if sweeps.isEmpty { return false }
        var seen: [ObjectIdentifier] = []
        var cur: CALayer? = l
        var out = false
        while let c = cur {
            let key = ObjectIdentifier(c)
            if let known = chains[key] { out = known; break }
            seen.append(key)
            if let s = sweeps[key], s.moves || s.unknown { out = true; break }
            if c === root.layer { break }
            cur = c.superlayer
        }
        for key in seen { chains[key] = out }
        return out
    }

    static let anywhere = CGRect(x: -100_000, y: -100_000, width: 200_000, height: 200_000)
    static func isAnywhere(_ width: Double) -> Bool { width >= 199_999 }

    func rect(_ r: CGRect, of l: CALayer, in ancestor: CALayer? = nil) -> CGRect {
        guard let out = swept(r, l, ancestor), ViewWalk.isFinite(out), out.width < Self.anywhere.width,
              out.height < Self.anywhere.height else { return Self.anywhere }
        return out
    }

    private func swept(_ r: CGRect, _ l: CALayer, _ ancestor: CALayer?) -> CGRect? {
        let top = ancestor ?? root.layer

        let own = sweeps[ObjectIdentifier(l)] ?? Sweep(l)
        if own.unknown { return nil }
        let b = l.bounds
        var content = r
        if let p = own.path, own.moves {
            if !l.masksToBounds {
                content = content.union(p)
            } else if !r.contains(b) {
                let edge = CGRect(x: own.ox.lo, y: own.oy.lo, width: own.ox.hi - own.ox.lo + own.w.hi,
                                  height: own.oy.hi - own.oy.lo + own.h.hi)
                let seen = p.intersection(edge)
                if !seen.isNull { content = content.union(seen) }
            }
        }

        if content != b {
            content = content.insetBy(dx: -CGFloat(max(own.ox.hi - Double(b.minX), Double(b.minX) - own.ox.lo)),
                                      dy: -CGFloat(max(own.oy.hi - Double(b.minY), Double(b.minY) - own.oy.lo)))
        }

        let kx = own.resized && b.width > 0 ? max(1, own.w.reach / Double(b.width)) : 1
        let ky = own.resized && b.height > 0 ? max(1, own.h.reach / Double(b.height)) : 1
        if own.resized && (b.width <= 0 || b.height <= 0) && r != b { return nil }
        let left = Double(b.minX - content.minX), right = Double(content.maxX - b.maxX)
        let above = Double(b.minY - content.minY), below = Double(content.maxY - b.maxY)
        func out(_ d: Double, _ k: Double) -> Double { d > 0 ? d * k : (own.resized ? 0 : d) }

        var loose: (x: Span, y: Span)?
        if own.resized, l.contents != nil || !pictures(of: l).isEmpty, l.contentsGravity != .resize, l.contentsGravity != .resizeAspect {
            let k = max(kx, ky), cw = Double(content.width) * k, ch = Double(content.height) * k
            loose = (Span(min(0, own.w.lo - cw), max(cw, own.w.hi)), Span(min(0, own.h.lo - ch), max(ch, own.h.hi)))
        }
        if l === top {
            guard ancestor == nil else {
                let r = CGRect(x: own.ox.lo - out(left, kx), y: own.oy.lo - out(above, ky),
                               width: own.ox.hi - own.ox.lo + own.w.hi + out(left, kx) + out(right, kx),
                               height: own.oy.hi - own.oy.lo + own.h.hi + out(above, ky) + out(below, ky))
                guard let c = loose else { return r }
                let x = own.ox + c.x, y = own.oy + c.y
                return r.union(CGRect(x: x.lo, y: y.lo, width: x.hi - x.lo, height: y.hi - y.lo))
            }
            return root.convert(content, to: nil)
        }
        var x = Span(-own.ax.hi * own.w.hi - out(left, kx), (1 - own.ax.lo) * own.w.hi + out(right, kx))
        var y = Span(-own.ay.hi * own.h.hi - out(above, ky), (1 - own.ay.lo) * own.h.hi + out(below, ky))
        if own.ax.lo < 0 || own.ax.hi > 1 || own.ay.lo < 0 || own.ay.hi > 1 {
            x = Span(0, 1) * own.w - own.ax * own.w + Span(-out(left, kx), out(right, kx))
            y = Span(0, 1) * own.h - own.ay * own.h + Span(-out(above, ky), out(below, ky))
        }
        if own.resized, content != b || own.path != nil || l.shadowPath != nil {
            x = x.union(Span(content.minX, content.maxX) - (own.ox + own.ax * own.w))
            y = y.union(Span(content.minY, content.maxY) - (own.oy + own.ay * own.h))
        }
        if let c = loose { x = x.union(c.x - own.ax * own.w); y = y.union(c.y - own.ay * own.h) }
        var cur = l, s = own, depth = 0
        while true {
            depth += 1
            guard depth <= ViewWalk.maxAncestorDepth, let up = cur.superlayer else { return nil }

            guard Self.isFlat(s.transform), cur.anchorPointZ == 0, !(up is CATransformLayer), !(cur is CATransformLayer),
                  CATransform3DIsIdentity(up.sublayerTransform) else { return nil }
            if s.transformMoves {
                if s.turned {
                    let d = s.norm * (x.reach * x.reach + y.reach * y.reach).squareRoot()
                    x = Span(-d, d); y = Span(-d, d)
                } else {
                    x = x * s.sx; y = y * s.sy
                }
                x = x + s.tx; y = y + s.ty
            } else {
                let m = s.transform
                let nx = x * Span(m.m11) + y * Span(m.m21) + Span(m.m41)
                y = x * Span(m.m12) + y * Span(m.m22) + Span(m.m42); x = nx
            }
            x = x + s.x; y = y + s.y
            if up === top { break }
            cur = up
            s = sweeps[ObjectIdentifier(up)] ?? Sweep(up)
            if s.unknown { return nil }

            x = x - (s.ox + s.ax * s.w); y = y - (s.oy + s.ay * s.h)
        }
        if ancestor == nil {
            let t = sweeps[ObjectIdentifier(root.layer)] ?? Sweep(root.layer)
            if t.unknown { return nil }
            let box = CGRect(x: x.lo, y: y.lo, width: x.hi - x.lo, height: y.hi - y.lo)
            let o = root.bounds.origin
            return root.convert(CGRect(x: box.minX + o.x - CGFloat(t.ox.hi), y: box.minY + o.y - CGFloat(t.oy.hi),
                                       width: box.width + CGFloat(t.ox.hi - t.ox.lo),
                                       height: box.height + CGFloat(t.oy.hi - t.oy.lo)), to: nil)
        }
        return CGRect(x: x.lo, y: y.lo, width: x.hi - x.lo, height: y.hi - y.lo)
    }

    struct Pose {
        var bounds: CGRect
        var position: CGPoint, zPosition: CGFloat
        var anchor: CGPoint, anchorZ: CGFloat
        var transform: CATransform3D, sublayers: CATransform3D

        init(_ l: CALayer) {
            bounds = l.bounds; position = l.position; zPosition = l.zPosition
            anchor = l.anchorPoint; anchorZ = l.anchorPointZ
            transform = l.transform; sublayers = l.sublayerTransform
        }

        var pivot: CGPoint {
            CGPoint(x: bounds.minX + anchor.x * bounds.width, y: bounds.minY + anchor.y * bounds.height)
        }
    }

    static func matrix(from l: CALayer, to top: CALayer) -> CATransform3D? {
        var m = CATransform3DIdentity
        var cur = l, depth = 0
        while cur !== top {
            depth += 1
            guard depth <= ViewWalk.maxAncestorDepth, let up = cur.superlayer else { return nil }
            let p = Pose(cur), q = Pose(up)
            m = CATransform3DConcat(m, CATransform3DMakeTranslation(-p.pivot.x, -p.pivot.y, -p.anchorZ))
            m = CATransform3DConcat(m, p.transform)
            m = CATransform3DConcat(m, CATransform3DMakeTranslation(p.position.x, p.position.y, p.zPosition))
            if !CATransform3DIsIdentity(q.sublayers) {
                m = CATransform3DConcat(m, CATransform3DMakeTranslation(-q.pivot.x, -q.pivot.y, 0))
                m = CATransform3DConcat(m, q.sublayers)
                m = CATransform3DConcat(m, CATransform3DMakeTranslation(q.pivot.x, q.pivot.y, 0))
            }

            if !(up is CATransformLayer) { m.m13 = 0; m.m23 = 0; m.m33 = 0; m.m43 = 0 }
            cur = up
        }
        return m
    }

    static func project(_ r: CGRect, _ m: CATransform3D) -> CGRect? {
        var x0 = CGFloat.infinity, y0 = CGFloat.infinity, x1 = -CGFloat.infinity, y1 = -CGFloat.infinity
        for (x, y) in [(r.minX, r.minY), (r.maxX, r.minY), (r.minX, r.maxY), (r.maxX, r.maxY)] {
            let w = x * m.m14 + y * m.m24 + m.m44
            guard w > 1e-3 else { return nil }
            let px = (x * m.m11 + y * m.m21 + m.m41) / w, py = (x * m.m12 + y * m.m22 + m.m42) / w
            x0 = min(x0, px); x1 = max(x1, px); y0 = min(y0, py); y1 = max(y1, py)
        }
        let out = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        return ViewWalk.isFinite(out) ? out : nil
    }
}

extension ViewWalk {
    static func isFinite(_ r: CGRect) -> Bool {
        r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite
    }

    static func pathExtent(of l: CALayer) -> CGRect? {
        guard let shape = l as? CAShapeLayer, let path = shape.path else { return nil }
        var pb = path.boundingBoxOfPath
        if pb.isNull { return nil }
        if shape.strokeColor != nil && shape.lineWidth > 0 {
            let k = shape.lineWidth * max(1, shape.miterLimit)
            pb = pb.insetBy(dx: -k, dy: -k)
        }
        return pb
    }

    static func windowRect(of view: UIView, shown: ShownGeometry? = nil) -> CGRect {
        if let s = shown, s.moves(view.layer) { return s.rect(view.layer.bounds, of: view.layer) }
        return measured(view.convert(view.bounds, to: nil), view.bounds, of: view.layer, in: view)
    }

    static func windowRect(_ r: CGRect, of layer: CALayer, in view: UIView, shown: ShownGeometry?) -> CGRect {
        if let s = shown, s.moves(layer) { return s.rect(r, of: layer) }
        return measured(view.convert(view.layer.convert(r, from: layer), to: nil), r, of: layer, in: view)
    }

    private static func measured(_ box: CGRect, _ r: CGRect, of layer: CALayer, in view: UIView) -> CGRect {
        guard !isFinite(box) || passesTheEye(r, of: layer) else { return box }
        if let w = view.window { return w.bounds }
        var top = view, depth = 0
        while let up = top.superview, depth < maxAncestorDepth { top = up; depth += 1 }
        return isFinite(top.bounds) ? top.bounds : CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    static func passesTheEye(_ r: CGRect, of layer: CALayer) -> Bool {
        var top = layer, depth = 0, deep = false
        while let up = top.superlayer {
            deep = deep || !CATransform3DIsAffine(top.transform) || !CATransform3DIsAffine(up.sublayerTransform)
            top = up; depth += 1
            if depth > maxAncestorDepth { return true }
        }
        guard deep else { return false }
        return ShownGeometry.matrix(from: layer, to: top)
            .flatMap { ShownGeometry.project(r, $0) } == nil
    }
}
#endif
