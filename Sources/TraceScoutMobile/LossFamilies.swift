import Foundation

public enum LossFamilies {
    public static let all: [String] = [
        "crashes",
        "hangs",
        "hierarchy",
        "interactions",
        "lifecycle",
        "logs",
        "mutations",
        "navigation",
        "network",
        "performance",
        "screenSnapshots",
        "sessionEvents",
        "visualFrames",
    ]

    public static let reservedWithoutProducer = "logs"

    private static let byEventType: [String: String] = [
        "mobile_session_start": "sessionEvents",
        "mobile_screen_snapshot": "screenSnapshots",
        "mobile_view_hierarchy": "hierarchy",
        "mobile_view_mutation": "mutations",
        "mobile_interaction": "interactions",
        "mobile_navigation": "navigation",
        "mobile_lifecycle": "lifecycle",
        "mobile_visual_frame": "visualFrames",
        "mobile_network_request": "network",
        "mobile_performance": "performance",
        "mobile_crash": "crashes",
        "mobile_hang": "hangs",
        "mobile_session_end": "sessionEvents",

        "mobile_custom_event": "logs",
        "mobile_log": "logs",
        "mobile_handled_error": "logs",
    ]

    public static func family(for eventType: String) -> String? {
        byEventType[eventType]
    }

    public static func isCanonical(_ name: String) -> Bool {
        all.contains(name)
    }

    public static var mappedEventTypes: Set<String> {
        Set(byEventType.keys)
    }
}
