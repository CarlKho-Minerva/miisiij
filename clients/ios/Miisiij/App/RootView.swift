import SwiftUI

/// Chooses between starting up, onboarding, the app itself, and the two full-screen states the
/// engine can put the app in (signed out, storage failed).
struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            switch model.phase {
            case .starting:
                LaunchView()
            case .onboarding:
                OnboardingView()
            case .ready:
                #if DEBUG
                // Debug only, for screenshots: -MiisiijShowOnboarding YES shows the first screens
                // without signing out, so a seeded simulator keeps its account.
                if UserDefaults.standard.bool(forKey: "MiisiijShowOnboarding") {
                    OnboardingView()
                } else {
                    MainView()
                }
                #else
                MainView()
                #endif
            case .signedOut:
                SignedOutView()
            case .storageFailed(let message):
                StorageFailedView(message: message)
            }
        }
        .animation(.default, value: model.phase)
    }
}

/// The signed-in app: conversations at the root, everything else pushed on one stack, and the
/// call screen over it while a call runs.
struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @Environment(CallManager.self) private var calls
    @Environment(AudioRouteManager.self) private var audio
    @State private var overlay = CallOverlayController()

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router.path) {
            ConversationsView()
                .navigationDestination(for: AppDestination.self) { destination in
                    router.view(for: destination)
                }
        }
        // The call screen and the floating tile live in a window above everything (Calls/CallOverlay).
        .background(WindowSceneReader { scene, window in
            overlay.install(in: scene, mainWindow: window, root: AnyView(
                CallLayer(controller: overlay)
                    .environment(audio)
                    .environment(router)
                    .environment(model)
                    .environment(calls)
                    .tint(Theme.Ink.primary)
                    .toggleStyle(MiiSwitchStyle())))
        })
        .onDisappear { overlay.remove() }
        // This iPhone's own account takes its colour first.
        .onAppear { if let me = model.account?.userID { _ = AvatarColours.shared.index(for: me) } }
        // A group that arrived after a family code, or a conversation a scanned code started.
        .onChange(of: model.openConversationRequest, initial: true) { _, id in
            guard let id else { return }
            model.openConversationRequest = nil
            router.openConversation(id)
        }
    }
}

private struct LaunchView: View {
    var body: some View {
        VStack(spacing: 16) {
            AppMark(height: 72)
            Wordmark(size: 40)
            ProgressView()
                .tint(Theme.Ink.secondary)
                .accessibilityLabel("Opening Miisiij")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .miiPage()
    }
}

/// The engine stopped because the local store failed. Nothing works until the app restarts.
struct StorageFailedView: View {
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(Theme.Signal.bad)
                .accessibilityHidden(true)
            Text("Miisiij cannot read its data")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
            Text("The messages on this phone are stored in an encrypted file, and that file could not be opened or written. Close Miisiij completely and open it again. If this keeps happening, restart the iPhone.")
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(message)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .miiPage()
    }
}

/// This device was revoked from another device, or the account was deleted.
struct SignedOutView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Image(systemName: "iphone.slash")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(Theme.Ink.secondary)
                .accessibilityHidden(true)
            Text("This iPhone was signed out")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
            Text("It was removed from your account on another device, or the account was deleted. The messages that were on this iPhone have been erased from it. To use Miisiij here again, link it from a device that is still signed in, or start with a new invitation.")
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Continue") { model.startOver() }
                .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                .padding(.top, 8)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .miiPage()
    }
}
