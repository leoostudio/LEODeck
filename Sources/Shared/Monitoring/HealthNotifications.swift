import Combine
import Foundation
import UserNotifications

/// The monitor owns delivery policy and prepares privacy-filtered alert content.
/// Request system permission only after an explicit action in Settings.
@MainActor
final class HealthNotifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var authorization: UNAuthorizationStatus?
    @Published private(set) var requesting = false
    @Published private(set) var issue: String?
    @Published private(set) var testSent = false
    var openAlerts: ((String) -> Void)?
    private var center: UNUserNotificationCenter?

    func install() {
        // UNUserNotificationCenter.current() requires an app bundle, including in tests.
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        self.center = center
    }

    func refreshAuthorization() async {
        guard let center else { return }
        let status = await center.notificationSettings().authorizationStatus
        if authorization != status {
            authorization = status
            issue = nil
        }
    }

    func authorize() async -> Bool {
        guard !requesting else { return false }
        guard let center else {
            issue = studioText("当前无法使用系统通知。")
            return false
        }
        requesting = true
        defer { requesting = false }
        testSent = false
        issue = nil
        await refreshAuthorization()
        if authorization == .notDetermined {
            do {
                _ = try await center.requestAuthorization(options: [.alert])
                await refreshAuthorization()
            } catch {
                issue = error.localizedDescription
                return false
            }
        }
        return authorization == .authorized || authorization == .provisional
    }

    func send(title: String, body: String, identifier: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request) { [weak self] error in
            Task { @MainActor in
                self?.issue = error?.localizedDescription
                if identifier == Self.testID { self?.testSent = error == nil }
            }
        }
    }

    private static let testID = "LEODeck.health.test"

    func sendTest(hideDetails: Bool) async {
        guard await authorize() else { return }
        send(title: studioText("测试通知"), body: hideDetails ? studioText("打开告警中心查看详情。")
            : studioText("示例环境 · payment-api 持续崩溃"), identifier: Self.testID)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                             withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                             withCompletionHandler completionHandler: @escaping () -> Void) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { completionHandler(); return }
        let identifier = response.notification.request.identifier
        Task { @MainActor [weak self] in
            self?.openAlerts?(identifier)
            completionHandler()
        }
    }
}
