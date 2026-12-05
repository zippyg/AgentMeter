import SwiftUI
import UserNotifications

@main
struct AgentMeteriOSApp: App {
    @UIApplicationDelegateAdaptor(AgentMeterAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            AgentMeterDashboardView()
        }
    }
}

final class AgentMeterAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AgentMeterPhonePushRegistration.received(deviceToken)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
