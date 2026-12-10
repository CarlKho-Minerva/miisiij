import Foundation
import UserNotifications

/// Local notifications for messages that arrive while Miisiij runs in the background. Built on this
/// phone after decryption and shown by iOS locally: nothing here is sent to Apple. With previews off
/// the notification says only "New message".
@MainActor
final class MessageNotifier {
    static let previewsKey = "notifications.previews"

    var showPreviews: Bool {
        get { UserDefaults.standard.object(forKey: Self.previewsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.previewsKey) }
    }

    func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func notifyIfInBackground(message: MessageView, conversation: ConversationView?, appActive: Bool, myUserID: String?) {
        guard !appActive, !message.mine, !message.isSystem, !message.deleted else { return }
        let content = Self.content(for: message, conversation: conversation, previews: showPreviews, myUserID: myUserID)
        let request = UNNotificationRequest(identifier: "msg-\(message.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Pure, so it is unit-tested: what the notification says.
    nonisolated static func content(for message: MessageView, conversation: ConversationView?, previews: Bool,
                                    myUserID: String?) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.threadIdentifier = message.convID
        content.userInfo = ["conv_id": message.convID]
        content.sound = .default
        if previews {
            if let conversation, conversation.isGroup {
                content.title = conversation.title
                content.body = "\(message.senderName): " + MessagePreview.line(for: message, myUserID: myUserID)
            } else {
                content.title = message.senderName.isEmpty ? "Miisiij" : message.senderName
                content.body = MessagePreview.line(for: message, myUserID: myUserID)
            }
        } else {
            content.title = "Miisiij"
            content.body = "New message"
        }
        return content
    }

    func clear(conversationID: String) {
        Task {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            let ids = delivered.filter { $0.request.content.threadIdentifier == conversationID }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    func clearAll() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
}
