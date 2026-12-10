import SwiftUI
import UIKit

/// Starting without an invitation (open sign-up): a username, a name, the account, then the family
/// group and its code. Shown only when the server said `open_signup: true`: the default server from
/// the first screen, or a server the person runs and typed in.
struct NewFamilyOnboardingView: View {
    /// The server the account is made on.
    var server: String = DefaultServer.server
    /// Goes back to the first screen's invitation path, for when the server turns the person away.
    let useInvitation: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router

    private enum Stage: Equatable {
        case username
        case displayName
        case familyName
    }

    @State private var stage: Stage = .username
    @State private var username = ""
    @State private var displayName = ""
    @State private var familyName = ""
    @State private var busy = false
    @State private var error: String?
    /// The server refused to take a new family; the way back to an invitation is offered.
    @State private var refused = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                StepProgress(step: stepNumber, of: 3)
                    .padding(.bottom, 4)
                switch stage {
                case .username: usernameStep
                case .displayName: displayNameStep
                case .familyName: familyNameStep
                }
                FormError(message: error)
                if refused {
                    Button("Use an invitation instead") { useInvitation() }
                        .buttonStyle(PillButtonStyle(kind: .secondary, fillsWidth: true))
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .miiPage()
        .navigationTitle("New family")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if stage == .displayName {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back") { error = nil; refused = false; stage = .username }
                        .disabled(busy)
                }
            }
        }
        // On the username step the system back button returns to the first screen. Once the
        // account exists there is no way back, only on.
        .navigationBarBackButtonHidden(stage != .username || busy)
        .animation(.spring(response: 0.22, dampingFraction: 0.9), value: stage)
    }

    private var stepNumber: Int {
        switch stage {
        case .username: return 1
        case .displayName: return 2
        case .familyName: return 3
        }
    }

    // MARK: Stages

    private var usernameStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "at")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Theme.Ink.primary)
                    .frame(width: 56, height: 56)
                    .miiSurface(.outlined, in: Circle())
                    .accessibilityHidden(true)
                Spacer()
            }
            Text("Choose a username")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
            Explainer("People find you by this name. Use lowercase letters, numbers, dots or underscores.")
            if server != DefaultServer.server {
                Explainer("Your account will be on \(URL(string: server)?.host ?? server).")
            }
            field("Username", text: $username, content: .username)
            continueButton("Continue") {
                error = nil
                refused = false
                stage = .displayName
            }
            .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var displayNameStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Avatar(seed: username.lowercased(), name: displayName, size: 96)
                .frame(maxWidth: .infinity)
                .animation(.easeOut(duration: 0.15), value: AvatarPalette.monogram(displayName))
                .padding(.bottom, 4)
            Text("What should people call you?")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
            Explainer("This is the name people see in conversations and calls. You can change it later in Settings.")
            field("Your name", text: $displayName, content: .name, capitalization: .words)
            continueButton("Create my account") { await register() }
                .disabled(displayName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var familyNameStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "house.fill")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Theme.Ink.primary)
                    .frame(width: 56, height: 56)
                    .miiSurface(.outlined, in: Circle())
                    .accessibilityHidden(true)
                Spacer()
            }
            Text("What is your family called?")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Explainer("Your account is ready. The family group starts with only you in it. Next you see its code, and each person who scans it joins.")
            field("Family name", text: $familyName, capitalization: .words)
            continueButton("Start the family") { await startFamily() }
                .disabled(familyName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Not now") { Task { await skipFamily() } }
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(busy)
        }
    }

    // MARK: Pieces

    private func field(_ prompt: String, text: Binding<String>, content: UITextContentType? = nil,
                       capitalization: TextInputAutocapitalization = .never) -> some View {
        TextField(prompt, text: text)
            .font(Theme.Font.body)
            .textContentType(content)
            .textInputAutocapitalization(capitalization)
            .autocorrectionDisabled()
            .focused($focused)
            .submitLabel(.continue)
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
            .miiCardBackground()
            .disabled(busy)
    }

    private func continueButton(_ title: String, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(Theme.Ink.onSolid) }
                Text(busy ? "Please wait" : title)
            }
        }
        .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
        .disabled(busy)
    }

    // MARK: Actions

    private func register() async {
        guard let host = model.host else { error = "Miisiij is still starting. Try again in a moment."; return }
        let server: String
        switch ServerAddress.normalize(self.server, allowInsecure: ServerAddress.allowsInsecure) {
        case .failure(let failure): error = failure.sentence; return
        case .success(let value): server = value
        }
        error = nil
        refused = false
        busy = true
        defer { busy = false }
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            // No invitation: the server's open sign-up decides.
            try await host.run("account.register", ["server": server, "invite": "", "username": cleanUsername,
                                                    "display_name": cleanName, "device_name": ThisDevice.name])
        } catch let failure as EngineError where failure.code == "username_taken" || failure.code == "bad_input" {
            error = failure.sentence
            stage = .username
            return
        } catch let failure as EngineError where SignupDoor.isRefusal(failure.code) {
            // The engine's own sentence, shown as it is, and the invitation path offered.
            error = failure.sentence
            refused = true
            return
        } catch {
            self.error = error.plainSentence
            return
        }
        familyName = FamilyWording.suggestedFamilyName(displayName: cleanName)
        stage = .familyName
    }

    /// The same path as "Start a family group" in the app: a group with only this person, then its code.
    private func startFamily() async {
        let title = familyName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !busy else { return }
        error = nil
        busy = true
        let created: String?
        let failure: String?
        do {
            created = try await model.createGroup(title: title, userIDs: [])
            failure = nil
        } catch {
            created = nil
            failure = error.plainSentence
        }
        // The account exists either way, so the person lands in the app.
        await model.finishOnboarding()
        busy = false
        if let created {
            router.openNewGroupCode(created)
        } else if let failure {
            model.notice = "Your account is ready, but the family group could not be started: \(failure) You can start it from the Family tab."
        }
    }

    private func skipFamily() async {
        busy = true
        await model.finishOnboarding()
        busy = false
    }
}
