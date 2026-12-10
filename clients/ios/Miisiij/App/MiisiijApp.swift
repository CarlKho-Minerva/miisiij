import SwiftUI
import UIKit
import UserNotifications

@main
struct MiisiijApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// One audio manager for the whole app. The Audio Lab and calls share it, so they never fight
    /// over the audio session.
    @State private var audio: AudioRouteManager
    @State private var router = AppRouter()
    @State private var model: AppModel
    @State private var calls: CallManager
    @Environment(\.scenePhase) private var scenePhase

    init() {
        MiiChrome.applyNavigationBar()
        let audio = AudioRouteManager()
        let model = AppModel()
        _audio = State(initialValue: audio)
        _model = State(initialValue: model)
        // Created at launch so PushKit and CallKit are ready even when iOS starts the app in the
        // background for an incoming call.
        _calls = State(initialValue: CallManager(model: model, audio: audio))
        // The daily message backup. iOS requires the handler before the app finishes launching; the
        // handler opens the engine itself when iOS started the app only for this.
        BackupBackgroundTask.register { await model.runBackgroundBackup() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(audio)
                .environment(router)
                .environment(model)
                .environment(calls)
                .tint(Theme.Ink.primary)
                .toggleStyle(MiiSwitchStyle())
                .onOpenURL { url in handle(url) }
                // Universal links (https://<server>/i/<code>#...) arrive as a browsing activity.
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { handle(url) }
                }
                .task {
                    appDelegate.router = router
                    guard !model.isRunningTests else { return }
                    #if DEBUG
                    // Debug builds only: -MiisiijProfile <name> opens a separate, empty store (its own
                    // folder and key), so onboarding can be shown without touching the real account.
                    if let profile = UserDefaults.standard.string(forKey: "MiisiijProfile") {
                        await model.start(directory: EngineHost.defaultDirectory.appendingPathComponent("profile-\(profile)"),
                                          keyAccount: "storage-key-profile-\(profile)")
                    } else {
                        await model.start()
                    }
                    #else
                    await model.start()
                    #endif
                    #if DEBUG
                    await DebugLaunch.run(model: model, router: router)
                    Task { await DebugScript.runIfRequested(model: model) }
                    await DebugLaunch.callIfRequested(model: model, calls: calls)
                    await DebugSampleCall.showIfRequested(model: model, calls: calls, router: router)
                    #endif
                }
        }
        .onChange(of: scenePhase) { _, phase in
            model.setActive(phase == .active)
        }
    }

    /// The same link can arrive through both handlers; it is acted on once.
    @MainActor private static var lastHandled: (url: String, at: Date)?

    @MainActor
    private func handle(_ url: URL) {
        guard let link = UniversalLink.invitation(from: url) else { return }
        let text = url.absoluteString
        if let last = Self.lastHandled, last.url == text, Date().timeIntervalSince(last.at) < 3 { return }
        Self.lastHandled = (text, Date())
        if model.phase == .ready {
            // Signed in: a family code asks to join the group; an invitation connects to its sender.
            Task { await model.handleSignedIn(.invitation(link)) }
        } else {
            model.pendingInvite = link
        }
    }
}

/// Opens the conversation when a message notification is tapped.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor weak var router: AppRouter?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let conv = response.notification.request.content.userInfo["conv_id"] as? String
        await MainActor.run {
            if let conv { self.router?.openConversation(conv) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // Notifications are only posted in the background; if one lands as the app opens, show it quietly.
        [.list]
    }
}
