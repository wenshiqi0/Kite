import Foundation
import UserNotifications

struct SystemNotificationContent: Equatable, Sendable {
    let id: String
    let hostId: String
    let sessionId: String
    let title: String
    let subtitle: String
    let body: String
    let threadId: String
}

struct NotificationDeliveryItem: Equatable, Sendable {
    let id: String
    let hostId: String
    let sessionId: String
    let createdMs: Int64
    let read: Bool
    let alerted: Bool
}

struct NotificationDeliveryPlan: Equatable, Sendable {
    let markReadAndAlerted: [String]
    let markAlertedOnly: [String]
    let deliverIDs: [String]
}

enum NotificationDeliveryPlanner {
    static let maxAlertAgeMs: Int64 = 3_600_000

    /// Coalesces unseen notices to the newest event per unfocused session and suppresses
    /// alerts for the conversation the user is currently focused on.
    static func plan(
        items: [NotificationDeliveryItem],
        nowMs: Int64,
        notificationsEnabled: Bool,
        isFocusedOnSession: (String, String) -> Bool
    ) -> NotificationDeliveryPlan {
        var latestBySession: [String: String] = [:]
        for item in items {
            let key = "\(item.hostId)/\(item.sessionId)"
            if latestBySession[key] == nil {
                latestBySession[key] = item.id
            }
        }

        var markReadAndAlerted: [String] = []
        var markAlertedOnly: [String] = []
        var deliverIDs: [String] = []

        for item in items {
            let focused = isFocusedOnSession(item.hostId, item.sessionId)
            if focused {
                if !item.read || !item.alerted {
                    markReadAndAlerted.append(item.id)
                }
                continue
            }
            guard !item.alerted else { continue }
            let key = "\(item.hostId)/\(item.sessionId)"
            let isLatestForSession = latestBySession[key] == item.id
            let isStale = item.createdMs <= 0 || (nowMs - item.createdMs) > maxAlertAgeMs
            if item.read || !isLatestForSession || isStale {
                markAlertedOnly.append(item.id)
            } else if notificationsEnabled {
                deliverIDs.append(item.id)
            }
        }

        return NotificationDeliveryPlan(
            markReadAndAlerted: markReadAndAlerted,
            markAlertedOnly: markAlertedOnly,
            deliverIDs: deliverIDs
        )
    }
}

@MainActor
protocol SystemNotificationDelivering: AnyObject {
    var onOpenTarget: (@MainActor (String, String, String?) -> Void)? { get set }
    var shouldSuppressPresentation: (@MainActor (String, String) -> Bool)? { get set }
    func requestAuthorizationIfNeeded()
    func deliver(_ content: SystemNotificationContent) async -> Bool
    func removeDelivered(ids: [String])
    func removeAllDelivered()
}

@MainActor
final class MacSystemNotificationCenter: NSObject, SystemNotificationDelivering, UNUserNotificationCenterDelegate {
    private static let hostIdKey = "host_id"
    private static let sessionIdKey = "session_id"
    private static let noticeIdKey = "notice_id"

    var onOpenTarget: (@MainActor (String, String, String?) -> Void)?
    var shouldSuppressPresentation: (@MainActor (String, String) -> Bool)?
    private var authorizationRequested = false
    private var deliveredIDs: Set<String> = []

    static var isAvailable: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            && Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier != nil
    }

    override init() {
        super.init()
        if Self.isAvailable {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    func requestAuthorizationIfNeeded() {
        guard Self.isAvailable, !authorizationRequested else { return }
        authorizationRequested = true
        let center = UNUserNotificationCenter.current()
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    func deliver(_ content: SystemNotificationContent) async -> Bool {
        guard Self.isAvailable, !deliveredIDs.contains(content.id) else { return false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional:
            break
        case .notDetermined:
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            authorizationRequested = true
            guard granted else { return false }
        case .denied:
            return false
        @unknown default:
            return false
        }

        let mutable = UNMutableNotificationContent()
        mutable.title = content.title
        if !content.subtitle.isEmpty {
            mutable.subtitle = content.subtitle
        }
        mutable.body = content.body
        mutable.sound = .default
        mutable.threadIdentifier = content.threadId
        mutable.userInfo = [
            Self.hostIdKey: content.hostId,
            Self.sessionIdKey: content.sessionId,
            Self.noticeIdKey: content.id
        ]

        let request = UNNotificationRequest(identifier: content.id, content: mutable, trigger: nil)
        do {
            try await center.add(request)
            deliveredIDs.insert(content.id)
            if deliveredIDs.count > 400 {
                deliveredIDs = Set(deliveredIDs.suffix(200))
            }
            return true
        } catch {
            return false
        }
    }

    func removeDelivered(ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids { deliveredIDs.remove(id) }
        guard Self.isAvailable else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    func removeAllDelivered() {
        deliveredIDs.removeAll()
        guard Self.isAvailable else { return }
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        let hostId = userInfo[Self.hostIdKey] as? String
        let sessionId = userInfo[Self.sessionIdKey] as? String
        let suppressed = await MainActor.run { () -> Bool in
            guard let hostId, let sessionId else { return false }
            return self.shouldSuppressPresentation?(hostId, sessionId) ?? false
        }
        return suppressed ? [] : [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let userInfo = response.notification.request.content.userInfo
        guard let hostId = userInfo[Self.hostIdKey] as? String, !hostId.isEmpty,
              let sessionId = userInfo[Self.sessionIdKey] as? String, !sessionId.isEmpty else { return }
        let noticeId = userInfo[Self.noticeIdKey] as? String
        await MainActor.run {
            self.onOpenTarget?(hostId, sessionId, noticeId)
        }
    }
}
