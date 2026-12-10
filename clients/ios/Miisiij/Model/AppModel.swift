import Foundation
import Observation
import UIKit

/// Messages of one conversation that are loaded into memory, oldest first.
struct ThreadState: Equatable {
    var messages: [MessageView] = []
    var hasMore = true
    var loaded = false
    var loadingOlder = false
}

/// The app's state, refreshed from engine events. Main-actor isolated; every engine call it makes
/// runs on the engine host's background queue.
@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable {
        case starting
        case onboarding
        case ready
        case signedOut
        case storageFailed(String)
    }

    private(set) var phase: Phase = .starting
    private(set) var account: Account?
    private(set) var conversations: [ConversationView] = []
    private(set) var threads: [String: ThreadState] = [:]
    private(set) var contacts: [Contact] = []
    /// conv id -> user id -> last "typing on" time.
    private(set) var typing: [String: [String: Date]] = [:]
    private(set) var connection: SyncLoop.State = .stopped
    private(set) var serverInfo: ServerInfo?
    /// The message backup switch and its last result (`archive.status`), for Settings.
    private(set) var backupStatus: ArchiveStatus?
    /// A sentence shown once in a banner (identity changes, security notices). Cleared when read.
    var notice: String?
    /// An invitation link opened from outside (a tapped link or the URL scheme), for onboarding.
    var pendingInvite: InviteLink?
    /// A family code this person used: they asked to join a group and are waiting for it to arrive.
    var pendingGroupJoin: PendingGroupJoin?
    /// A conversation to open as soon as the signed-in app can (a group that just arrived, a new
    /// conversation from a scanned code). The main view opens it and clears this.
    var openConversationRequest: String?
    /// A device code scanned while signed in, waiting for the person to confirm linking it.
    var pendingDeviceLink: String?
    /// Conversations whose security notices are waiting to be shown in the chat.
    private(set) var securityNotices: [String: [String]] = [:]

    /// The conversation on screen, for marking read and for not notifying about it.
    var visibleConversationID: String? {
        didSet { if let id = visibleConversationID { markReadIfVisible(id) } }
    }
    private(set) var isActive = true

    @ObservationIgnored private(set) var host: EngineHost?
    @ObservationIgnored private(set) var sync: SyncLoop?
    @ObservationIgnored private var listenerID: UUID?
    @ObservationIgnored private var typingSweep: Timer?
    @ObservationIgnored private var lastTypingSent: [String: Date] = [:]
    @ObservationIgnored let notifications = MessageNotifier()
    @ObservationIgnored private var groupCodes: [String: GroupCode] = [:]
    @ObservationIgnored let backupRunner = BackupRunner()
    /// Other parts of the app (calls) that want engine events too.
    @ObservationIgnored private var eventObservers: [@MainActor ([EngineEvent]) -> Void] = []
    /// Called after an account exists and the loop runs, so calls and push can register.
    @ObservationIgnored var onReady: (() -> Void)?

    init() {}

    // MARK: Start

    /// Opens the engine and decides between onboarding and the conversation list.
    func start(directory: URL = EngineHost.defaultDirectory, keyAccount: String = "storage-key-v1") async {
        guard host == nil else { return }
        let host: EngineHost
        do {
            host = try EngineHost.open(directory: directory, keyAccount: keyAccount)
        } catch {
            phase = .storageFailed(error.localizedDescription)
            return
        }
        attach(host)
        await loadAccount()
    }

    /// Uses an already open host (tests).
    func start(with host: EngineHost) async {
        attach(host)
        await loadAccount()
    }

    private func attach(_ host: EngineHost) {
        self.host = host
        listenerID = host.addListener { [weak self] events in self?.handle(events) }
        let sync = SyncLoop(host: host)
        sync.onStateChange = { [weak self] state in self?.connection = state }
        sync.onUnauthorized = { [weak self] in self?.becomeSignedOut() }
        self.sync = sync
        typingSweep = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweepTyping() }
        }
    }

    func addEventObserver(_ observer: @escaping @MainActor ([EngineEvent]) -> Void) {
        eventObservers.append(observer)
    }

    private func loadAccount() async {
        guard let host else { return }
        do {
            let account = try await host.call("account.get", as: Account?.self)
            if let account {
                self.account = account
                phase = .ready
                await becameReady()
            } else {
                phase = .onboarding
            }
        } catch let error as EngineError where error.code == "storage" {
            phase = .storageFailed(error.sentence)
        } catch {
            phase = .storageFailed(error.localizedDescription)
        }
    }

    private func becameReady() async {
        sync?.start()
        await refreshConversations()
        await refreshContacts()
        await refreshServerInfo()
        await refreshBackupStatus()
        onReady?()
        // A link that opened the app before it knew there was an account on this phone.
        if let link = pendingInvite {
            pendingInvite = nil
            await handleSignedIn(.invitation(link))
        }
        // The switch may have changed on another device while this one was closed.
        if !isRunningTests { rescheduleBackgroundBackup() }
        Task { await self.backUpIfDue() }
    }

    /// After registration, linking or restoring.
    func finishOnboarding() async {
        await loadAccount()
        // The one moment the app asks about notifications: right after joining, when messages are
        // about to arrive. Later changes live in Settings, Notifications.
        if phase == .ready, !isRunningTests, await notifications.authorizationStatus() == .notDetermined {
            _ = await notifications.requestPermission()
        }
    }

    // MARK: Scene

    func setActive(_ active: Bool) {
        isActive = active
        sync?.setForeground(active)
        if active, let id = visibleConversationID { markReadIfVisible(id) }
        if active, phase == .ready { Task { await self.backUpIfDue() } }
    }

    // MARK: Events

    private func handle(_ events: [EngineEvent]) {
        var convsToRead: Set<String> = []
        var removedConvs: Set<String> = []
        for event in events {
            switch event {
            case .convUpdated(let id):
                convsToRead.insert(id)
            case .convRemoved(let id):
                removedConvs.insert(id)
            case .msgAdded(let conv, let id):
                convsToRead.insert(conv)
                Task { await self.messageAdded(conv: conv, id: id) }
            case .msgUpdated(let conv, let id):
                Task { await self.messageUpdated(conv: conv, id: id) }
            case .msgRemoved(let conv, let id):
                threads[conv]?.messages.removeAll { $0.id == id }
                convsToRead.insert(conv)
            case .typing(let conv, let user, let on):
                var current = typing[conv] ?? [:]
                if on { current[user] = Date() } else { current[user] = nil }
                typing[conv] = current.isEmpty ? nil : current
            case .identityChanged(let username, _, _):
                notice = "The identity of \(username) changed. This can mean they reinstalled Miisiij, or that someone is pretending to be them. Compare safety numbers before you trust new messages."
            case .securityNotice(let conv, let code, let detail):
                let sentence = code == "device_added"
                    ? "Someone in this conversation added a new device."
                    : "Something in this conversation failed verification and was refused. \(detail)"
                securityNotices[conv, default: []].append(sentence)
                convsToRead.insert(conv)
            case .contactUpdated, .devicesChanged:
                Task { await self.refreshContacts() }
            case .signedOut:
                becomeSignedOut()
            case .storageFailed(let message):
                sync?.stop()
                phase = .storageFailed(message.isEmpty ? "The message store stopped working." : message)
            case .undecryptable, .callIncoming, .callUpdated, .unknown:
                break
            }
        }
        for id in removedConvs {
            conversations.removeAll { $0.id == id }
            threads[id] = nil
        }
        for id in convsToRead.subtracting(removedConvs) {
            Task { await self.reloadConversation(id) }
        }
        for observer in eventObservers { observer(events) }
    }

    private func becomeSignedOut() {
        guard phase == .ready || phase == .starting else { return }
        sync?.stop()
        account = nil
        conversations = []
        threads = [:]
        contacts = []
        pendingGroupJoin = nil
        pendingDeviceLink = nil
        openConversationRequest = nil
        groupCodes = [:]
        backupStatus = nil
        if !isRunningTests { BackupBackgroundTask.cancel() }
        phase = .signedOut
    }

    private func messageAdded(conv: String, id: String) async {
        guard let host else { return }
        guard let message = try? await host.call("msg.get", ["conv_id": conv, "id": id], as: MessageView?.self) else { return }
        if threads[conv]?.loaded == true {
            insertOrReplace(message, in: conv)
        }
        if !message.mine {
            if visibleConversationID == conv, isActive {
                markReadIfVisible(conv)
            } else {
                let conversation = conversations.first { $0.id == conv }
                if conversation?.muted != true {
                    notifications.notifyIfInBackground(message: message, conversation: conversation,
                                                       appActive: isActive, myUserID: account?.userID)
                }
            }
        }
    }

    private func messageUpdated(conv: String, id: String) async {
        guard let host, threads[conv]?.loaded == true else { return }
        if let message = try? await host.call("msg.get", ["conv_id": conv, "id": id], as: MessageView?.self) {
            insertOrReplace(message, in: conv)
        } else {
            threads[conv]?.messages.removeAll { $0.id == id }
        }
    }

    private func insertOrReplace(_ message: MessageView, in conv: String) {
        var thread = threads[conv] ?? ThreadState()
        if let index = thread.messages.firstIndex(where: { $0.id == message.id }) {
            thread.messages[index] = message
        } else {
            let insertAt = thread.messages.firstIndex(where: { $0.ts > message.ts }) ?? thread.messages.endIndex
            thread.messages.insert(message, at: insertAt)
        }
        threads[conv] = thread
    }

    private func reloadConversation(_ id: String) async {
        guard let host else { return }
        guard let view = try? await host.call("conv.get", ["conv_id": id], as: ConversationView?.self),
              BlockRules.listed(view) else {
            conversations.removeAll { $0.id == id }
            return
        }
        if let index = conversations.firstIndex(where: { $0.id == id }) {
            conversations[index] = view
        } else {
            conversations.append(view)
        }
        conversations.sort { $0.lastTS > $1.lastTS }
        openGroupIfItArrived()
    }

    /// When a group this person asked to join shows up, open it.
    private func openGroupIfItArrived() {
        guard let pending = pendingGroupJoin else { return }
        guard let group = conversations.first(where: { $0.isGroup && !$0.left && !pending.knownGroupIDs.contains($0.id) }) else { return }
        pendingGroupJoin = nil
        openConversationRequest = group.id
    }

    private func sweepTyping() {
        let cutoff = Date().addingTimeInterval(-8)
        var changed = false
        var next = typing
        for (conv, users) in typing {
            let kept = users.filter { $0.value > cutoff }
            if kept.count != users.count {
                changed = true
                next[conv] = kept.isEmpty ? nil : kept
            }
        }
        if changed { typing = next }
    }

    // MARK: Lists

    func refreshConversations() async {
        guard let host else { return }
        if let list = try? await host.call("conv.list", as: [ConversationView].self) {
            conversations = list
            openGroupIfItArrived()
        }
    }

    func refreshContacts() async {
        guard let host else { return }
        if let list = try? await host.call("contacts.list", as: [Contact].self) {
            contacts = list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    func conversation(_ id: String) -> ConversationView? {
        conversations.first { $0.id == id }
    }

    func typingNames(in conv: String) -> [String] {
        guard let users = typing[conv], let view = conversation(conv) else { return [] }
        return users.keys.compactMap { user in view.members.first { $0.userID == user && !$0.me }?.name }.sorted()
    }

    // MARK: Messages

    func loadThread(_ conv: String) async {
        guard let host, threads[conv]?.loaded != true else { return }
        do {
            let page = try await host.call("msg.list", ["conv_id": conv, "limit": 60], as: MessagePage.self)
            threads[conv] = ThreadState(messages: page.messages, hasMore: page.more, loaded: true)
        } catch {
            notice = (error as? EngineError)?.sentence ?? error.localizedDescription
        }
    }

    func loadOlder(_ conv: String) async {
        guard let host, var thread = threads[conv], thread.hasMore, !thread.loadingOlder,
              let oldest = thread.messages.first else { return }
        thread.loadingOlder = true
        threads[conv] = thread
        defer { threads[conv]?.loadingOlder = false }
        guard let page = try? await host.call("msg.list", ["conv_id": conv, "before_ts": oldest.ts, "limit": 60],
                                              as: MessagePage.self) else { return }
        var current = threads[conv] ?? ThreadState()
        let known = Set(current.messages.map(\.id))
        current.messages.insert(contentsOf: page.messages.filter { !known.contains($0.id) }, at: 0)
        current.hasMore = page.more
        current.loaded = true
        threads[conv] = current
    }

    func message(_ id: String, in conv: String) -> MessageView? {
        threads[conv]?.messages.first { $0.id == id }
    }

    @discardableResult
    func send(text: String, to conv: String, replyTo: String? = nil, attachments: [Attachment] = []) async throws -> String {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        var args: Args = ["conv_id": conv]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { args["text"] = trimmed }
        if let replyTo { args["reply_to"] = replyTo }
        if !attachments.isEmpty { args["attachments"] = try attachments.map { try $0.jsonObject() } }
        let sent = try await host.call("msg.send", args, as: SentMessage.self)
        setTyping(false, in: conv)
        return sent.id
    }

    /// Sends a failed message again as a new message, then removes the failed copy on this device.
    func retry(_ message: MessageView) async throws {
        try await send(text: message.text, to: message.convID, replyTo: message.replyTo, attachments: message.attachments)
        try? await host?.run("msg.delete", ["conv_id": message.convID, "id": message.id])
    }

    func edit(_ message: MessageView, text: String) async throws {
        try await host?.run("msg.edit", ["conv_id": message.convID, "id": message.id, "text": text])
    }

    func delete(_ message: MessageView, forEveryone: Bool) async throws {
        try await host?.run("msg.delete", ["conv_id": message.convID, "id": message.id, "for_everyone": forEveryone])
    }

    func react(_ message: MessageView, emoji: String) async throws {
        let mine = message.reactions[account?.userID ?? ""]?.contains(emoji) ?? false
        var args: Args = ["conv_id": message.convID, "id": message.id, "emoji": emoji]
        if mine { args["remove"] = true }
        try await host?.run("msg.react", args)
    }

    func markReadIfVisible(_ conv: String) {
        guard isActive, visibleConversationID == conv, let host else { return }
        Task {
            try? await host.run("conv.mark_read", ["conv_id": conv])
            self.notifications.clear(conversationID: conv)
        }
    }

    /// Sends `typing on` at most every 4 seconds, and `off` when the field empties or on send.
    func setTyping(_ on: Bool, in conv: String) {
        guard let host else { return }
        let now = Date()
        if on {
            if let last = lastTypingSent[conv], now.timeIntervalSince(last) < 4 { return }
            lastTypingSent[conv] = now
        } else {
            guard lastTypingSent[conv] != nil else { return }
            lastTypingSent[conv] = nil
        }
        Task { try? await host.run("conv.typing", ["conv_id": conv, "on": on]) }
    }

    func search(_ query: String) async -> [MessageView] {
        guard let host, !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return (try? await host.call("msg.search", ["query": query, "limit": 50], as: [MessageView].self)) ?? []
    }

    // MARK: Conversations

    func setMuted(_ conv: String, _ muted: Bool) async throws {
        try await host?.run("conv.set_muted", ["conv_id": conv, "muted": muted])
    }

    func setDisappearing(_ conv: String, seconds: Int) async throws {
        try await host?.run("conv.set_disappearing", ["conv_id": conv, "secs": seconds])
    }

    func lookup(username: String) async throws -> UserLookup {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        let clean = username.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        return try await host.call("users.lookup", ["username": clean], as: UserLookup.self)
    }

    /// Blocks or unblocks a person (`contacts.block`). Their direct conversation leaves or returns
    /// to the list.
    func setBlocked(_ userID: String, _ blocked: Bool) async throws {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        try await host.run("contacts.block", ["user_id": userID, "blocked": blocked])
        await refreshContacts()
        await refreshConversations()
    }

    func acceptIdentityChange(_ lookup: UserLookup) async throws {
        try await host?.run("security.accept_identity_change", ["username": lookup.username, "user_id": lookup.userID])
    }

    func createDirect(userID: String) async throws -> String {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        let created = try await host.call("conv.create_direct", ["user_id": userID], as: ConvCreated.self)
        await reloadConversation(created.convID)
        return created.convID
    }

    func createGroup(title: String, userIDs: [String]) async throws -> String {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        let created = try await host.call("conv.create_group", ["title": title, "user_ids": userIDs], as: ConvCreated.self)
        await reloadConversation(created.convID)
        return created.convID
    }

    func createInvite(maxUses: Int = 1, days: Int = 7) async throws -> InviteCreated {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        return try await host.call("invite.create", ["max_uses": maxUses, "days": days], as: InviteCreated.self)
    }

    /// The family code of a group: reused while this app runs and the code is less than a day old,
    /// so opening the screen twice shows the same code instead of minting a new one each time.
    func groupCode(for conv: String, fresh: Bool = false) async throws -> GroupCode {
        if !fresh, let cached = groupCodes[conv], Date().timeIntervalSince(cached.createdAt) < 86_400 {
            return cached
        }
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        let uses = GroupCode.defaultUses, days = GroupCode.defaultDays
        let created = try await host.call("invite.create", ["conv_id": conv, "max_uses": uses, "days": days],
                                          as: InviteCreated.self)
        let now = Date()
        let code = GroupCode(url: created.url, uses: uses, createdAt: now,
                             expires: now.addingTimeInterval(TimeInterval(days) * 86_400))
        groupCodes[conv] = code
        return code
    }

    // MARK: Codes and links from outside

    /// A code or link that reached the signed-in app: scanned, tapped, or opened as a universal link.
    func handleSignedIn(_ code: ScannedCode) async {
        switch ScanAction.decide(code, signedIn: true, myUserID: account?.userID) {
        case .joinGroup(let link), .connect(let link):
            await join(link)
        case .approveDevice(let payload):
            pendingDeviceLink = payload
        case .explain(let sentence):
            notice = sentence
        case .onboard:
            break
        }
    }

    /// Opens an invitation while signed in: `invite.join` connects to the inviter at once and, for a
    /// family code, asks to be let into the group, which arrives once the inviter's phone is online.
    private func join(_ link: InviteLink) async {
        guard let host, let inviter = link.inviterUserID else { return }
        if let mine = account?.server,
           case .success(let theirs) = ServerAddress.normalize(link.server, allowInsecure: ServerAddress.allowsInsecure),
           URL(string: theirs)?.host?.lowercased() != URL(string: mine)?.host?.lowercased() {
            notice = "That code is for a different Miisiij server than the one your account is on, so it cannot be used here."
            return
        }
        // Who invited, for the sentence. The inviter's id itself always comes from the link.
        var inviterName = contacts.first { $0.userID == inviter }?.name
        if case .success(let server) = ServerAddress.normalize(link.server, allowInsecure: ServerAddress.allowsInsecure),
           let info = try? await host.call("invite.info", ["server": server, "code": link.code], as: InviteInfo.self) {
            if !info.valid {
                notice = "That code has expired or has been used up. Ask \(inviterName ?? "the person who showed it") for a new one."
                return
            }
            if let person = info.inviter, person.userID == inviter {
                inviterName = person.displayName.isEmpty ? person.username : person.displayName
            }
        }
        let knownGroups = Set(conversations.filter(\.isGroup).map(\.id))
        var args: Args = ["inviter": inviter]
        if let token = link.groupToken { args["token"] = token }
        do {
            let joined = try await host.call("invite.join", args, as: ConvCreated.self)
            await reloadConversation(joined.convID)
            if link.groupToken != nil {
                pendingGroupJoin = PendingGroupJoin(inviterUserID: inviter, inviterName: inviterName,
                                                    groupName: nil, knownGroupIDs: knownGroups)
                openGroupIfItArrived()
            } else {
                openConversationRequest = joined.convID
            }
        } catch {
            notice = (error as? EngineError)?.sentence ?? error.localizedDescription
        }
    }

    /// Onboarding: right after registering with a family code, wait for the group like above.
    func awaitGroup(inviterUserID: String, inviterName: String?) {
        pendingGroupJoin = PendingGroupJoin(inviterUserID: inviterUserID, inviterName: inviterName,
                                            groupName: nil, knownGroupIDs: [])
    }

    // MARK: Account

    func setProfile(displayName: String) async throws {
        try await host?.run("account.set_profile", ["display_name": displayName])
        account?.displayName = displayName
    }

    func setReadReceipts(_ on: Bool) async throws {
        try await host?.run("account.set_read_receipts", ["on": on])
        account?.readReceipts = on
    }

    func renameDevice(_ name: String) async throws {
        try await host?.run("devices.rename", ["name": name])
        account?.deviceName = name
    }

    // MARK: Message backup

    func refreshServerInfo() async {
        guard let host, let server = account?.server else { return }
        if let info = try? await host.call("server.info", ["server": server], as: ServerInfo.self) {
            serverInfo = info
        }
    }

    func refreshBackupStatus() async {
        guard let host, account != nil else { return }
        if let status = try? await host.call("archive.status", as: ArchiveStatus.self) {
            backupStatus = status
        }
    }

    /// Turns message backup on or off (`archive.set_enabled`). Throws the engine's error; the status
    /// is read again either way, because turning it off changes the switch even when the server
    /// copy waits for the network.
    func setBackup(on: Bool) async throws {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        do {
            backupStatus = try await host.call("archive.set_enabled", ["on": on], as: ArchiveStatus.self)
        } catch {
            await refreshBackupStatus()
            if !isRunningTests { rescheduleBackgroundBackup() }
            throw error
        }
        if !isRunningTests { rescheduleBackgroundBackup() }
        if on { Task { await self.backUpIfDue() } }
    }

    /// "Back up now": one backup, whether or not one is due.
    func backUpNow() async throws -> ArchiveBackup {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        defer { Task { await self.afterBackupAttempt() } }
        return try await host.archiveBackupNow()
    }

    /// On every return to the foreground and from the daily background task: asks `archive.due` on
    /// the instant lane, and only when it is true runs one `archive.backup_now` on the network lane.
    @discardableResult
    func backUpIfDue() async -> BackupRunner.Outcome {
        guard let host, phase == .ready else { return .notDue }
        let outcome = await backupRunner.runIfDue(host)
        if outcome != .notDue, outcome != .busy { await afterBackupAttempt() }
        return outcome
    }

    private func afterBackupAttempt() async {
        await refreshBackupStatus()
        if !isRunningTests { rescheduleBackgroundBackup() }
    }

    /// Asks iOS for the next daily run while backups are on, and cancels it while they are off.
    private func rescheduleBackgroundBackup() {
        guard let status = backupStatus else { return }
        if status.enabled {
            BackupBackgroundTask.schedule(lastSuccess: status.lastSuccessDate)
        } else {
            BackupBackgroundTask.cancel()
        }
    }

    /// The daily background task: opens the engine if iOS started the app just for this, then one
    /// due check. True unless a backup was tried and failed.
    func runBackgroundBackup() async -> Bool {
        if host == nil { await start() }
        guard phase == .ready else { return true }
        if backupStatus == nil { await refreshBackupStatus() }
        let outcome = await backUpIfDue()
        rescheduleBackgroundBackup()
        if case .failed = outcome { return false }
        return true
    }

    /// After `recovery.restore`: brings back the earlier messages from the backup, once.
    func restoreMessageBackup() async throws -> ArchiveRestore {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        return try await host.call("archive.restore", as: ArchiveRestore.self)
    }

    func signOut() async throws {
        try await host?.run("account.sign_out")
        notifications.clearAll()
        becomeSignedOut()
        phase = .onboarding
    }

    func deleteAccount() async throws {
        try await host?.run("account.delete")
        notifications.clearAll()
        becomeSignedOut()
        phase = .onboarding
    }

    /// From the signed-out screen: start over with onboarding.
    func startOver() {
        phase = .onboarding
    }

    var isRunningTests: Bool { NSClassFromString("XCTestCase") != nil }
}

/// A family code this person used, waiting for the group to arrive.
struct PendingGroupJoin: Equatable {
    var inviterUserID: String
    var inviterName: String?
    var groupName: String?
    /// Groups that existed before joining; the first group not in here is the one that arrived.
    var knownGroupIDs: Set<String>

    var sentence: String { FamilyWording.waitingToJoin(groupName: groupName, inviterName: inviterName) }
}

/// A group's family code as shown on its QR screen.
struct GroupCode: Equatable {
    static let defaultUses = 10
    static let defaultDays = 7

    var url: String
    var uses: Int
    var createdAt: Date
    var expires: Date
}
