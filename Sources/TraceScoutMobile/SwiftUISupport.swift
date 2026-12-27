#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import UIKit

public enum TraceScoutSwiftUIPrivacy: Equatable {
    case block

    /// Withhold this element and any structure below the marker.
    case neverRecord

    var tag: String {
        switch self {
        case .block: return ViewWalk.Tag.block
        case .neverRecord: return ViewWalk.Tag.neverRecord
        }
    }
}

@available(iOS 13.0, tvOS 13.0, *)
struct TraceScoutPrivacyMarker: UIViewRepresentable {
    let privacy: TraceScoutSwiftUIPrivacy

    func makeUIView(context: Context) -> TraceScoutPrivacyMarkerView {
        TraceScoutPrivacyMarkerView(tag: privacy.tag)
    }

    func updateUIView(_ uiView: TraceScoutPrivacyMarkerView, context: Context) {
        uiView.apply(tag: privacy.tag)
    }
}

@available(iOS 13.0, tvOS 13.0, *)
public extension View {
    func traceScoutPrivacy(_ privacy: TraceScoutSwiftUIPrivacy) -> some View {
        overlay(TraceScoutPrivacyMarker(privacy: privacy).allowsHitTesting(false))
    }

    func traceScoutScreen(_ screen: MobileEvent.ScreenIdentity,
                          transition: MobileEvent.NavTransition = .push,
                          from fromScreenId: String? = nil) -> some View {
        onAppear {
            TraceScout.navigate(transition, to: screen, from: fromScreenId)
        }
    }
}
#endif
