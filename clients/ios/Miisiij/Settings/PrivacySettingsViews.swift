import SwiftUI
import UIKit
import UserNotifications

// MARK: - Notifications

struct NotificationSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    @State private var status: UNAuthorizationStatus = .notDetermined
    @State private var previews = true
    @State private var error: String?

    var body: some View {
        MiiForm {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: statusIcon)
                        .foregroundStyle(statusColor)
                        .accessibilityHidden(true)
                    Text(statusSentence)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                switch status {
                case .notDetermined:
                    Button("Allow notifications") {
                        Task {
                            _ = await model.notifications.requestPermission()
                            await refreshStatus()
                        }
                    }
                case .denied:
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                default:
                    EmptyView()
                }
            } header: {
                Text("Permission")
            } footer: {
                Text("Miisiij builds each notification on this iPhone after decrypting the message, and iOS shows it from here. Nothing about the message is sent to Apple. Notifications appear while Miisiij is running in the background.")
            }

            Section {
                Toggle("Show message previews", isOn: $previews)
                    .onChange(of: previews) { _, on in model.notifications.showPreviews = on }
            } footer: {
                Text(previews
                     ? "Notifications show who wrote and what they wrote."
                     : "Notifications say only \"New message\", without a name or any text.")
            }

            Section {
                if model.conversations.isEmpty {
                    Text("You have no conversations yet.")
                        .foregroundStyle(Theme.Ink.secondary)
                }
                ForEach(model.conversations) { conversation in
                    Toggle(isOn: Binding(
                        get: { !conversation.muted },
                        set: { on in
                            Task {
                                do { try await model.setMuted(conversation.id, !on) } catch { self.error = error.plainSentence }
                            }
                        })) {
                        Text(conversation.title.isEmpty ? "Conversation" : conversation.title)
                    }
                    .accessibilityHint(conversation.muted ? "Muted. Turn on to get notifications." : "Turn off to mute.")
                }
                FormError(message: error)
            } header: {
                Text("Notify me about")
            } footer: {
                Text("A muted conversation still receives messages. It just does not notify you.")
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            previews = model.notifications.showPreviews
            await refreshStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshStatus() } }
        }
    }

    private func refreshStatus() async {
        status = await model.notifications.authorizationStatus()
    }

    private var statusSentence: String {
        switch status {
        case .authorized, .provisional, .ephemeral: return "Notifications are on."
        case .denied: return "Notifications are off for Miisiij in iOS Settings."
        case .notDetermined: return "Miisiij has not asked to send notifications yet."
        @unknown default: return "iOS did not say whether notifications are allowed."
        }
    }

    private var statusIcon: String {
        switch status {
        case .authorized, .provisional, .ephemeral: return "bell"
        case .denied: return "bell.slash"
        default: return "bell.badge"
        }
    }

    private var statusColor: Color {
        switch status {
        case .authorized, .provisional, .ephemeral: return Theme.Signal.good
        case .denied: return Theme.Signal.bad
        default: return Theme.Ink.secondary
        }
    }
}

// MARK: - Privacy and security

struct PrivacySettingsView: View {
    @Environment(AppModel.self) private var model

    @State private var readReceipts = true
    @State private var error: String?

    var body: some View {
        let verified = model.contacts.filter(\.verified).count
        let blocked = BlockRules.blockedPeople(model.contacts).count
        MiiList {
            Section {
                Toggle("Read receipts", isOn: Binding(
                    get: { readReceipts },
                    set: { on in
                        readReceipts = on
                        Task {
                            do { try await model.setReadReceipts(on) } catch {
                                readReceipts = !on
                                self.error = error.plainSentence
                            }
                        }
                    }))
                    .tint(Theme.Signal.good)
                FormError(message: error)
            } footer: {
                Text("When this is on, people see when you have read their messages. When it is off, you do not see theirs either.")
            }

            Section {
                NavigationLink(value: AppDestination.verifyPeople) {
                    SettingsRowLabel(title: "Verify family members",
                                     subtitle: model.contacts.isEmpty ? "Compare safety numbers in person"
                                        : "\(verified) of \(model.contacts.count) verified",
                                     systemImage: "checkmark.shield")
                }
                NavigationLink(value: AppDestination.blockedPeople) {
                    SettingsRowLabel(title: "Blocked people",
                                     subtitle: blocked == 0 ? "None" : (blocked == 1 ? "1 person" : "\(blocked) people"),
                                     systemImage: "hand.raised")
                }
                NavigationLink(value: AppDestination.recoveryKit) {
                    SettingsRowLabel(title: "Recovery kit",
                                     subtitle: "View or back up your key",
                                     systemImage: "key")
                }
            }

            Section {
                NavigationLink(value: AppDestination.serverVisibility) {
                    SettingsRowLabel(title: "What our server can see",
                                     subtitle: "And what it can never read",
                                     systemImage: "eye.slash")
                }
            }
        }
        .navigationTitle("Privacy and security")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { readReceipts = model.account?.readReceipts ?? true }
        .task { await model.refreshContacts() }
    }
}

/// Everyone this account talks to, with whether their safety number has been compared.
struct VerifyPeopleView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        MiiList {
            Section {
                if model.contacts.isEmpty {
                    Text("Safety numbers appear here once you have talked with someone.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                }
                ForEach(model.contacts) { contact in
                    NavigationLink(value: AppDestination.safetyNumber(userID: contact.userID)) {
                        HStack(spacing: 12) {
                            Avatar(seed: contact.userID, name: contact.name, size: 36)
                            Text(contact.name)
                                .font(Theme.Font.body)
                                .foregroundStyle(Theme.Ink.primary)
                            Spacer()
                            if contact.verified {
                                Label("Verified", systemImage: "checkmark.seal.fill")
                                    .labelStyle(.iconOnly)
                                    .foregroundStyle(Theme.Signal.good)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } footer: {
                Text("Compare a safety number with the other person, side by side or on a call, to be sure nobody is in the middle. It only needs doing once per person.")
            }
        }
        .navigationTitle("Verify family members")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refreshContacts() }
    }
}

/// The plain-words page behind "What our server can see".
struct ServerVisibilityView: View {
    var body: some View {
        ScrollView {
            ServerVisibilityCard()
                .padding(16)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
        }
        .miiPage()
        .navigationTitle("What our server can see")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// What the server can and cannot see, in plain words.
struct ServerVisibilityCard: View {
    var body: some View {
        MiiCard {
            Text("What the server can and cannot see")
                .font(Theme.Font.bodyEmphasis)
                .foregroundStyle(Theme.Ink.primary)
                .accessibilityAddTraits(.isHeader)
            Text("The server can see")
                .font(Theme.Font.secondary.weight(.semibold))
                .foregroundStyle(Theme.Ink.primary)
            bullets([
                "Your username and display name.",
                "Which accounts your account exchanges messages with, but not what they say.",
                "When your devices connect.",
                "The size and timing of encrypted messages and files.",
                "Push tokens, if push notifications are on.",
                "Your IP address.",
            ])
            Text("The server cannot read")
                .font(Theme.Font.secondary.weight(.semibold))
                .foregroundStyle(Theme.Ink.primary)
                .padding(.top, 4)
            bullets([
                "Messages, photos, files, voice messages and reactions. They are encrypted on your devices with MLS, the open standard for group encryption.",
                "Call audio and video. Each call has its own key, made on your devices. The media passes through the call server, still encrypted.",
            ])
        }
    }

    private func bullets(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items, id: \.self) { item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(Theme.Ink.secondary).frame(width: 4, height: 4).accessibilityHidden(true)
                    Text(item)
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Safety number

struct SafetyNumberView: View {
    let userID: String

    @Environment(AppModel.self) private var model

    @State private var digits: String?
    @State private var error: String?
    @State private var busy = false

    private var contact: Contact? { model.contacts.first { $0.userID == userID } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                let name = contact?.name ?? "this person"
                Text("Your safety number with \(name)")
                    .miiType(.screenTitle)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Compare these twelve groups with the ones on \(name)'s device, in person or on a call where you can hear each other. If every group matches, nobody is reading along.")
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if let digits {
                    let groups = SafetyNumberFormat.groups(digits)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 14) {
                        ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                            Text(group)
                                .font(.title3.monospacedDigit().monospaced())
                                .foregroundStyle(Theme.Ink.primary)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(18)
                    .miiCardBackground()
                    .textSelection(.enabled)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Safety number"))
                    .accessibilityValue(Text(groups.map { $0.map(String.init).joined(separator: " ") }.joined(separator: ", ")))

                    if let contact {
                        HStack(spacing: 8) {
                            Image(systemName: contact.verified ? "checkmark.shield" : "shield")
                                .foregroundStyle(contact.verified ? Theme.Signal.good : Theme.Ink.secondary)
                                .accessibilityHidden(true)
                            Text(contact.verified ? "You marked \(contact.name) as verified." : "You have not verified \(contact.name) yet.")
                                .font(Theme.Font.secondary)
                                .foregroundStyle(Theme.Ink.primary)
                        }
                        Button(contact.verified ? "Mark as not verified" : "Mark as verified") {
                            Task { await setVerified(!contact.verified) }
                        }
                        .buttonStyle(PillButtonStyle(kind: contact.verified ? .secondary : .primary, fillsWidth: true))
                        .disabled(busy)
                        Text("Your choice is shared with your other devices.")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                } else if error == nil {
                    ProgressView()
                }
                FormError(message: error)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .miiPage()
        .navigationTitle("Safety number")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        guard let host = model.host else { return }
        do {
            digits = try await host.call("security.safety_number", ["user_id": userID], as: SafetyNumber.self).digits
        } catch {
            self.error = error.plainSentence
        }
    }

    private func setVerified(_ verified: Bool) async {
        guard let host = model.host else { return }
        busy = true
        defer { busy = false }
        do {
            try await host.run("security.set_verified", ["user_id": userID, "verified": verified])
            await model.refreshContacts()
        } catch {
            self.error = error.plainSentence
        }
    }
}

// MARK: - Recovery kit

struct RecoveryKitView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var kit: String?
    @State private var confirmReplace = false
    @State private var wroteItDown = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let kit {
                    Text("Write this down")
                        .miiType(.screenTitle)
                        .foregroundStyle(Theme.Ink.primary)
                    Text("This is shown once. Miisiij does not keep a copy. Write it on paper and keep it somewhere safe, away from your phone. Anyone who has it can become you on a new device.")
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(kit)
                        .font(.title3.monospaced())
                        .foregroundStyle(Theme.Ink.primary)
                        .textSelection(.enabled)
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .miiCardBackground()
                        .accessibilityLabel(Text("Recovery kit"))
                        .accessibilityValue(Text(kit))
                    CopyButton(text: kit)
                    Text("If you copy it, paste it only into a password manager, and clear it from the clipboard afterwards.")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("I wrote it down somewhere safe", isOn: $wroteItDown)
                        .font(Theme.Font.body)
                        .tint(Theme.Signal.good)
                    Button("Done") {
                        self.kit = nil
                        dismiss()
                    }
                    .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                    .disabled(!wroteItDown)
                } else {
                    Text("Recovery kit")
                        .miiType(.screenTitle)
                        .foregroundStyle(Theme.Ink.primary)
                    Text("If you lose every device that has Miisiij, a recovery kit lets you become you again on a new iPhone. Your contacts keep their conversations with you. Messages from before come back only if message backup was on.")
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Creating a kit replaces any kit you made before. The old one stops working.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Create a recovery kit") { confirmReplace = true }
                        .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                        .disabled(busy)
                    if busy { ProgressView() }
                }
                FormError(message: error)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .miiPage()
        .navigationTitle("Recovery kit")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(kit != nil)
        .interactiveDismissDisabled(kit != nil)
        .confirmationDialog("Create a new recovery kit?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Create it now") { Task { await create() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Any kit you made before stops working. Have paper and a pen ready, because the new kit is shown only once.")
        }
    }

    private func create() async {
        guard let host = model.host else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            kit = try await host.call("recovery.create", as: RecoveryKit.self).kit
            wroteItDown = false
        } catch {
            self.error = error.plainSentence
        }
    }
}
