import SwiftUI

/// The root of the signed-in app: two tabs on a floating glass bar. Chats lists every conversation,
/// newest first, with filters and search; Family holds the family groups and their codes.
struct ConversationsView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Tab: String { case chats, family }
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", unread = "Unread", groups = "Groups"
        var id: String { rawValue }
    }

    private enum Sheet: String, Identifiable {
        case newConversation, newGroup, invite, scan, startFamily
        var id: String { rawValue }
    }

    @State private var tab: Tab = .chats
    @State private var filter: Filter = .all
    @State private var sheet: Sheet?
    @State private var searchOpen = false
    @State private var query = ""
    @State private var results: [MessageView] = []
    @State private var searching = false
    @State private var actionError: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            switch tab {
            case .chats: chats
            case .family: FamilyTabView(onScan: { sheet = .scan }, onStartFamily: { sheet = .startFamily })
            }
        }
        .miiBar(edge: .bottom) { bottomBar }
        .miiPage()
        .toolbar(.hidden, for: .navigationBar)
        .task(id: query) { await runSearch() }
        .sheet(item: $sheet) { which in
            switch which {
            case .newConversation:
                NewConversationSheet { id in openAfterSheet(id) }
            case .newGroup:
                NewGroupSheet { id in openAfterSheet(id) }
            case .invite:
                InviteSheet()
            case .scan:
                ScanCodeSheet { code in
                    switch ScanAction.decide(code, signedIn: true, myUserID: model.account?.userID) {
                    case .explain(let sentence): return sentence
                    default:
                        Task { await model.handleSignedIn(code) }
                        return nil
                    }
                }
            case .startFamily:
                StartFamilySheet { id in
                    sheet = nil
                    router.openNewGroupCode(id)
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.pendingDeviceLink != nil && sheet == nil },
                                    set: { if !$0 { model.pendingDeviceLink = nil } })) {
            LinkNewDeviceSheet(initialPayload: model.pendingDeviceLink) {}
        }
        .alert("That did not work", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    // MARK: Chats

    private var hasGroup: Bool { model.conversations.contains { $0.isGroup && !$0.left } }

    private var listed: [ConversationView] {
        #if DEBUG
        return DebugListDressing.apply(model.conversations)
        #else
        return model.conversations
        #endif
    }

    private var filtered: [ConversationView] {
        switch filter {
        case .all: return listed
        case .unread: return listed.filter { $0.unread > 0 }
        case .groups: return listed.filter(\.isGroup)
        }
    }

    private var chats: some View {
        List {
            header
                .plainRow(top: 4, bottom: 8)
            StatusArea()
                .plainRow(top: 0, bottom: 0)
            if searchOpen, !query.trimmingCharacters(in: .whitespaces).isEmpty {
                searchRows
            } else if model.conversations.isEmpty {
                emptyState.plainRow(top: 40, bottom: 0)
            } else {
                if filtered.isEmpty {
                    Text(filter == .unread ? "Nothing unread." : "No groups yet.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                        .frame(maxWidth: .infinity)
                        .plainRow(top: 32, bottom: 0)
                }
                ForEach(filtered) { conversation in
                    row(conversation)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        .refreshable { await model.refreshConversations() }
        .scrollDismissesKeyboard(.immediately)
    }

    /// The 40 pt title with the round search and settings buttons beside it, then the filter
    /// chips. Search opens in place.
    private var header: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 10) {
                if searchOpen {
                    searchField
                } else {
                    Text("Chats")
                        .miiType(.screenTitle)
                        .foregroundStyle(Theme.Ink.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    CircleButton(systemImage: "magnifyingglass", label: "Search messages") { openSearch() }
                    CircleButton(systemImage: "gearshape", label: "Settings") { router.open(.settings) }
                }
            }
            if !searchOpen, !model.conversations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Filter.allCases) { item in
                            FilterPill(title: item.rawValue, selected: filter == item) {
                                withAnimation(Theme.Motion.animation(Theme.Motion.statusPill, reduceMotion: reduceMotion)) {
                                    filter = item
                                }
                            }
                        }
                    }
                }
                .scrollClipDisabled()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.Ink.secondary)
                    .accessibilityHidden(true)
                TextField("Search messages", text: $query,
                          prompt: Text("Search messages on this iPhone").foregroundStyle(Theme.Ink.tertiary))
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Ink.primary)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .miiSurface(.field, in: Capsule(style: .continuous))
            CircleButton(systemImage: "xmark", label: "Close search") { closeSearch() }
        }
        .transition(.opacity)
    }

    private func row(_ conversation: ConversationView) -> some View {
        Button {
            router.open(.conversation(conversation.id))
        } label: {
            ConversationRow(conversation: conversation, myUserID: model.account?.userID,
                            typing: model.typingNames(in: conversation.id))
        }
        .buttonStyle(RowPressStyle())
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(Theme.Line.separator)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
        .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                perform { try await model.setMuted(conversation.id, !conversation.muted) }
            } label: {
                Label(conversation.muted ? "Unmute" : "Mute",
                      systemImage: conversation.muted ? "bell" : "bell.slash")
            }
            .tint(Color.gray)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if conversation.unread > 0 {
                Button {
                    perform { try await model.markReadFromList(conversation.id) }
                } label: {
                    Label("Mark as read", systemImage: "envelope.open")
                }
                .tint(Color.gray)
            }
        }
        .contextMenu {
            Button { router.open(.conversation(conversation.id)) } label: {
                Label("Open", systemImage: "bubble.left")
            }
            if conversation.unread > 0 {
                Button { perform { try await model.markReadFromList(conversation.id) } } label: {
                    Label("Mark as read", systemImage: "envelope.open")
                }
            }
            Button { perform { try await model.setMuted(conversation.id, !conversation.muted) } } label: {
                Label(conversation.muted ? "Unmute" : "Mute", systemImage: conversation.muted ? "bell" : "bell.slash")
            }
            Button { router.open(.conversationInfo(conversation.id)) } label: {
                Label("Conversation details", systemImage: "info.circle")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Text(model.pendingGroupJoin == nil
                 ? "Start a group for your family, then show its code to the people in it."
                 : "Your conversations appear here as soon as they arrive.")
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Ink.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if model.pendingGroupJoin == nil {
                Button("Start a family group") { sheet = .startFamily }
                    .buttonStyle(.primaryPill)
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity)
    }

    // MARK: Search

    @ViewBuilder
    private var searchRows: some View {
        if results.isEmpty {
            Text(searching ? "Searching." : "No messages on this iPhone match that.")
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.secondary)
                .frame(maxWidth: .infinity)
                .plainRow(top: 24, bottom: 0)
        }
        ForEach(results) { message in
            Button {
                router.open(.conversation(message.convID))
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(model.conversation(message.convID)?.title ?? message.senderName)
                            .font(Theme.Font.bodyEmphasis)
                            .foregroundStyle(Theme.Ink.primary)
                            .lineLimit(1)
                        Spacer()
                        Text(RelativeTime.short(message.date))
                            .font(Theme.Font.timestamp)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                    Text((message.mine ? "You: " : (message.senderName.isEmpty ? "" : message.senderName + ": ")) + message.text)
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                        .lineLimit(3)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(RowPressStyle())
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(Theme.Line.separator)
        }
    }

    private func openSearch() {
        withAnimation(Theme.Motion.animation(Theme.Motion.statusPill, reduceMotion: reduceMotion)) { searchOpen = true }
        searchFocused = true
    }

    private func closeSearch() {
        query = ""
        searchFocused = false
        withAnimation(Theme.Motion.animation(Theme.Motion.statusPill, reduceMotion: reduceMotion)) { searchOpen = false }
    }

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            results = []
            return
        }
        searching = true
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let found = await model.search(text)
        guard !Task.isCancelled else { return }
        results = found
        searching = false
    }

    // MARK: Bottom bar

    /// One solid capsule, 60 high, 12 above the home indicator: Chats, Family and the new-message
    /// pencil. The selected tab is a white pill with its icon and label.
    private var bottomBar: some View {
        HStack(spacing: 4) {
            tabButton(.chats, title: "Chats", icon: "bubble.left.fill")
            tabButton(.family, title: "Family", icon: "person.2")
            Menu {
                Button { sheet = .newConversation } label: {
                    Label("New conversation", systemImage: "person")
                }
                Button { sheet = .newGroup } label: {
                    Label("New group", systemImage: "person.3")
                }
                Button { sheet = .invite } label: {
                    Label("Invite someone", systemImage: "envelope.open")
                }
                Button { sheet = .scan } label: {
                    Label("Scan a code", systemImage: "qrcode.viewfinder")
                }
                if !hasGroup {
                    Button { sheet = .startFamily } label: {
                        Label("Start a family group", systemImage: "house")
                    }
                }
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(Theme.Accent.tabOther)
                    .frame(width: 52, height: 48)
                    .contentShape(Capsule())
            }
            .accessibilityLabel("New conversation or invitation")
        }
        .padding(6)
        .background(Capsule(style: .continuous).fill(Theme.Accent.tabBar))
        .overlay {
            if let outline = Theme.Accent.tabBarOutline {
                Capsule(style: .continuous).strokeBorder(outline, lineWidth: 1)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .padding(.bottom, 4)
        // Bar chrome stops growing at the largest standard size; a long press shows the large
        // content viewer instead, as the system tab bar does.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private func tabButton(_ value: Tab, title: String, icon: String) -> some View {
        let selected = tab == value
        return Button {
            if tab == value { return }
            if searchOpen { closeSearch() }
            withAnimation(Theme.Motion.animation(Theme.Motion.statusPill, reduceMotion: reduceMotion)) { tab = value }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: selected ? icon : icon.replacingOccurrences(of: ".fill", with: ""))
                    .font(.system(size: 17, weight: .medium))
                if selected {
                    Text(title)
                        .miiType(.tabLabel)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(selected ? Theme.Accent.tabSelectedLabel : Theme.Accent.tabOther)
            .padding(.horizontal, selected ? 18 : 14)
            .frame(minWidth: 52, minHeight: 48)
            .background {
                if selected { Capsule(style: .continuous).fill(Theme.Accent.tabSelectedPill) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityShowsLargeContentViewer {
            Label(title, systemImage: icon)
        }
    }

    // MARK: Helpers

    private func openAfterSheet(_ id: String) {
        sheet = nil
        router.openConversation(id)
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        Task {
            do { try await action() } catch { actionError = error.plainSentence }
        }
    }
}

// MARK: - Status area

/// Waiting to join a family, the connection line and one-off notices, as quiet cards.
struct StatusArea: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 8) {
            if let pending = model.pendingGroupJoin {
                card(icon: nil, text: pending.sentence, dismissLabel: "Hide this") { model.pendingGroupJoin = nil }
            }
            if let line = connectionLine {
                HStack(spacing: 8) {
                    ConnectionDots(health: model.connection == .connecting ? .reconnecting : .poor, dotSize: 5, spacing: 3)
                    Text(line)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                    Spacer()
                }
                .padding(.horizontal, 4)
                .accessibilityElement(children: .combine)
            }
            if let notice = model.notice {
                card(icon: "exclamationmark.shield", text: notice, dismissLabel: "Dismiss") { model.notice = nil }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, model.pendingGroupJoin != nil || model.notice != nil || connectionLine != nil ? 8 : 0)
    }

    private func card(icon: String?, text: String, dismissLabel: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if let icon {
                Image(systemName: icon)
                    .foregroundStyle(Theme.Signal.warn)
                    .accessibilityHidden(true)
            } else {
                ProgressView().accessibilityHidden(true)
            }
            Text(text)
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Ink.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -12)
            .padding(.trailing, -10)
            .accessibilityLabel(dismissLabel)
        }
        .padding(14)
        .miiCardBackground()
        .accessibilityElement(children: .combine)
    }

    private var connectionLine: String? {
        switch model.connection {
        case .online, .stopped: return nil
        case .connecting: return "Connecting."
        case .noNetwork: return "Waiting for network."
        case .waiting(let seconds): return seconds <= 1 ? "Trying again in a second." : "Trying again in \(seconds) seconds."
        }
    }
}

// MARK: - Row

/// One conversation in the list: no card around it, an avatar, the name and time, the preview and
/// the unread count.
private struct ConversationRow: View {
    let conversation: ConversationView
    let myUserID: String?
    let typing: [String]

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            ConversationAvatar(conversation: conversation, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(displayTitle)
                        .miiType(.listName)
                        .foregroundStyle(Theme.Ink.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    if conversation.peerVerified {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.Signal.good)
                            .accessibilityHidden(true)
                    }
                    if conversation.muted {
                        Image(systemName: "bell.slash.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.Ink.tertiary)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 4)
                    if conversation.lastTS > 0, !typeSize.isAccessibilitySize {
                        time
                    }
                }
                HStack(alignment: .top, spacing: 8) {
                    Text(previewLine)
                        .font(Theme.Font.secondary)
                        .tracking(-0.1)
                        .foregroundStyle(typing.isEmpty ? Theme.Ink.secondary : Theme.Ink.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if conversation.unread > 0 {
                        UnreadBadge(count: conversation.unread)
                    }
                }
                if conversation.lastTS > 0, typeSize.isAccessibilitySize {
                    time
                }
                if conversation.blocked != nil {
                    Label("Paused for your safety", systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Signal.bad)
                }
            }
        }
        .padding(.vertical, 12)
        .frame(minHeight: 72)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityHint(Text("Opens the conversation."))
    }

    private var time: some View {
        Text(RelativeTime.short(Date(timeIntervalSince1970: TimeInterval(conversation.lastTS) / 1000)))
            .font(Theme.Font.timestamp)
            .foregroundStyle(Theme.Ink.tertiary)
    }

    private var displayTitle: String { ConversationNames.title(conversation) }

    private var previewLine: String {
        if typing.count == 1 { return "\(typing[0]) is typing." }
        if typing.count > 1 { return "\(typing.count) people are typing." }
        if conversation.left, !conversation.restored { return "You are no longer in this conversation." }
        let line = MessagePreview.line(for: conversation.last, myUserID: myUserID)
        // In a group, who said it: "Lola: Save me a plate of adobo."
        if conversation.isGroup, let last = conversation.last, !last.mine, !last.isSystem, !last.deleted,
           !last.senderName.isEmpty {
            return "\(last.senderName): \(line)"
        }
        return line
    }

    private var accessibilityText: String {
        var parts = [displayTitle]
        if conversation.unread > 0 {
            parts.append(conversation.unread == 1 ? "1 unread message" : "\(conversation.unread) unread messages")
        }
        parts.append(previewLine)
        if conversation.lastTS > 0 {
            parts.append(RelativeTime.short(Date(timeIntervalSince1970: TimeInterval(conversation.lastTS) / 1000)))
        }
        if conversation.muted { parts.append("Muted") }
        if conversation.peerVerified { parts.append("Verified") }
        if conversation.blocked != nil { parts.append("Paused for your safety") }
        return parts.joined(separator: ". ")
    }
}

/// A row that dims a little while pressed, with no grey selection slab.
struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

extension View {
    /// A list row with no separator, no background and no insets beyond the given vertical ones.
    func plainRow(top: CGFloat, bottom: CGFloat) -> some View {
        listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: top, leading: 0, bottom: bottom, trailing: 0))
    }
}

extension AppModel {
    /// Marks a conversation read from the list (swipe or context menu).
    func markReadFromList(_ conv: String) async throws {
        try await host?.run("conv.mark_read", ["conv_id": conv])
    }
}
