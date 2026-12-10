import SwiftUI

// MARK: - New conversation

/// Find someone by username and start a conversation. A changed identity blocks until the person
/// makes an explicit choice.
struct NewConversationSheet: View {
    let onOpen: (String) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var username = ""
    @State private var found: UserLookup?
    @State private var identityWarning: IdentityWarning?
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            MiiForm {
                Section {
                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.search)
                        .onSubmit { Task { await lookUp() } }
                        .onChange(of: username) { found = nil; error = nil }
                    Button {
                        Task { await lookUp() }
                    } label: {
                        HStack {
                            if busy { ProgressView() }
                            Text("Find")
                        }
                    }
                    .disabled(busy || username.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text("Type the exact username of someone on your server. Miisiij does not suggest people.")
                }

                if let error {
                    Section { FormError(message: error) }
                }

                if let found {
                    Section("Found") {
                        HStack(spacing: 12) {
                            Avatar(seed: found.userID, name: found.displayName.isEmpty ? found.username : found.displayName, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(found.displayName.isEmpty ? found.username : found.displayName)
                                    .font(Theme.Font.bodyEmphasis)
                                    .foregroundStyle(Theme.Ink.primary)
                                Text(found.username + (found.verified ? ". You verified their safety number." : ""))
                                    .font(Theme.Font.caption)
                                    .foregroundStyle(Theme.Ink.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Button("Start conversation") { Task { await start(found) } }
                            .disabled(busy)
                    }
                }

                if found == nil, model.contacts.contains(where: { !$0.isBlocked }) {
                    Section("People you have talked with") {
                        ForEach(model.contacts.filter { !$0.isBlocked }) { contact in
                            Button {
                                Task { await startWithContact(contact) }
                            } label: {
                                HStack(spacing: 12) {
                                    Avatar(seed: contact.userID, name: contact.name, size: 34)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(contact.name)
                                            .font(Theme.Font.body)
                                            .foregroundStyle(Theme.Ink.primary)
                                        Text(contact.username)
                                            .font(Theme.Font.caption)
                                            .foregroundStyle(Theme.Ink.secondary)
                                    }
                                }
                                .accessibilityElement(children: .combine)
                            }
                            .disabled(busy)
                        }
                    }
                }
            }
            .navigationTitle("New conversation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { focused = true }
            .sheet(item: $identityWarning) { warning in
                let lookup = warning.lookup
                IdentityChangedSheet(lookup: lookup) {
                    identityWarning = nil
                } trust: {
                    identityWarning = nil
                    Task { await trust(lookup) }
                }
            }
        }
    }

    private func lookUp() async {
        error = nil
        found = nil
        busy = true
        defer { busy = false }
        do {
            let result = try await model.lookup(username: username)
            if result.identityChanged {
                identityWarning = IdentityWarning(lookup: result)
            } else {
                found = result
            }
        } catch {
            self.error = error.plainSentence
        }
    }

    private func trust(_ lookup: UserLookup) async {
        busy = true
        defer { busy = false }
        do {
            try await model.acceptIdentityChange(lookup)
            var accepted = lookup
            accepted.identityChanged = false
            accepted.verified = false
            found = accepted
        } catch {
            self.error = error.plainSentence
        }
    }

    private func start(_ person: UserLookup) async {
        busy = true
        defer { busy = false }
        do {
            let id = try await model.createDirect(userID: person.userID)
            onOpen(id)
        } catch {
            self.error = error.plainSentence
        }
    }

    private func startWithContact(_ contact: Contact) async {
        busy = true
        defer { busy = false }
        do {
            // Look the person up first, so a changed identity is caught here too.
            let result = try await model.lookup(username: contact.username)
            if result.identityChanged {
                identityWarning = IdentityWarning(lookup: result)
                return
            }
            let id = try await model.createDirect(userID: result.userID)
            onOpen(id)
        } catch {
            self.error = error.plainSentence
        }
    }
}

/// A changed identity waiting for the person's explicit choice.
private struct IdentityWarning: Identifiable {
    let lookup: UserLookup
    var id: String { lookup.userID }
}

/// Blocking warning: a username now points at a different identity.
private struct IdentityChangedSheet: View {
    let lookup: UserLookup
    let cancel: () -> Void
    let trust: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "exclamationmark.shield")
                .font(.system(size: 36))
                .foregroundStyle(Theme.Signal.bad)
                .accessibilityHidden(true)
            Text("\(name)'s identity changed")
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text("The username \(lookup.username) now belongs to a different key than before. This happens when someone reinstalls Miisiij or restores from a recovery kit. It can also mean that someone is pretending to be them.")
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Ask them in person or on a call you trust whether they set up Miisiij again. Then compare your safety numbers in Settings, Privacy and security.")
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Compare safety numbers first", action: cancel)
                .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
            Button("Trust the new identity", action: trust)
                .buttonStyle(PillButtonStyle(kind: .destructive, fillsWidth: true))
        }
        .padding(24)
        .miiPage()
        .interactiveDismissDisabled()
        .presentationDetents([.large])
    }

    private var name: String { lookup.displayName.isEmpty ? lookup.username : lookup.displayName }
}

// MARK: - New group

struct NewGroupSheet: View {
    let onOpen: (String) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var selected: Set<String> = []
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            MiiForm {
                Section {
                    TextField("Group name", text: $title)
                        .textInputAutocapitalization(.sentences)
                }
                if !model.contacts.contains(where: { !$0.isBlocked }) {
                    Section {
                        Text("You can add people to a group after you have talked with them one to one.")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                } else {
                    Section {
                        ForEach(model.contacts.filter { !$0.isBlocked }) { contact in
                            Button {
                                if selected.contains(contact.userID) { selected.remove(contact.userID) } else { selected.insert(contact.userID) }
                            } label: {
                                HStack(spacing: 12) {
                                    Avatar(seed: contact.userID, name: contact.name, size: 34)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(contact.name)
                                            .font(Theme.Font.body)
                                            .foregroundStyle(Theme.Ink.primary)
                                        Text(contact.username)
                                            .font(Theme.Font.caption)
                                            .foregroundStyle(Theme.Ink.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: selected.contains(contact.userID) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(contact.userID) ? Theme.Ink.primary : Theme.Fill.cardRim)
                                        .font(.title3)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(selected.contains(contact.userID) ? [.isSelected, .isButton] : .isButton)
                        }
                    } header: {
                        Text("Members")
                    } footer: {
                        Text(selected.count == 1 ? "1 person chosen." : "\(selected.count) people chosen.")
                    }
                }
                if let error {
                    Section { FormError(message: error) }
                }
            }
            .navigationTitle("New group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { Task { await create() } }
                        .disabled(busy || selected.isEmpty || title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func create() async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            let id = try await model.createGroup(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                 userIDs: Array(selected))
            onOpen(id)
        } catch {
            self.error = error.plainSentence
        }
    }
}

// MARK: - Invite someone

struct InviteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var invite: InviteCreated?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Send this link to one person. It works once and expires in 7 days. When they join, a private conversation with you starts right away.")
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let invite {
                        HStack {
                            Spacer()
                            QRCodeView(text: invite.url, accessibilityText: "QR code of your invitation link")
                            Spacer()
                        }
                        Text("They can also scan this code with their iPhone camera.")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Ink.secondary)
                        Text(invite.url)
                            .font(.footnote.monospaced())
                            .foregroundStyle(Theme.Ink.primary)
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .miiCardBackground()
                        HStack(spacing: 12) {
                            CopyButton(text: invite.url, title: "Copy link")
                            if let url = URL(string: invite.url) {
                                ShareLink(item: url, message: Text("Join me on Miisiij.")) {
                                    Label("Share", systemImage: "square.and.arrow.up")
                                }
                                .buttonStyle(.primaryPill)
                            }
                        }
                        Text("Anyone with this link can join your server as a new person, so send it only to the person you mean.")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Ink.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if busy {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Creating your invitation.")
                                .font(Theme.Font.secondary)
                                .foregroundStyle(Theme.Ink.secondary)
                        }
                    } else if let error {
                        FormError(message: error)
                        Button("Try again") { Task { await create() } }
                            .buttonStyle(.primaryPill)
                    }
                }
                .padding(24)
            }
            .miiPage()
            .navigationTitle("Invite someone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { if invite == nil { await create() } }
        }
    }

    private func create() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            invite = try await model.createInvite(maxUses: 1, days: 7)
        } catch {
            self.error = error.plainSentence
        }
    }
}
