import Foundation

public enum FrameProtocolCaps {
    public static let maxDim = 8192
    public static let maxBytes = 8 * 1024 * 1024

    public static let minQuality = 1
    public static let maxQuality = 100
    public static let minDownscale = 0.0
    public static let maxDownscale = 1.0

    public static let captureReasons = [
        "explicit_allow", "unsupported_surface_fallback", "wireframe_insufficient", "manual_api",
    ]
}

public enum FrameBudgets {
    public static let minIntervalMs: Int64 = 10_000
    public static let maxFramesPerSession = 40
    public static let maxFrameBytes = 512 * 1024
    public static let maxDim = 1080
    public static let quality = 60

    public static let privacyState = "masked_before_capture"
    public static let captureReason = "explicit_allow"
    public static let scope = "screen"

    public static let format = "jpeg"
}

public enum FrameGate {
    public struct Decision: Equatable {
        public let capture: Bool
        public let refusal: String?
        public init(capture: Bool, refusal: String?) {
            self.capture = capture; self.refusal = refusal
        }
    }

    public static func decide(captureMode: String?,
                              privacyProcessed: Bool,
                              platformSecure: Bool,
                              captureReason: String?) -> Decision {
        if captureMode != "semantic_with_frames" {
            return Decision(capture: false, refusal: "capture_mode_disallows_frames")
        }

        if platformSecure {
            return Decision(capture: false, refusal: "platform_secure_surface")
        }

        if !privacyProcessed {
            return Decision(capture: false, refusal: "privacy_not_processed")
        }
        guard let r = captureReason, FrameProtocolCaps.captureReasons.contains(r) else {
            return Decision(capture: false, refusal: "capture_reason_invalid")
        }
        return Decision(capture: true, refusal: nil)
    }
}

public enum FrameEncoding {
    public struct Verdict: Equatable {
        public let ok: Bool
        public let code: String?
        public init(ok: Bool, code: String?) { self.ok = ok; self.code = code }
    }

    public static func validate(width: Int, height: Int,
                                declaredByteSize: Int, actualByteSize: Int,
                                declaredFormat: String, sniffedFormat: String) -> Verdict {
        if width < 1 || height < 1
            || width > FrameProtocolCaps.maxDim || height > FrameProtocolCaps.maxDim {
            return Verdict(ok: false, code: "frame_dimensions_invalid")
        }
        if declaredByteSize < 1 || declaredByteSize > FrameProtocolCaps.maxBytes {
            return Verdict(ok: false, code: "frame_byte_size_invalid")
        }
        if declaredByteSize != actualByteSize {
            return Verdict(ok: false, code: "frame_byte_size_mismatch")
        }
        if declaredFormat != sniffedFormat {
            return Verdict(ok: false, code: "frame_format_mismatch")
        }
        return Verdict(ok: true, code: nil)
    }

    public static func validateBudget(width: Int, height: Int, byteSize: Int) -> String? {
        if width < 1 || height < 1
            || width > FrameProtocolCaps.maxDim || height > FrameProtocolCaps.maxDim {
            return "frame_dimensions_invalid"
        }
        if byteSize < 1 { return "frame_byte_size_invalid" }
        if byteSize > FrameBudgets.maxFrameBytes { return "frame_byte_budget" }
        return nil
    }

    public static func sniff(_ bytes: [UInt8]) -> String? {
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return "jpeg" }
        if bytes.count >= 8, Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            return "png"
        }

        if bytes.count >= 12,
           Array(bytes[0..<4]) == [0x52, 0x49, 0x46, 0x46],
           Array(bytes[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        return nil
    }
}

public struct VisualFrameFacts: Equatable {
    public let visualFrameId: String

    public let contentHash: String
    public let captureReason: String
    public let privacyState: String
    public let scope: String
    public let width: Int
    public let height: Int
    public let byteSize: Int
    public let format: String
    public let downscale: Double
    public let quality: Int

    public let maskedRegions: Int
    public let blockedRegions: Int

    public init(visualFrameId: String, contentHash: String, captureReason: String,
                privacyState: String, scope: String, width: Int, height: Int,
                byteSize: Int, format: String, downscale: Double, quality: Int,
                maskedRegions: Int, blockedRegions: Int) {
        self.visualFrameId = visualFrameId
        self.contentHash = contentHash
        self.captureReason = captureReason
        self.privacyState = privacyState
        self.scope = scope
        self.width = width
        self.height = height
        self.byteSize = byteSize
        self.format = format
        self.downscale = downscale
        self.quality = quality
        self.maskedRegions = maskedRegions
        self.blockedRegions = blockedRegions
    }
}
