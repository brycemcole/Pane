import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Bound Foundation's shared URLCache so images and API responses don't grow RAM unbounded.
        URLCache.shared = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 64 * 1024 * 1024)
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        BackgroundDownloader.shared.eventsCompletion = completionHandler
        _ = BackgroundDownloader.shared.session
    }
}

@main
struct PaneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var profiles = ProfileManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if profiles.locked || (profiles.current.locked && scenePhase != .active) {
                    ProfileLockView()
                } else {
                    BrowserView()
                        .id(profiles.current.id)
                        .environment(profiles.browser)
                        .defaultAppStorage(PaneDefaults.store)
                }
            }
            .environment(profiles)
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                profiles.openSharedLinks()
                await profiles.cloud.whileActive(profiles)
            }
            .task(id: profiles.widgetFavorites) { await profiles.updateWidget(profiles.widgetFavorites) }
            .onChange(of: scenePhase) { _, phase in
                if !profiles.locked {
                    profiles.browser.scenePhaseChanged(phase)
                }
                if phase == .background { profiles.lock() }
            }
            .onOpenURL { url in
                profiles.handleIncoming(url)
            }
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                if let url = activity.webpageURL {
                    profiles.handleIncoming(url)
                }
            }
            .onChange(of: profiles.locked) { _, isLocked in
                if !isLocked {
                    profiles.browser.activateIfNeeded()
                    profiles.browser.scenePhaseChanged(.active)
                    profiles.drainPendingURL()
                }
            }
            .onChange(of: profiles.browser.isLocked) { _, isLocked in
                if !isLocked { profiles.drainPendingURL() }
            }
        }
    }
}
