import Network
import XCTest
@testable import Miisiij

/// Runs against a real local Miisiij server with the real engine. Needs:
///   TEST_RUNNER_MIISIIJ_TEST_SERVER=http://127.0.0.1:7500
///   TEST_RUNNER_MIISIIJ_TEST_INVITE=<an invitation code with enough uses>
/// on the xcodebuild command line (xcodebuild hands TEST_RUNNER_ variables to the test process).
/// Without them every test here is skipped, and says so.
@MainActor
final class EngineIntegrationTests: XCTestCase {
    private var server = ""
    private var invite = ""
    private var directories: [URL] = []
    private var keyAccounts: [String] = []
    private var models: [AppModel] = []
    private var proxies: [TCPProxy] = []

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["MIISIIJ_TEST_SERVER"], let invite = env["MIISIIJ_TEST_INVITE"] else {
            throw XCTSkip("Set TEST_RUNNER_MIISIIJ_TEST_SERVER and TEST_RUNNER_MIISIIJ_TEST_INVITE to run the integration tests.")
        }
        self.server = server
        self.invite = invite
    }

    override func tearDown() async throws {
        for model in models { model.sync?.stop() }
        models.removeAll()
        for proxy in proxies { proxy.stop() }
        proxies.removeAll()
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        for account in keyAccounts { StorageKey.delete(account: account) }
    }

    // MARK: Helpers

    private func newHost(_ label: String, directory: URL? = nil, keyAccount: String? = nil) throws -> (EngineHost, URL, String) {
        let dir = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(label)-\(UUID().uuidString)")
        let account = keyAccount ?? "test-\(label)-\(UUID().uuidString)"
        if directory == nil { directories.append(dir); keyAccounts.append(account) }
        return (try EngineHost.open(directory: dir, keyAccount: account, label: label), dir, account)
    }

    private static func username(_ prefix: String) -> String {
        prefix + String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(10))
    }

    private func register(_ host: EngineHost, username: String, server: String? = nil) async throws -> Account {
        try await host.run("account.register", ["server": server ?? self.server, "invite": invite, "username": username,
                                                "display_name": username, "device_name": "Test"])
        guard let account = try await host.call("account.get", as: Account?.self) else {
            throw EngineError.host("registered, but there is no account")
        }
        return account
    }

    /// Polls `condition` (calling `sync.run` on the given hosts between polls) until it is true.
    private func eventually(_ what: String, timeout: TimeInterval = 25, syncing hosts: [EngineHost] = [],
                            _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            for host in hosts { _ = try? await host.call("sync.run", as: SyncRun.self) }
            try await Task.sleep(for: .milliseconds(400))
        }
        XCTFail("Timed out waiting for: \(what)")
        throw EngineError.host("timeout: \(what)")
    }

    private func appModel(_ host: EngineHost) async -> AppModel {
        let model = AppModel()
        models.append(model)
        await model.start(with: host)
        return model
    }

    private func messages(_ host: EngineHost, conv: String) async throws -> [MessageView] {
        try await host.call("msg.list", ["conv_id": conv, "limit": 200], as: MessagePage.self).messages
    }

    private func conversation(on host: EngineHost, withPeer peer: String) async throws -> ConversationView? {
        try await host.call("conv.list", as: [ConversationView].self).first { $0.peer == peer || $0.members.contains { $0.userID == peer } }
    }

    // MARK: Tests

    func testRegisterThroughInvitationAndMessageBothWays() async throws {
        let (hostA, _, _) = try newHost("a")
        let model = await appModel(hostA)
        XCTAssertEqual(model.phase, .onboarding)

        // The app's own path: invite.info, register, then the direct conversation with the inviter.
        let (hostB, _, _) = try newHost("b")
        let accountB = try await register(hostB, username: Self.username("b"))
        let info = try await hostA.call("invite.info", ["server": server, "code": invite], as: InviteInfo.self)
        XCTAssertTrue(info.valid)
        _ = try await register(hostA, username: Self.username("a"))
        await model.finishOnboarding()
        XCTAssertEqual(model.phase, .ready)
        let conv = try await model.createDirect(userID: accountB.userID)

        // App to peer.
        try await model.send(text: "kumusta from the app", to: conv)
        await model.loadThread(conv)
        XCTAssertEqual(model.threads[conv]?.messages.last?.text, "kumusta from the app", "a sent message shows at once")
        let accountA = try XCTUnwrap(model.account)
        try await eventually("the peer receives the app's message", syncing: [hostB]) {
            guard let convB = try await self.conversation(on: hostB, withPeer: accountA.userID) else { return false }
            return try await self.messages(hostB, conv: convB.id).contains { $0.text == "kumusta from the app" }
        }

        // Peer to app: arrives through the app's WebSocket and events, into the model.
        let maybeConvB = try await conversation(on: hostB, withPeer: accountA.userID)
        let convB = try XCTUnwrap(maybeConvB)
        _ = try await hostB.call("msg.send", ["conv_id": convB.id, "text": "mabuti, salamat"], as: SentMessage.self)
        try await eventually("the app model shows the peer's reply") {
            model.threads[conv]?.messages.contains { $0.text == "mabuti, salamat" && !$0.mine } == true
                && model.conversation(conv)?.last?.text == "mabuti, salamat"
        }
        try await eventually("the app's message is marked sent") {
            model.threads[conv]?.messages.first { $0.text == "kumusta from the app" }?.state != "sending"
        }
    }

    /// The family code from start to finish, through the app model: the owner starts a group with
    /// only themselves in it, makes its code; a new person registers with that link and joins; a
    /// person who already has an account opens the same link signed in. Both end up in the group,
    /// and the app opens it for them when it arrives.
    func testFamilyCodeNewAndExistingPeopleJoinTheGroup() async throws {
        let (hostA, _, _) = try newHost("owner")
        _ = try await register(hostA, username: Self.username("own"))
        let owner = await appModel(hostA)
        let family = try await owner.createGroup(title: "Family", userIDs: [])
        XCTAssertEqual(owner.conversation(family)?.isGroup, true)
        XCTAssertEqual(owner.conversation(family)?.members.count, 1, "a family group starts with only its creator")
        let code = try await owner.groupCode(for: family)
        XCTAssertEqual(code.uses, 10)
        let again = try await owner.groupCode(for: family)
        XCTAssertEqual(again.url, code.url, "opening the code screen again shows the same code")
        let link = try XCTUnwrap(InviteLink.parse(code.url))
        XCTAssertEqual(link.inviterUserID, owner.account?.userID)
        XCTAssertNotNil(link.groupToken)

        // A new person: onboarding registers with the link's own code, then invite.join with the token.
        let (hostB, _, _) = try newHost("mama")
        let info = try await hostB.call("invite.info", ["server": link.server, "code": link.code], as: InviteInfo.self)
        XCTAssertTrue(info.valid)
        XCTAssertEqual(info.inviter?.userID, link.inviterUserID)
        try await hostB.run("account.register", ["server": link.server, "invite": link.code, "username": Self.username("mama"),
                                                 "display_name": "Mama", "device_name": "Test"])
        let joined = try await hostB.call("invite.join", ["inviter": try XCTUnwrap(link.inviterUserID),
                                                          "token": try XCTUnwrap(link.groupToken)], as: ConvCreated.self)
        let mama = await appModel(hostB)
        mama.awaitGroup(inviterUserID: link.inviterUserID!, inviterName: info.inviter?.displayName)
        XCTAssertEqual(mama.conversation(joined.convID)?.isGroup, false, "the direct conversation with the inviter exists at once")
        try await eventually("the new person is let into the family and the app opens it", timeout: 40, syncing: [hostA, hostB]) {
            mama.openConversationRequest == family && mama.conversation(family)?.title == "Family"
        }
        XCTAssertNil(mama.pendingGroupJoin)

        // Someone who already has an account opens the same link while signed in.
        let (hostC, _, _) = try newHost("papa")
        _ = try await register(hostC, username: Self.username("papa"))
        let papa = await appModel(hostC)
        await papa.handleSignedIn(.invitation(link))
        XCTAssertEqual(papa.pendingGroupJoin?.sentence.hasPrefix("You will be added to the group as soon as "), true)
        try await eventually("the signed-in person is let into the family too", timeout: 40, syncing: [hostA, hostC]) {
            papa.openConversationRequest == family
        }
        try await eventually("the owner sees three people", timeout: 20, syncing: [hostA]) {
            await owner.refreshConversations()
            return owner.conversation(family)?.members.count == 3
        }

        // Messages flow in the family after joining.
        try await owner.send(text: "Dinner on Sunday", to: family)
        try await eventually("the family message reaches the new person", syncing: [hostA, hostB]) {
            try await self.messages(hostB, conv: family).contains { $0.text == "Dinner on Sunday" }
        }

        // Blocking: the owner blocks Papa; the direct conversation with Papa leaves the list.
        let papaID = try XCTUnwrap(papa.account?.userID)
        _ = try await owner.createDirect(userID: papaID)
        try await owner.setBlocked(papaID, true)
        XCTAssertNil(owner.conversations.first { !$0.isGroup && $0.peer == papaID }, "a blocked person's direct conversation leaves the list")
        XCTAssertTrue(BlockRules.blockedPeople(owner.contacts).contains { $0.userID == papaID })
        XCTAssertNotNil(owner.conversation(family), "the shared group stays")
        try await owner.setBlocked(papaID, false)
        XCTAssertFalse(BlockRules.blockedPeople(owner.contacts).contains { $0.userID == papaID })
    }

    /// Starting without an invitation. With the server's door open: register with no invitation,
    /// start the family, and a second person joins with its code; messages go both ways. With the
    /// door closed: the registration is refused with the engine's sentence and nothing is kept.
    func testStartWithoutAnInvitation() async throws {
        let (hostA, _, _) = try newHost("founder")
        let info = try await hostA.call("server.info", ["server": server], as: ServerInfo.self)
        let username = Self.username("fnd")
        guard info.openSignup == true else {
            do {
                try await hostA.run("account.register", ["server": server, "invite": "", "username": username,
                                                         "display_name": "Ana Reyes", "device_name": "Test"])
                XCTFail("a closed server let someone in without an invitation")
            } catch let failure as EngineError {
                XCTAssertEqual(failure.code, "signup_closed")
                XCTAssertEqual(failure.sentence, "This server is not taking new families right now. Ask someone who uses it for an invitation.")
            }
            let account = try await hostA.call("account.get", as: Account?.self)
            XCTAssertNil(account, "nothing is kept after a refusal")
            return
        }
        try await hostA.run("account.register", ["server": server, "invite": "", "username": username,
                                                 "display_name": "Ana Reyes", "device_name": "Test"])
        let founder = await appModel(hostA)
        let title = FamilyWording.suggestedFamilyName(displayName: "Ana Reyes")
        XCTAssertEqual(title, "The Reyes family")
        let family = try await founder.createGroup(title: title, userIDs: [])
        let codeURL = try await founder.groupCode(for: family).url
        let link = try XCTUnwrap(InviteLink.parse(codeURL))

        let (hostB, _, _) = try newHost("joiner")
        try await hostB.run("account.register", ["server": link.server, "invite": link.code, "username": Self.username("joi"),
                                                 "display_name": "Lola", "device_name": "Test"])
        _ = try await hostB.call("invite.join", ["inviter": try XCTUnwrap(link.inviterUserID),
                                                 "token": try XCTUnwrap(link.groupToken)], as: ConvCreated.self)
        let joiner = await appModel(hostB)
        joiner.awaitGroup(inviterUserID: link.inviterUserID!, inviterName: "Ana Reyes")
        try await eventually("the second person is let into the new family", timeout: 40, syncing: [hostA, hostB]) {
            joiner.conversation(family)?.title == title
        }
        try await founder.send(text: "Welcome to the family", to: family)
        try await eventually("the founder's message arrives", syncing: [hostA, hostB]) {
            try await self.messages(hostB, conv: family).contains { $0.text == "Welcome to the family" }
        }
        try await joiner.send(text: "Thank you, I am in", to: family)
        try await eventually("the reply arrives", syncing: [hostA, hostB]) {
            try await self.messages(hostA, conv: family).contains { $0.text == "Thank you, I am in" }
        }
    }

    func testAttachmentRoundTrip() async throws {
        let (hostA, _, _) = try newHost("att-a")
        let (hostB, _, _) = try newHost("att-b")
        let accountA = try await register(hostA, username: Self.username("p"))
        let accountB = try await register(hostB, username: Self.username("q"))
        let model = await appModel(hostA)
        let conv = try await model.createDirect(userID: accountB.userID)

        var bytes = [UInt8](repeating: 0, count: 300_000)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        let original = Data(bytes)
        let attachment = try await hostA.upload(original, meta: ["mime": "application/octet-stream", "name": "random.bin"])
        XCTAssertEqual(attachment.size, original.count)
        try await model.send(text: "a file", to: conv, attachments: [attachment])

        var received: Attachment?
        try await eventually("the peer receives the attachment", syncing: [hostB]) {
            guard let convB = try await self.conversation(on: hostB, withPeer: accountA.userID) else { return false }
            received = try await self.messages(hostB, conv: convB.id).first { $0.text == "a file" }?.attachments.first
            return received != nil
        }
        let downloaded = try await hostB.download(try XCTUnwrap(received))
        XCTAssertEqual(downloaded, original)
        XCTAssertEqual(received?.name, "random.bin")

        // A voice message's waveform and a thumbnail survive the trip. Bytes whose standard base64
        // has "+" and "/" were dropped by the engine before the app switched to base64url.
        let waveform: [UInt8] = [0, 128, 255, 251, 255, 62, 63, 200]
        let thumb = Data([251, 255, 254, 62, 63, 0, 1])
        let voice = PreparedAttachment(data: Data(bytes.prefix(2000)), mime: "audio/mp4", name: "Voice message.m4a",
                                       durationMS: 1500, thumb: thumb, voice: true, waveform: waveform)
        try await model.sendAttachment(voice, text: "a voice message", to: conv)
        var heard: Attachment?
        try await eventually("the peer receives the voice message", syncing: [hostB]) {
            guard let convB = try await self.conversation(on: hostB, withPeer: accountA.userID) else { return false }
            heard = try await self.messages(hostB, conv: convB.id).first { $0.text == "a voice message" }?.attachments.first
            return heard != nil
        }
        XCTAssertEqual(heard?.waveformBytes, waveform)
        XCTAssertEqual(heard?.thumbData, thumb)
        XCTAssertEqual(heard?.isVoice, true)
    }

    func testMessageSentOfflineIsDeliveredOnceAfterReconnect() async throws {
        let target = try XCTUnwrap(URL(string: server)?.port)
        let proxy = try TCPProxy(targetPort: UInt16(target))
        proxies.append(proxy)
        let proxied = "http://127.0.0.1:\(proxy.port)"

        let (hostA, _, _) = try newHost("off-a")
        let (hostB, _, _) = try newHost("off-b")
        let accountA = try await register(hostA, username: Self.username("o"), server: proxied)
        let accountB = try await register(hostB, username: Self.username("r"))
        let model = await appModel(hostA)
        let conv = try await model.createDirect(userID: accountB.userID)
        try await eventually("the app is online through the proxy") { model.connection == .online }

        // Offline: every connection through the proxy is cut and new ones are refused.
        proxy.pause()
        try await eventually("the app notices it is offline") { model.connection != .online }
        let sentID = try await model.send(text: "sent while offline", to: conv)
        await model.loadThread(conv)
        let local = model.threads[conv]?.messages.first { $0.id == sentID }
        XCTAssertEqual(local?.state, "sending", "the message is on screen at once, waiting")

        for _ in 0..<5 { _ = try? await hostB.call("sync.run", as: SyncRun.self) }
        let convBEarly = try await conversation(on: hostB, withPeer: accountA.userID)
        if let convBEarly {
            let early = try await messages(hostB, conv: convBEarly.id).filter { $0.text == "sent while offline" }
            XCTAssertTrue(early.isEmpty, "nothing can arrive while the sender is offline")
        }

        // Back online: the loop reconnects and the queued message goes out, once.
        proxy.resume()
        try await eventually("the peer receives the queued message", timeout: 45, syncing: [hostB]) {
            guard let convB = try await self.conversation(on: hostB, withPeer: accountA.userID) else { return false }
            return try await self.messages(hostB, conv: convB.id).contains { $0.text == "sent while offline" }
        }
        try await eventually("the sender sees it sent", timeout: 20) {
            model.threads[conv]?.messages.first { $0.id == sentID }?.state == "sent"
        }
        // A few more rounds on both sides must not produce a second copy.
        for _ in 0..<4 {
            _ = try? await hostB.call("sync.run", as: SyncRun.self)
            _ = try? await hostA.call("sync.tick", as: Nothing.self)
            try await Task.sleep(for: .milliseconds(500))
        }
        let maybeConvB = try await conversation(on: hostB, withPeer: accountA.userID)
        let convB = try XCTUnwrap(maybeConvB)
        let copies = try await messages(hostB, conv: convB.id).filter { $0.text == "sent while offline" }
        XCTAssertEqual(copies.count, 1, "delivered exactly once")
    }

    func testRelaunchKeepsAccountAndHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("engine-relaunch-\(UUID().uuidString)")
        let keyAccount = "test-relaunch-\(UUID().uuidString)"
        directories.append(dir)
        keyAccounts.append(keyAccount)
        let (hostB, _, _) = try newHost("rl-b")
        let accountB = try await register(hostB, username: Self.username("s"))

        var accountA: Account?
        var conv = ""
        do {
            let (hostA, _, _) = try newHost("rl-a", directory: dir, keyAccount: keyAccount)
            accountA = try await register(hostA, username: Self.username("t"))
            conv = try await hostA.call("conv.create_direct", ["user_id": accountB.userID], as: ConvCreated.self).convID
            _ = try await hostA.call("msg.send", ["conv_id": conv, "text": "before the relaunch"], as: SentMessage.self)
            try await hostA.run("sync.flush")
        }
        // The first engine is gone; open the same store with the same Keychain key, as a relaunch does.
        let (reopened, _, _) = try newHost("rl-a2", directory: dir, keyAccount: keyAccount)
        let model = await appModel(reopened)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.account?.userID, accountA?.userID)
        XCTAssertTrue(model.conversations.contains { $0.id == conv })
        await model.loadThread(conv)
        XCTAssertTrue(model.threads[conv]?.messages.contains { $0.text == "before the relaunch" } == true)
    }

    func testLinkedDeviceReceivesMessagesAndRevokingSignsItOut() async throws {
        let (hostA1, _, _) = try newHost("ln-a1")
        let (hostB, _, _) = try newHost("ln-b")
        let accountA = try await register(hostA1, username: Self.username("l"))
        let accountB = try await register(hostB, username: Self.username("m"))
        let conv = try await hostA1.call("conv.create_direct", ["user_id": accountB.userID], as: ConvCreated.self).convID
        _ = try await hostA1.call("msg.send", ["conv_id": conv, "text": "hello before linking"], as: SentMessage.self)
        try await hostA1.run("sync.flush")

        // The new device shows a payload; the existing one approves it.
        let (hostA2, _, _) = try newHost("ln-a2")
        let start = try await hostA2.call("link.start", ["server": server, "device_name": "Second"], as: LinkStart.self)
        let approved = try await hostA1.call("link.approve", ["payload": start.payload], as: LinkApproved.self)
        try await eventually("the new device finishes linking", timeout: 40, syncing: [hostA1]) {
            try await hostA2.call("link.poll", as: LinkPoll.self).done
        }
        let model2 = await appModel(hostA2)
        XCTAssertEqual(model2.phase, .ready)
        XCTAssertEqual(model2.account?.userID, accountA.userID)

        // A new message from the other person reaches the linked device.
        try await eventually("B sees the conversation", syncing: [hostB, hostA1]) {
            try await self.conversation(on: hostB, withPeer: accountA.userID) != nil
        }
        let maybeConvB = try await conversation(on: hostB, withPeer: accountA.userID)
        let convB = try XCTUnwrap(maybeConvB)
        try await eventually("the new device is in the conversation", timeout: 40, syncing: [hostA1, hostB, hostA2]) {
            let devices = try await hostB.call("conv.devices", ["conv_id": convB.id], as: ConvDevices.self)
            return devices.devices.contains { $0.deviceID == approved.deviceID }
        }
        _ = try await hostB.call("msg.send", ["conv_id": convB.id, "text": "to both of your devices"], as: SentMessage.self)
        try await eventually("the linked device's model shows the new message", timeout: 40, syncing: [hostB, hostA2]) {
            await model2.refreshConversations()
            for view in model2.conversations {
                if try await self.messages(hostA2, conv: view.id).contains(where: { $0.text == "to both of your devices" }) { return true }
            }
            return false
        }

        // Revoking it from the first device signs it out.
        try await hostA1.run("devices.revoke", ["device_id": approved.deviceID])
        try await eventually("the revoked device is signed out", timeout: 40, syncing: [hostA2]) {
            model2.phase == .signedOut
        }
        let devices = try await hostA1.call("devices.list", as: [DeviceInfo].self)
        XCTAssertFalse(devices.contains { $0.deviceID == approved.deviceID })
    }

    /// Message backup through the app model: refused until there is a kit, on, backed up when due
    /// and not again, then a new iPhone restores with the kit and gets the messages back in order,
    /// read-only until the other person lets it in. Then an account without a backup.
    func testMessageBackupAndRestoreWithTheKit() async throws {
        let (hostA, _, _) = try newHost("backup-a")
        let (hostB, _, _) = try newHost("backup-b")
        let accountA = try await register(hostA, username: Self.username("mira"))
        let accountB = try await register(hostB, username: Self.username("jun"))
        let model = await appModel(hostA)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.serverInfo?.keepsMessageBackups, true, "the local server keeps backups by default")
        XCTAssertEqual(model.backupStatus?.enabled, false)

        // A few messages both ways.
        let conv = try await model.createDirect(userID: accountB.userID)
        try await model.send(text: "first from mira", to: conv)
        try await eventually("jun receives", syncing: [hostA, hostB]) {
            guard let c = try await self.conversation(on: hostB, withPeer: accountA.userID) else { return false }
            return try await self.messages(hostB, conv: c.id).contains { $0.text == "first from mira" }
        }
        let maybeConvB = try await conversation(on: hostB, withPeer: accountA.userID)
        let convB = try XCTUnwrap(maybeConvB)
        _ = try await hostB.call("msg.send", ["conv_id": convB.id, "text": "second from jun"], as: SentMessage.self)
        try await eventually("mira receives", syncing: [hostA, hostB]) {
            try await self.messages(hostA, conv: conv).contains { $0.text == "second from jun" }
        }
        try await model.send(text: "third from mira", to: conv)
        try await eventually("the third is sent", syncing: [hostA]) {
            try await self.messages(hostA, conv: conv).contains { $0.text == "third from mira" && $0.state != "sending" }
        }

        // Not due while off: nothing happens.
        let offOutcome = await model.backUpIfDue()
        XCTAssertEqual(offOutcome, .notDue)

        // On before a kit: refused with the engine's sentence.
        do {
            try await model.setBackup(on: true)
            XCTFail("turning backup on without a kit must be refused")
        } catch let error as EngineError {
            XCTAssertEqual(error.code, "archive_needs_kit")
            XCTAssertEqual(error.message, "Make a recovery kit first, so a new phone can open your backup.")
            let state = BackupScreenState.make(serverInfo: model.serverInfo, status: model.backupStatus, attempt: .enableFailed(error))
            XCTAssertEqual(state, .needsKit(message: error.message))
        }
        let kit = try await hostA.call("recovery.create", as: RecoveryKit.self).kit
        try await model.setBackup(on: true)
        XCTAssertEqual(model.backupStatus?.enabled, true)
        XCTAssertFalse(model.backupStatus?.notice.isEmpty ?? true)

        // Due: one backup. Then not due again.
        try await eventually("the first backup", timeout: 30) {
            await model.refreshBackupStatus()
            if model.backupStatus?.lastSuccess != nil { return true }
            _ = await model.backUpIfDue()
            return false
        }
        let again = await model.backUpIfDue()
        XCTAssertEqual(again, .notDue, "backed up a moment ago, so not due")
        let manual = try await model.backUpNow()
        XCTAssertEqual(manual.messages, 3)
        await model.refreshBackupStatus()
        XCTAssertGreaterThan(model.backupStatus?.size ?? 0, 0)

        // A new iPhone with only the kit.
        model.sync?.stop()
        let (hostC, _, _) = try newHost("backup-c")
        try await hostC.run("recovery.restore", ["server": server, "kit": kit, "device_name": "New iPhone", "revoke_others": true])
        let restored = try await hostC.call("archive.restore", as: ArchiveRestore.self)
        XCTAssertTrue(restored.found)
        XCTAssertEqual(restored.messages, 3)
        XCTAssertEqual(restored.conversations, 1)
        let views = try await hostC.call("conv.list", as: [ConversationView].self)
        let back = try XCTUnwrap(views.first { $0.peer == accountB.userID || $0.members.contains { $0.userID == accountB.userID } })
        XCTAssertTrue(back.restored)
        XCTAssertFalse(BlockRules.canSend(in: back))
        let history = try await messages(hostC, conv: back.id).filter { !$0.isSystem }
        XCTAssertEqual(history.map(\.text), ["first from mira", "second from jun", "third from mira"], "in order")
        XCTAssertEqual(history.map(\.mine), [true, false, true], "from the right people")
        XCTAssertEqual(history[1].sender, accountB.userID)
        // Twice adds nothing.
        let second = try await hostC.call("archive.restore", as: ArchiveRestore.self)
        XCTAssertEqual(second.messages, 0)
        XCTAssertEqual(second.alreadyPresent, 3)
        let status = try await hostC.call("archive.status", as: ArchiveStatus.self)
        XCTAssertTrue(status.enabled, "after a restore, backups are on for this device")

        // An account that never turned backups on: there is nothing to restore.
        let (hostD, _, _) = try newHost("backup-d")
        _ = try await register(hostD, username: Self.username("nico"))
        let kitD = try await hostD.call("recovery.create", as: RecoveryKit.self).kit
        let (hostE, _, _) = try newHost("backup-e")
        try await hostE.run("recovery.restore", ["server": server, "kit": kitD, "device_name": "New iPhone"])
        let nothing = try await hostE.call("archive.restore", as: ArchiveRestore.self)
        XCTAssertFalse(nothing.found)
        XCTAssertEqual(BackupWording.restoreResult(nothing).title, "Your account is back")
    }
}

/// A local TCP proxy, so a test can cut the app's connection to the server and restore it.
final class TCPProxy: @unchecked Sendable {
    private let listener: NWListener
    private let targetPort: NWEndpoint.Port
    private let queue = DispatchQueue(label: "test.tcp-proxy")
    private var paused = false
    private var open: [NWConnection] = []
    private(set) var port: UInt16 = 0

    init(targetPort: UInt16) throws {
        self.targetPort = NWEndpoint.Port(rawValue: targetPort)!
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard let port = listener.port?.rawValue else { throw EngineError.host("the proxy could not listen") }
        self.port = port
    }

    func pause() {
        queue.sync {
            paused = true
            for connection in open { connection.cancel() }
            open.removeAll()
        }
    }

    func resume() { queue.sync { paused = false } }

    func stop() {
        pause()
        listener.cancel()
    }

    private func accept(_ client: NWConnection) {
        guard !paused else { client.cancel(); return }
        let upstream = NWConnection(host: "127.0.0.1", port: targetPort, using: .tcp)
        open.append(client)
        open.append(upstream)
        client.start(queue: queue)
        upstream.start(queue: queue)
        pipe(from: client, to: upstream)
        pipe(from: upstream, to: client)
    }

    private func pipe(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { sendError in
                    if sendError == nil, !complete, error == nil { self?.pipe(from: source, to: destination) }
                })
            }
            if complete || error != nil {
                source.cancel()
                destination.cancel()
            } else if data == nil || data?.isEmpty == true {
                self?.pipe(from: source, to: destination)
            }
        }
    }
}
