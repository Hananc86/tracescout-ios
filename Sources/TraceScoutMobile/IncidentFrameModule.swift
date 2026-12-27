import Foundation

enum IncidentFrameModule {
    private static let urlScheme = "file:"

    static func isPathBearing(_ module: String?) -> Bool {
        guard let m = module, !m.isEmpty else { return false }
        if m.contains("/") || m.contains("\\") { return true }
        return m.lowercased().hasPrefix(urlScheme)
    }
}
