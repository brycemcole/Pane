import Foundation

nonisolated enum PaneDefaults {
    static var store: UserDefaults {
        guard let id = ProfileStorage.activeID else { return .standard }
        return UserDefaults(suiteName: "com.bryce.pane.profile.\(id.uuidString)")!
    }

    enum Key {
        static let throttledHosts = "throttledHosts"
        static let desktopHosts = "desktopHosts"
        static let pageZoom = "pageZoom"
        static let fileSharing = "fileSharing"
        static let downloadSharingOwner = "pane.sharedDownloadsOwner"
        static let sheet = "PaneSheet"
        static let type = "PaneType"
        static let javaScriptDisabledHosts = "javaScriptDisabledHosts"
        static let readerModeHosts = "readerModeHosts"
        static let netShieldDisabledHosts = "netShieldDisabledHosts"
        static let popupsAllowedHosts = "popupsAllowedHosts"
        static let agentURL = "agentURL"
        static let agentRemoteURL = "agentRemoteURL"
    }
}
