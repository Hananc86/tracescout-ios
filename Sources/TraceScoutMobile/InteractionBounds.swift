import Foundation

public enum InteractionBounds {
    public static let reasons = ["coordinate_invalid", "viewport_unknown",
                                 outOfBounds]

    public static let outOfBounds = "coordinate_out_of_bounds"

    public struct Viewport: Equatable {
        public let width: Double
        public let height: Double
        public init(width: Double, height: Double) {
            self.width = width; self.height = height
        }
    }

    public struct Validity: Equatable {
        public let valid: Bool
        public let reason: String?
    }

    private static let ok = Validity(valid: true, reason: nil)
    private static func no(_ r: String) -> Validity { Validity(valid: false, reason: r) }

    public static func validate(x: Double?, y: Double?, viewport: Viewport?) -> Validity {
        guard let x, let y, x.isFinite, y.isFinite else { return no("coordinate_invalid") }
        guard let viewport else { return no("viewport_unknown") }
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0 else { return no("viewport_unknown") }

        guard x >= 0, y >= 0, x <= viewport.width, y <= viewport.height else {
            return no(outOfBounds)
        }
        return ok
    }
}
