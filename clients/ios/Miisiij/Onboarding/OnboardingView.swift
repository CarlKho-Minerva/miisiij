import SwiftUI
import UIKit

/// The first screen without an account: three ways in, a fourth (start a new family) when the
/// default server lets people start without an invitation, and a quiet last row for people who run
/// their own server.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model

    private enum Way: Hashable {
        case newFamily
        case invitation
        case linkDevice
        case recovery
        case ownServer
        /// Start a new family on a server the person typed (it said its door is open).
        case newFamilyOn(String)
    }

    @State private var path: [Way] = []
    @State private var scanning = false
    @State private var onboardingHeight: CGFloat = 0
    /// Asked of the default server each time this screen shows; the screen never waits for it.
    @State private var door: SignupDoor = .unknown

    /// A plain row that reads as a link: the words, a chevron, 52 high.
    private func textLink(_ title: String, quiet: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .miiType(.button)
                    .foregroundStyle(quiet ? Theme.Ink.secondary : Theme.Ink.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Ink.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    AppMark(height: 40)
                        .padding(.top, 28)
                    Wordmark(size: 40)
                        .padding(.top, 36)
                    Text("Private messages and calls that work, for the people you choose.")
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                    Text(door.firstScreenSentence)
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                    Spacer(minLength: 40)
                    if door.offersNewFamily {
                        Button {
                            path = [.newFamily]
                        } label: {
                            Label("Start a new family", systemImage: "house.fill")
                        }
                        .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                        .transition(.opacity)
                        Button {
                            scanning = true
                        } label: {
                            Label("Scan a code", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(PillButtonStyle(kind: .secondary, fillsWidth: true))
                        .padding(.top, 12)
                    } else {
                        Button {
                            scanning = true
                        } label: {
                            Label("Scan a code", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        textLink("Paste an invitation link") { path = [.invitation] }
                        Hairline()
                        textLink("I already use Miisiij on another device") { path = [.linkDevice] }
                        Hairline()
                        textLink("I have a recovery kit") { path = [.recovery] }
                        Hairline()
                        textLink("I run my own server", quiet: true) { path = [.ownServer] }
                    }
                    .padding(.top, 12)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: 520, minHeight: onboardingHeight, alignment: .topLeading)
                .frame(maxWidth: .infinity)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onboardingHeight = $0 }
            .miiPage()
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Way.self) { way in
                switch way {
                case .newFamily: NewFamilyOnboardingView(useInvitation: { path = [.invitation] })
                case .invitation: InvitationOnboardingView()
                case .linkDevice: LinkDeviceOnboardingView()
                case .recovery: RecoveryOnboardingView()
                case .ownServer:
                    OwnServerOnboardingView(startFamily: { server in path = [.ownServer, .newFamilyOn(server)] },
                                            useInvitation: { path = [.invitation] })
                case .newFamilyOn(let server):
                    NewFamilyOnboardingView(server: server, useInvitation: { path = [.invitation] })
                }
            }
        }
        .onAppear { openPendingInvite() }
        .onChange(of: model.pendingInvite) { openPendingInvite() }
        // Ask when the screen appears and again whenever the person comes back to it.
        .task(id: path.isEmpty) { if path.isEmpty { await askDoor() } }
        .sheet(isPresented: $scanning) {
            ScanCodeSheet { code in
                switch ScanAction.decide(code, signedIn: false) {
                case .onboard(let link):
                    model.pendingInvite = link
                    return nil
                case .explain(let sentence):
                    return sentence
                default:
                    return "That code cannot be used on this screen."
                }
            }
        }
    }

    /// Whether the default server takes new families. Unreachable or no answer: the old screen.
    private func askDoor() async {
        guard let host = model.host,
              case .success(let server) = ServerAddress.normalize(DefaultServer.server,
                                                                  allowInsecure: ServerAddress.allowsInsecure) else { return }
        let answer: Result<ServerInfo, Error>
        do {
            answer = .success(try await host.call("server.info", ["server": server], as: ServerInfo.self))
        } catch {
            answer = .failure(error)
        }
        let next = SignupDoor.from(answer)
        guard next != door else { return }
        withAnimation(.easeOut(duration: 0.2)) { door = next }
    }

    private func openPendingInvite() {
        if model.pendingInvite != nil, path.last != .invitation {
            path = [.invitation]
        }
    }
}

// MARK: - Invitation

private struct InvitationOnboardingView: View {
    @Environment(AppModel.self) private var model

    private enum Stage: Equatable {
        case entry
        case invited(InviteInfo)
        case username
        case displayName
    }

    @State private var stage: Stage = .entry
    @State private var linkText = ""
    @State private var useCode = false
    @State private var codeText = ""
    @State private var serverText = ""
    @State private var showAdvanced = false
    @State private var scanning = false
    @State private var server = ""
    @State private var code = ""
    @State private var inviterFromLink: String?
    @State private var groupTokenFromLink: String?
    @State private var inviterName: String?
    @State private var username = ""
    @State private var displayName = ""
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                StepProgress(step: stepNumber, of: 3)
                    .padding(.bottom, 4)
                switch stage {
                case .entry: entry
                case .invited(let info): invited(info)
                case .username: usernameStep
                case .displayName: displayNameStep
                }
                FormError(message: error)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .miiPage()
        .navigationTitle("Invitation")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if stage != .entry {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back") { goBack() }
                        .disabled(busy)
                }
            }
        }
        .navigationBarBackButtonHidden(stage != .entry)
        .animation(.spring(response: 0.22, dampingFraction: 0.9), value: stage)
        .task { await usePendingInvite() }
        .onChange(of: model.pendingInvite) { Task { await usePendingInvite() } }
        .sheet(isPresented: $scanning) {
            ScanCodeSheet { scanned in
                switch ScanAction.decide(scanned, signedIn: false) {
                case .onboard(let link):
                    model.pendingInvite = link
                    return nil
                case .explain(let sentence):
                    return sentence
                default:
                    return "That code cannot be used on this screen."
                }
            }
        }
    }

    private var stepNumber: Int {
        switch stage {
        case .entry, .invited: return 1
        case .username: return 2
        case .displayName: return 3
        }
    }

    // MARK: Stages

    private var entry: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Open the invitation")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
            Button {
                scanning = true
            } label: {
                Label("Scan a code", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(PillButtonStyle(kind: .secondary, fillsWidth: true))
            .disabled(busy)
            if useCode {
                Explainer("Type the invitation code you were given.")
                field("Invitation code", text: $codeText, content: .oneTimeCode)
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: 8) {
                        Explainer("Only if the person who invited you runs their own Miisiij server. Leave this empty to use \(DefaultServer.host).")
                        field("Server address", text: $serverText, content: .URL, keyboard: .URL)
                    }
                    .padding(.top, 8)
                }
                .font(Theme.Font.secondary)
                .tint(Theme.Ink.secondary)
                Button("I have a link instead") { useCode = false; error = nil }
                    .font(Theme.Font.secondary)
            } else {
                Explainer("Paste the invitation link you were sent. It looks like https://server/i/code.")
                field("Invitation link", text: $linkText, content: .URL, keyboard: .URL)
                HStack(spacing: 12) {
                    Button {
                        if let pasted = UIPasteboard.general.string {
                            linkText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.pill)
                    Button("I have a code instead") { useCode = true; error = nil }
                        .font(Theme.Font.secondary)
                }
            }
            continueButton("Continue") { await lookUpInvitation() }
                .disabled(useCode ? codeText.trimmingCharacters(in: .whitespaces).isEmpty : linkText.isEmpty)
        }
    }

    private func invited(_ info: InviteInfo) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let inviter = info.inviter {
                Text("\(inviter.displayName.isEmpty ? inviter.username : inviter.displayName) invited you.")
                    .miiType(.screenTitle)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(groupTokenFromLink == nil
                     ? "Their username is \(inviter.username). When you join, a private conversation with them starts right away."
                     : "Their username is \(inviter.username). When you join, a private conversation with them starts right away, and you are added to their group as soon as their phone is online.")
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("This invitation is valid.")
                    .miiType(.screenTitle)
                    .foregroundStyle(Theme.Ink.primary)
            }
            Explainer("Your messages and calls are encrypted on your devices. The server at \(displayHost(server)) passes them on without being able to read them.")
            Button("Join") { error = nil; stage = .username }
                .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
        }
    }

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
            field("Username", text: $username, content: .username)
            continueButton("Continue") {
                error = nil
                stage = .displayName
            }
            .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var displayNameStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            // The avatar people will see, drawn as the name is typed.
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

    // MARK: Pieces

    private func field(_ prompt: String, text: Binding<String>, content: UITextContentType? = nil,
                       keyboard: UIKeyboardType = .default,
                       capitalization: TextInputAutocapitalization = .never) -> some View {
        TextField(prompt, text: text)
            .font(Theme.Font.body)
            .textContentType(content)
            .keyboardType(keyboard)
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

    private func usePendingInvite() async {
        guard let link = model.pendingInvite else { return }
        model.pendingInvite = nil
        useCode = false
        linkText = link.text
        stage = .entry
        await lookUp(link: link)
    }

    private func lookUpInvitation() async {
        error = nil
        if useCode {
            guard let link = DefaultServer.invitation(typedCode: codeText, typedServer: serverText) else {
                error = "That is not an invitation code. It is a short word of letters and numbers."
                return
            }
            await lookUp(link: link)
        } else {
            guard let link = InviteLink.parse(linkText) else {
                error = "That is not an invitation link. It should look like https://server/i/code."
                return
            }
            await lookUp(link: link)
        }
    }

    private func lookUp(link: InviteLink) async {
        switch ServerAddress.normalize(link.server, allowInsecure: ServerAddress.allowsInsecure) {
        case .failure(let failure):
            error = failure.sentence
        case .success(let normalized):
            guard let host = model.host else { error = "Miisiij is still starting. Try again in a moment."; return }
            busy = true
            defer { busy = false }
            do {
                let info = try await host.call("invite.info", ["server": normalized, "code": link.code], as: InviteInfo.self)
                guard info.valid else {
                    error = "That invitation is not valid any more. Ask the person who sent it for a new one."
                    return
                }
                server = normalized
                code = link.code
                inviterFromLink = link.inviterUserID
                groupTokenFromLink = link.groupToken
                // The name is only for the sentence; the inviter's id comes from the link.
                if let person = info.inviter, person.userID == link.inviterUserID {
                    inviterName = person.displayName.isEmpty ? person.username : person.displayName
                } else {
                    inviterName = nil
                }
                stage = .invited(info)
            } catch {
                self.error = error.plainSentence
            }
        }
    }

    private func register() async {
        guard let host = model.host else { return }
        error = nil
        busy = true
        defer { busy = false }
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await host.run("account.register", ["server": server, "invite": code, "username": cleanUsername,
                                                    "display_name": cleanName, "device_name": ThisDevice.name])
        } catch let failure as EngineError where failure.code == "username_taken" || failure.code == "bad_input" {
            error = failure.sentence
            stage = .username
            return
        } catch {
            self.error = error.plainSentence
            return
        }
        // The inviter's id comes from the link's fragment, never from the server's answer.
        // `invite.join` starts the conversation with them and, for a family code, asks to be let
        // into their group, which arrives as soon as one of their devices is online.
        if let inviter = inviterFromLink, !inviter.isEmpty {
            var args: Args = ["inviter": inviter]
            if let token = groupTokenFromLink { args["token"] = token }
            do {
                _ = try await host.call("invite.join", args, as: ConvCreated.self)
                if groupTokenFromLink != nil {
                    model.awaitGroup(inviterUserID: inviter, inviterName: inviterName)
                }
            } catch {
                model.notice = "Your account is ready, but the conversation with the person who invited you could not be started yet: \(error.plainSentence)"
            }
        }
        await model.finishOnboarding()
    }

    private func goBack() {
        error = nil
        switch stage {
        case .entry: break
        case .invited: stage = .entry
        case .username: stage = .entry
        case .displayName: stage = .username
        }
    }
}

/// "chat.example.org" from "https://chat.example.org".
private func displayHost(_ server: String) -> String {
    URL(string: server)?.host ?? server
}

// MARK: - Link this iPhone to an existing device

private struct LinkDeviceOnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var serverText = ""
    @State private var showAdvanced = false
    @State private var payload: String?
    @State private var busy = false
    @State private var error: String?
    @State private var pollTask: Task<Void, Never>?
    @State private var finished = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let payload {
                    showing(payload)
                } else {
                    entry
                }
                FormError(message: error)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .miiPage()
        .navigationTitle("Add this iPhone")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { stopIfNeeded() }
    }

    private var entry: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add this iPhone to your account")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
            Explainer("This iPhone shows a code. Then you scan it from the device you already use, and your conversations come over to this iPhone.")
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    Explainer("Only if your account is on another Miisiij server. Your other device shows it in Settings, Profile. Leave this empty to use \(DefaultServer.host).")
                    TextField("Server address", text: $serverText)
                        .font(Theme.Font.body)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .miiCardBackground()
                }
                .padding(.top, 8)
            }
            .font(Theme.Font.secondary)
            .tint(Theme.Ink.secondary)
            Button {
                Task { await start() }
            } label: {
                HStack(spacing: 8) {
                    if busy { ProgressView().tint(Theme.Ink.onSolid) }
                    Text(busy ? "Please wait" : "Show my code")
                }
            }
            .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
            .disabled(busy)
        }
    }

    private func showing(_ payload: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Scan this from your other device")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
            Explainer("On the device that already uses Miisiij, open Settings, then Linked devices, then Link a new device, and scan this code.")
            HStack {
                Spacer()
                QRCodeView(text: payload, accessibilityText: "QR code to link this iPhone")
                Spacer()
            }
            Text("If you cannot scan it, copy this code and paste it on the other device instead.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(payload)
                .font(.footnote.monospaced())
                .foregroundStyle(Theme.Ink.primary)
                .textSelection(.enabled)
                .lineLimit(4)
                .truncationMode(.middle)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .miiCardBackground()
            HStack(spacing: 12) {
                CopyButton(text: payload, title: "Copy code")
                Button("Cancel") {
                    stopIfNeeded()
                    self.payload = nil
                }
                .buttonStyle(PillButtonStyle(kind: .secondary))
            }
            HStack(spacing: 8) {
                ProgressView()
                Text("Waiting for your other device.")
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func start() async {
        error = nil
        guard let host = model.host else { return }
        let server: String
        switch ServerAddress.normalize(DefaultServer.resolve(serverText), allowInsecure: ServerAddress.allowsInsecure) {
        case .failure(let failure): error = failure.sentence; return
        case .success(let value): server = value
        }
        busy = true
        defer { busy = false }
        do {
            let started = try await host.call("link.start", ["server": server, "device_name": ThisDevice.name], as: LinkStart.self)
            payload = started.payload
            poll()
        } catch {
            self.error = error.plainSentence
        }
    }

    private func poll() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let host = model.host else { return }
                do {
                    let result = try await host.call("link.poll", as: LinkPoll.self)
                    if result.done {
                        finished = true
                        await model.finishOnboarding()
                        return
                    }
                } catch let failure as EngineError where failure.code == "network" {
                    // Keep waiting; the network may come back.
                    continue
                } catch {
                    self.error = error.plainSentence
                    payload = nil
                    return
                }
            }
        }
    }

    private func stopIfNeeded() {
        pollTask?.cancel()
        pollTask = nil
        guard payload != nil, !finished, let host = model.host else { return }
        Task { try? await host.run("link.cancel") }
    }
}

// MARK: - Recovery kit

private struct RecoveryOnboardingView: View {
    @Environment(AppModel.self) private var model

    /// After the identity is back: bringing back the earlier messages, then what came back.
    private enum Stage: Equatable {
        case form
        case restoringMessages
        case result(title: String, body: String, failed: Bool)
    }

    @State private var stage: Stage = .form
    @State private var serverText = ""
    @State private var kit = ""
    @State private var deviceName = ThisDevice.name
    @State private var revokeOthers = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        if stage == .form {
            form
        } else {
            restoreResult
        }
    }

    /// What came back from the message backup, shown once before the app opens.
    private var restoreResult: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch stage {
                case .result(let title, let body, let failed):
                    Text(title)
                        .miiType(.screenTitle)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(body)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if failed {
                        Button("Try again") { Task { await restoreMessages() } }
                            .buttonStyle(PillButtonStyle(kind: .secondary, fillsWidth: true))
                    }
                    Button("Continue") { Task { await model.finishOnboarding() } }
                        .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                default:
                    Text("Bringing back your messages")
                        .miiType(.screenTitle)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Please wait")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .miiPage()
        .navigationTitle("Recovery kit")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
    }

    private var form: some View {
        MiiForm {
            Section {
                Explainer("A recovery kit brings back your identity on a new iPhone. If you had message backup on, your earlier messages come back too. Your conversations return one by one as the people in them open Miisiij.")
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }
            Section {
                DisclosureGroup("Advanced") {
                    TextField("Server address", text: $serverText)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            } footer: {
                Text("Only if your account is on another Miisiij server. Leave it empty to use \(DefaultServer.host).")
            }
            Section("Recovery kit") {
                TextField("The recovery kit you wrote down", text: $kit, axis: .vertical)
                    .font(.body.monospaced())
                    .lineLimit(3...8)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    if let pasted = UIPasteboard.general.string { kit = pasted.trimmingCharacters(in: .whitespacesAndNewlines) }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                }
            }
            Section {
                TextField("Name of this iPhone", text: $deviceName)
                Toggle("Sign out my other devices", isOn: $revokeOthers)
            } header: {
                Text("This iPhone")
            } footer: {
                Text("Turn this on if you lost your other devices or someone else may have them. They are signed out and erased the next time they connect.")
            }
            Section {
                Button {
                    Task { await restore() }
                } label: {
                    HStack {
                        if busy { ProgressView() }
                        Text(busy ? "Restoring" : "Restore my account")
                    }
                }
                .disabled(busy || kit.trimmingCharacters(in: .whitespaces).isEmpty)
                FormError(message: error)
            }
        }
        .navigationTitle("Recovery kit")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func restore() async {
        error = nil
        guard let host = model.host else { return }
        let server: String
        switch ServerAddress.normalize(DefaultServer.resolve(serverText), allowInsecure: ServerAddress.allowsInsecure) {
        case .failure(let failure): error = failure.sentence; return
        case .success(let value): server = value
        }
        busy = true
        defer { busy = false }
        let name = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await host.run("recovery.restore", ["server": server,
                                                    "kit": kit.trimmingCharacters(in: .whitespacesAndNewlines),
                                                    "device_name": name.isEmpty ? ThisDevice.name : name,
                                                    "revoke_others": revokeOthers])
        } catch {
            self.error = error.plainSentence
            return
        }
        // The identity is back. Then the earlier messages, once.
        await restoreMessages()
    }

    /// `archive.restore`, once. Its answer may say `pending`; the engine host then schedules the
    /// one flush the rule asks for.
    private func restoreMessages() async {
        stage = .restoringMessages
        do {
            let result = try await model.restoreMessageBackup()
            let words = BackupWording.restoreResult(result)
            stage = .result(title: words.title, body: words.body, failed: false)
        } catch {
            stage = .result(title: "Your account is back",
                            body: "Your earlier messages could not be brought back. \(BackupWording.sentence(for: error))",
                            failed: true)
        }
    }
}
