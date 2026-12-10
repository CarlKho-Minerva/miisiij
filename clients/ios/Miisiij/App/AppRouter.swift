import Observation
import SwiftUI

/// Every screen the app can push onto the main navigation stack.
enum AppDestination: Hashable {
    case conversation(String)
    case conversationInfo(String)
    case groupCode(String)
    /// A group's code right after it was started, with Done to go on to its chat.
    case newGroupCode(String)
    case settings
    case profile
    case audioVideo
    case audioLab
    case audioLabDetails
    case notificationSettings
    case privacy
    case verifyPeople
    case serverVisibility
    case safetyNumber(userID: String)
    case recoveryKit
    case messageBackup
    case blockedPeople
    case linkedDevices
    case diagnostics
    case callReport(UUID)
    case assistants
    case about
}

@MainActor
@Observable
final class AppRouter {
    var path = NavigationPath()

    func open(_ destination: AppDestination) {
        path.append(destination)
    }

    func popToRoot() {
        path = NavigationPath()
    }

    /// Opens a conversation from anywhere (a notification, a new chat), replacing the stack.
    func openConversation(_ id: String) {
        path = NavigationPath()
        path.append(AppDestination.conversation(id))
    }

    /// A group that was just started: its chat, with its family code on top.
    func openNewGroupCode(_ id: String) {
        path = NavigationPath()
        path.append(AppDestination.conversation(id))
        path.append(AppDestination.newGroupCode(id))
    }

    @ViewBuilder
    func view(for destination: AppDestination) -> some View {
        switch destination {
        case .conversation(let id): ChatView(conversationID: id)
        case .conversationInfo(let id): ConversationInfoView(conversationID: id)
        case .groupCode(let id): GroupCodeView(conversationID: id)
        case .newGroupCode(let id): GroupCodeView(conversationID: id, showsDone: true)
        case .settings: SettingsView()
        case .profile: ProfileSettingsView()
        case .audioVideo: AudioVideoSettingsView()
        case .audioLab: AudioLabView()
        case .audioLabDetails: AudioLabDetailsView()
        case .notificationSettings: NotificationSettingsView()
        case .privacy: PrivacySettingsView()
        case .verifyPeople: VerifyPeopleView()
        case .serverVisibility: ServerVisibilityView()
        case .safetyNumber(let userID): SafetyNumberView(userID: userID)
        case .recoveryKit: RecoveryKitView()
        case .messageBackup: MessageBackupView()
        case .blockedPeople: BlockedPeopleView()
        case .linkedDevices: LinkedDevicesView()
        case .diagnostics: DiagnosticsListView()
        case .callReport(let id): CallReportView(recordID: id)
        case .assistants: AssistantsSettingsView()
        case .about: AboutView()
        }
    }
}
