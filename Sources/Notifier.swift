import Foundation
import UserNotifications

/// macOS notifications for job events: auto-stopped idle GPUs and the user's
/// own jobs finishing. A menu-bar (agent) app has no dock bounce and usually
/// no open window, so this is the only way to reach the user when the
/// popover is closed.
@MainActor
enum Notifier {
    /// Presents banners even while our own popover is frontmost — the default
    /// suppresses notifications for the active app, and the popover counts.
    private final class AlwaysPresent: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            shouldPresent notification: UNNotification) -> Bool { true }
    }

    private static let delegate = AlwaysPresent()
    private static var askedOnce = false

    static func installDelegate() {
        UNUserNotificationCenter.current().delegate = delegate
    }

    /// Asks for permission the first time anything that posts notifications
    /// is enabled. Later calls are no-ops, so events can call it freely.
    static func ensureAuthorization() {
        guard !askedOnce else { return }
        askedOnce = true
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            mlog("notifications: authorized=\(granted) error=\(error.map(String.init(describing:)) ?? "none")")
        }
    }

    /// Fire-and-forget. Repeat identifiers replace the previous banner instead
    /// of stacking up duplicates.
    static func post(identifier: String, title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }
}
