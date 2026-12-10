import SwiftUI

/// Settings for one conversation: who is in it, notifications, the disappearing timer, safety
/// numbers, security notices, and leaving a group.
struct ConversationInfoView: View {
    let conversationID: String

    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @State private var errorText: String?
    @State private var confirmLeave = false
    @State private var working = false
    @State private var safety: SafetyRequest?

    private var conversation: ConversationView? { model.conversation(conversationID) }

    var body: some View {
        Group {
            if let conversation {
                form(conversation)
            } else {
                Text("This conversation is no longer on this phone.")
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .miiPage()
        .navigationTitle(conversation?.isGroup == true ? "Group" : "Conversation")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func form(_ conversation: ConversationView) -> some View {
        MiiForm {
            Section {
                VStack(spacing: 10) {
                    ConversationAvatar(conversation: conversation, size: 88)
                    Text(ConversationNames.title(conversation))
                        .font(Theme.Font.title)
                        .foregroundStyle(Theme.Ink.primary)
                        .multilineTextAlignment(.center)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.Signal.good)
                            .accessibilityHidden(true)
                        Text(conversation.isGroup
                             ? "A group of \(conversation.members.count). Messages and calls are end-to-end encrypted."
                             : "Messages and calls with \(conversation.title) are end-to-end encrypted.")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .listRowBackground(Color.clear)
            }

            if let errorText {
                Section {
                    Text(errorText)
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Signal.bad)
                        .listRowBackground(Theme.Fill.card)
                }
            }

            if let blocked = conversation.blocked {
                Section("Paused") {
                    Text(blocked)
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.primary)
                        .listRowBackground(Theme.Fill.card)
                }
            }

            if conversation.isGroup, !conversation.left, conversation.blocked == nil {
                Section {
                    Button {
                        router.open(.groupCode(conversationID))
                    } label: {
                        SettingsRowLabel(title: "Invite to this group",
                                         subtitle: FamilyWording.isFamily(conversation.title)
                                            ? "Show the family code. Whoever scans it joins the family."
                                            : "Show a code. Whoever scans it joins \(conversation.title).",
                                         systemImage: "qrcode", tint: Theme.Ink.primary)
                    }
                    .listRowBackground(Theme.Fill.card)
                }
            }

            Section(conversation.isGroup ? "People" : "Person") {
                ForEach(conversation.members.sorted { lhs, rhs in
                    if lhs.me != rhs.me { return !lhs.me }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }, id: \.userID) { member in
                    memberRow(member, conversation: conversation)
                        .listRowBackground(Theme.Fill.card)
                }
            }

            Section {
                Toggle("Mute notifications", isOn: Binding(
                    get: { conversation.muted },
                    set: { value in Task { await run { try await model.setMuted(conversationID, value) } } }))
                    .tint(Theme.Signal.good)
                    .listRowBackground(Theme.Fill.card)
            } header: {
                Text("Notifications")
            } footer: {
                Text("A muted conversation still receives messages. This phone just does not alert you about them.")
            }

            Section {
                Picker("Disappearing messages", selection: Binding(
                    get: { timerChoice(conversation.disappearSecs) },
                    set: { value in Task { await run { try await model.setDisappearing(conversationID, seconds: value) } } })) {
                    ForEach(timerChoices(conversation.disappearSecs), id: \.self) { seconds in
                        Text(seconds == 0 ? "Off" : DisappearingTimer.label(seconds: seconds).capitalizedFirst).tag(seconds)
                    }
                }
                .pickerStyle(.menu)
                .tint(Theme.Ink.secondary)
                .listRowBackground(Theme.Fill.card)
            } header: {
                Text("Disappearing messages")
            } footer: {
                Text("New messages are deleted from every device in this conversation after the time you choose. Everyone in the conversation sees the change. Someone could still copy a message or take a screenshot before it disappears.")
            }

            if !conversation.isGroup, let peer = conversation.peer {
                Section {
                    Button {
                        router.open(.safetyNumber(userID: peer))
                    } label: {
                        HStack {
                            Text("Safety number")
                                .foregroundStyle(Theme.Ink.primary)
                            Spacer()
                            Label(conversation.peerVerified ? "Verified" : "Not verified",
                                  systemImage: conversation.peerVerified ? "checkmark.seal.fill" : "seal")
                                .font(Theme.Font.secondary)
                                .foregroundStyle(conversation.peerVerified ? Theme.Signal.good : Theme.Ink.secondary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.Ink.secondary)
                        }
                    }
                    .listRowBackground(Theme.Fill.card)
                } header: {
                    Text("Security")
                } footer: {
                    Text("Compare the safety number with \(conversation.title) in person or on a call. If it matches, nobody is in between you.")
                }
            }

            let notices = model.securityNotices[conversationID] ?? []
            if !notices.isEmpty {
                Section("Security notices") {
                    ForEach(Array(notices.enumerated().reversed()), id: \.offset) { _, notice in
                        Label(notice, systemImage: "exclamationmark.shield")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.primary)
                            .listRowBackground(Theme.Fill.card)
                    }
                }
            }

            if !conversation.isGroup, let peer = conversation.peer,
               BlockRules.canAct(on: peer, me: model.account?.userID) {
                let contact = model.contacts.first { $0.userID == peer }
                let name = contact?.name ?? conversation.title
                let username = contact?.username ?? name
                let blocked = contact?.isBlocked == true || conversation.peerBlocked
                Section {
                    Button {
                        safety = SafetyRequest(userID: peer, username: username, name: name, kind: .report)
                    } label: {
                        Label(BlockRules.reportTitle(name), systemImage: "exclamationmark.bubble")
                    }
                    if blocked {
                        Button {
                            safety = SafetyRequest(userID: peer, username: username, name: name, kind: .unblock)
                        } label: {
                            Label(BlockRules.unblockTitle(name), systemImage: "hand.raised.slash")
                        }
                    } else {
                        Button(role: .destructive) {
                            safety = SafetyRequest(userID: peer, username: username, name: name, kind: .block)
                        } label: {
                            Label(BlockRules.blockTitle(name), systemImage: "hand.raised")
                        }
                        Button(role: .destructive) {
                            safety = SafetyRequest(userID: peer, username: username, name: name, kind: .reportAndBlock)
                        } label: {
                            Label(BlockRules.reportAndBlockTitle(name), systemImage: "exclamationmark.bubble.fill")
                        }
                    }
                } header: {
                    Text("Block and report")
                } footer: {
                    Text(BlockRules.blockConfirmation(name) + " A report goes by email to the people who make Miisiij.")
                }
                .listRowBackground(Theme.Fill.card)
            }

            if conversation.isGroup, !conversation.left {
                Section {
                    Button(role: .destructive) { confirmLeave = true } label: {
                        HStack {
                            Text("Leave group")
                            if working { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(working)
                    .listRowBackground(Theme.Fill.card)
                } footer: {
                    Text("You stop receiving messages from this group on all your devices. The others are told that you left.")
                }
            }
        }
        .confirmationDialog("Leave \(conversation.title)?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave group", role: .destructive) { leave() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You will not receive new messages from this group. Earlier messages stay on this phone.")
        }
        .safetyActions($safety) {
            // Blocking someone in a direct conversation takes that conversation off the list.
            if !conversation.isGroup { router.popToRoot() }
        }
    }

    private func memberRow(_ member: Member, conversation: ConversationView) -> some View {
        let contact = model.contacts.first { $0.userID == member.userID }
        return HStack(spacing: 12) {
            Avatar(seed: member.userID, name: member.name, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(member.me ? "\(member.name) (you)" : member.name)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Ink.primary)
                if let contact, !member.me {
                    Text("@\(contact.username)")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                }
            }
            Spacer()
            if let contact, contact.verified, !member.me {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(Theme.Signal.good)
                    .accessibilityLabel("Verified")
            }
            if conversation.isGroup, !member.me, BlockRules.canAct(on: member.userID, me: model.account?.userID) {
                Menu {
                    SafetyMenuItems(userID: member.userID, username: contact?.username ?? member.name,
                                    name: member.name, isBlocked: contact?.isBlocked == true) { safety = $0 }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(Theme.Ink.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Block or report \(member.name)")
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// The standard choices, plus the current value if someone set an unusual one elsewhere.
    private func timerChoices(_ current: Int) -> [Int] {
        var choices = DisappearingTimer.choices
        if !choices.contains(current) { choices.append(current); choices.sort() }
        return choices
    }

    private func timerChoice(_ current: Int) -> Int { max(0, current) }

    private func leave() {
        working = true
        Task {
            defer { working = false }
            do {
                try await model.leaveConversation(conversationID)
                router.popToRoot()
            } catch {
                errorText = (error as? EngineError)?.sentence ?? error.localizedDescription
            }
        }
    }

    private func run(_ work: () async throws -> Void) async {
        do {
            try await work()
            errorText = nil
        } catch {
            errorText = (error as? EngineError)?.sentence ?? error.localizedDescription
        }
    }
}

private extension String {
    /// "5 minutes" becomes "5 minutes", "off" becomes "Off": only the first letter changes.
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
