import Foundation

public enum Treatment: String, Codable, CaseIterable {
    case allowed
    case masked
    case blocked
    case neverRecord = "never_record"

    public static func fromWire(_ s: String?) -> Treatment? {
        allCases.first { $0.rawValue == s }
    }
}

public enum PrivacyLevel: String, Codable {
    case unknown
    case relaxed
    case strict

    private var rank: Int {
        switch self { case .unknown: return 0; case .relaxed: return 1; case .strict: return 2 }
    }

    public static func worst(_ levels: [PrivacyLevel]) -> PrivacyLevel {
        levels.min(by: { $0.rank < $1.rank }) ?? .strict
    }
}

public struct Bounds: Equatable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }
}

public struct PolicyNode {
    public var nodeId: Int
    public var type: String
    public var platformSecure: Bool
    public var neverRecord: Bool
    public var block: Bool
    public var allow: Bool
    public var text: String?
    public var bounds: Bounds?

    public var blockedReason: String?

    public init(nodeId: Int, type: String, platformSecure: Bool = false,
                neverRecord: Bool = false, block: Bool = false, allow: Bool = false,
                text: String? = nil, bounds: Bounds? = nil, blockedReason: String? = nil) {
        self.nodeId = nodeId
        self.type = type
        self.platformSecure = platformSecure
        self.neverRecord = neverRecord
        self.block = block
        self.allow = allow
        self.text = text
        self.bounds = bounds
        self.blockedReason = blockedReason
    }
}

public struct InheritedPolicy {
    public var neverRecord: Bool
    public var block: Bool
    public var allow: Bool

    public init(neverRecord: Bool = false, block: Bool = false, allow: Bool = false) {
        self.neverRecord = neverRecord; self.block = block; self.allow = allow
    }
}

public struct PolicyContext {
    public var inherited: InheritedPolicy
    public var classDefaults: [String: Treatment]

    public init(inherited: InheritedPolicy = InheritedPolicy(),
                classDefaults: [String: Treatment] = [:]) {
        self.inherited = inherited; self.classDefaults = classDefaults
    }
}

public enum PrivacyPolicy {
    public static func resolve(_ node: PolicyNode,
                              _ ctx: PolicyContext = PolicyContext()) -> Treatment {
        if node.platformSecure { return .neverRecord }
        if node.neverRecord || ctx.inherited.neverRecord { return .neverRecord }
        if node.block || ctx.inherited.block { return .blocked }
        if node.allow { return .allowed }
        if let d = ctx.classDefaults[node.type] { return d }
        return .masked
    }

    public static func resolveFailingPrivate(
        _ body: () throws -> Treatment
    ) -> Treatment {
        do { return try body() } catch { return .blocked }
    }
}

public struct EmittedNode: Equatable {
    public var nodeId: Int

    public var parentId: Int?
    public var type: String
    public var bounds: Bounds?
    public var privacy: Treatment
    public var text: String?
    public var textMasked: Bool?
    public var textLength: Int?
    public var blockedReason: String?
}

public enum MaskEngine {
    public static func emit(_ node: PolicyNode, _ treatment: Treatment,
                            parentId: Int? = nil) -> EmittedNode {
        var out = EmittedNode(nodeId: node.nodeId, parentId: parentId, type: node.type,
                              bounds: node.bounds, privacy: treatment, text: nil,
                              textMasked: nil, textLength: nil, blockedReason: nil)
        switch treatment {
        case .allowed:
            out.text = node.text
        case .masked:
            out.textMasked = true

            out.textLength = node.text?.count ?? 0
        case .blocked:

            out.blockedReason = node.blockedReason ?? "app_blocked"
        case .neverRecord:
            out.blockedReason = node.blockedReason ?? "platform_secure"
        }
        return out
    }
}
