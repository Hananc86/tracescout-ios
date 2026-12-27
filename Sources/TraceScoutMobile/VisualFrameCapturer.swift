import Foundation
#if canImport(UIKit)
import UIKit
import CryptoKit

public enum VisualFrameCapturer {
    private static let maskColor = UIColor(red: 0x25 / 255, green: 0x63 / 255,
                                           blue: 0xEB / 255, alpha: 1)
    private static let blockColor = UIColor(red: 0x92 / 255, green: 0x40 / 255,
                                            blue: 0x0E / 255, alpha: 1)

    private static let unownedColor = UIColor(white: 0.5, alpha: 1)

    public enum Result: Equatable {
        case ok(VisualFrameFacts)

        case refused(String)
    }

    public static func capture(root: UIView,
                               nodes: [WireNode],
                               captureMode: String?,
                               captureReason: String = FrameBudgets.captureReason,
                               windowSecure: Bool = false,
                               extraMasks: [Bounds] = [],
                               maxDim: Int = FrameBudgets.maxDim,
                               quality: Int = FrameBudgets.quality,
                               frameId: String = UUID().uuidString) -> Result {
        capture(encoded: nil, root: root, nodes: nodes, captureMode: captureMode, captureReason: captureReason,
                windowSecure: windowSecure, extraMasks: extraMasks, maxDim: maxDim,
                quality: quality, frameId: frameId, afterDrawing: nil)
    }

    struct Cover {
        var nodes: [WireNode]
        var extraMasks: [Bounds]
    }

    static func capture(encoded: ((Data) -> Void)?,
                        root: UIView, nodes: [WireNode], captureMode: String?,
                        captureReason: String, windowSecure: Bool, extraMasks: [Bounds],
                        maxDim: Int = FrameBudgets.maxDim, quality: Int = FrameBudgets.quality,
                        frameId: String = UUID().uuidString,
                        afterDrawing: (() -> (cover: Cover?, refusal: String))?) -> Result {
        let decision = FrameGate.decide(captureMode: captureMode,
                                        privacyProcessed: !nodes.isEmpty,
                                        platformSecure: windowSecure,
                                        captureReason: captureReason)
        guard decision.capture else { return .refused(decision.refusal ?? "refused") }

        guard let window = root.window else { return .refused("capture_root_detached") }

        let canvas = window.bounds
        let cw = Int(canvas.width.rounded()), ch = Int(canvas.height.rounded())
        guard cw > 0, ch > 0 else { return .refused("frame_dimensions_invalid") }

        let rootRect = root.bounds
        guard rootRect.width >= 1, rootRect.height >= 1 else {
            return .refused("frame_dimensions_invalid")
        }

        let o = root.convert(CGPoint(x: rootRect.minX, y: rootRect.minY), to: window)
        let ux = root.convert(CGPoint(x: rootRect.minX + 1, y: rootRect.minY), to: window)
        let uy = root.convert(CGPoint(x: rootRect.minX, y: rootRect.minY + 1), to: window)
        let basisIsIdentity = abs((ux.x - o.x) - 1) < 0.001 && abs(ux.y - o.y) < 0.001
            && abs(uy.x - o.x) < 0.001 && abs((uy.y - o.y) - 1) < 0.001
        guard basisIsIdentity else { return .refused("capture_root_transformed") }

        let rootOwned = CGRect(x: o.x, y: o.y,
                               width: rootRect.width, height: rootRect.height)
        let ownedRect = ViewWalk.ancestorClip(of: root).map { rootOwned.intersection($0) } ?? rootOwned
        guard !ownedRect.isNull, ownedRect.width >= 1, ownedRect.height >= 1 else {
            return .refused("frame_dimensions_invalid")
        }

        let maxSide = max(cw, ch)
        let scale: CGFloat = maxSide > maxDim ? CGFloat(maxDim) / CGFloat(maxSide) : 1
        let outW = max(1, Int(CGFloat(cw) * scale))
        let outH = max(1, Int(CGFloat(ch) * scale))

        var cover = Cover(nodes: nodes, extraMasks: extraMasks)
        var (maskRects, blockRects) = rectangles(cover)
        var refusal: String?

        let fmt = UIGraphicsImageRendererFormat()

        fmt.scale = 1
        fmt.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: outW, height: outH),
                                               format: fmt)

        let image = renderer.image { ctx in
            ctx.cgContext.saveGState()
            ctx.cgContext.scaleBy(x: scale, y: scale)

            unownedColor.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))

            ctx.cgContext.saveGState()
            ctx.cgContext.clip(to: ownedRect)

            root.drawHierarchy(in: rootOwned, afterScreenUpdates: true)
            ctx.cgContext.restoreGState()
            ctx.cgContext.restoreGState()

            if let answer = afterDrawing?() {
                guard let now = answer.cover, !now.nodes.isEmpty else {
                    refusal = answer.refusal
                    unownedColor.setFill()
                    ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
                    return
                }
                cover = now

                let early = (masks: maskRects, blocks: blockRects)
                (maskRects, blockRects) = rectangles(now)
                blockRects += early.blocks.filter { b in !blockRects.contains { $0.contains(b) } }
                let after = maskRects + blockRects
                maskRects += early.masks.filter { m in !after.contains { $0.contains(m) } }
            }
            let all = CGRect(x: 0, y: 0, width: outW, height: outH)
            maskColor.setFill()
            for r in maskRects { ctx.fill(wholePixels(r, scale: scale, in: all)) }

            blockColor.setFill()
            for r in blockRects { ctx.fill(wholePixels(r, scale: scale, in: all)) }
        }
        if let refusal { return .refused(refusal) }

        guard let data = image.jpegData(compressionQuality: CGFloat(quality) / 100) else {
            return .refused("frame_encode_failed")
        }
        let bytes = [UInt8](data)

        if let budget = FrameEncoding.validateBudget(width: outW, height: outH,
                                                     byteSize: bytes.count) {
            return .refused(budget)
        }

        let sniffed = FrameEncoding.sniff(bytes) ?? "unknown"
        let verdict = FrameEncoding.validate(width: outW, height: outH,
                                             declaredByteSize: bytes.count,
                                             actualByteSize: bytes.count,
                                             declaredFormat: FrameBudgets.format,
                                             sniffedFormat: sniffed)
        guard verdict.ok else { return .refused(verdict.code ?? "frame_invalid") }

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        let facts = VisualFrameFacts(
            visualFrameId: frameId,
            contentHash: digest,
            captureReason: captureReason,

            privacyState: FrameBudgets.privacyState,
            scope: FrameBudgets.scope,
            width: outW, height: outH,
            byteSize: bytes.count,
            format: FrameBudgets.format,
            downscale: Double(scale), quality: quality,
            maskedRegions: maskRects.count,
            blockedRegions: blockRects.count)

        #if DEBUG

        __debugAuditSink?(FrameAudit(facts: facts, jpeg: data, nodes: cover.nodes,
                                     canvasWidth: cw, canvasHeight: ch))
        #endif

        encoded?(data)
        return .ok(facts)
    }

    private static func rectangles(_ cover: Cover) -> (masks: [CGRect], blocks: [CGRect]) {
        var masks: [CGRect] = cover.extraMasks.filter { $0.w > 0 && $0.h > 0 }
            .map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        var blocks: [CGRect] = []
        for n in cover.nodes {
            let b = n.bounds
            guard b.width > 0, b.height > 0 else { continue }
            let r = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
            switch n.privacy {
            case .allowed: continue
            case .masked: masks.append(r)

            case .blocked, .neverRecord: blocks.append(r)
            }
        }
        return (masks, blocks)
    }

    static func wholePixels(_ r: CGRect, scale: CGFloat, in all: CGRect) -> CGRect {
        let margin: CGFloat = 0.5
        let x0 = (r.minX * scale - margin).rounded(.down), y0 = (r.minY * scale - margin).rounded(.down)
        let x1 = (r.maxX * scale + margin).rounded(.up), y1 = (r.maxY * scale + margin).rounded(.up)
        let out = CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0)).intersection(all)
        return out.isNull ? .zero : out
    }

    #if DEBUG

    public struct FrameAudit {
        /// Capture metadata, including the content hash of the JPEG data.
        public let facts: VisualFrameFacts

        public let jpeg: Data

        public let nodes: [WireNode]

        public let canvasWidth: Int
        public let canvasHeight: Int
    }

    public static var __debugAuditSink: ((FrameAudit) -> Void)?
    #endif
}
#endif
