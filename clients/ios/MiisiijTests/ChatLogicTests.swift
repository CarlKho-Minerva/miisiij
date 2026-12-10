import XCTest
@testable import Miisiij

final class ChatLogicTests: XCTestCase {

    private func system(_ tag: String, sender: String = "u1", senderName: String = "Mira", mine: Bool = false,
                        text: String = "", subject: String? = nil) -> MessageView {
        MessageView(id: UUID().uuidString, convID: "c", kind: "system", sender: sender, senderName: senderName,
                    mine: mine, ts: 1, text: text, system: tag, subjectName: subject)
    }

    // MARK: System notices

    func testMemberNotices() {
        XCTAssertEqual(SystemNotice.sentence(for: system("member_added", text: "u2", subject: "Lola"), myUserID: "me"),
                       "Mira added Lola.")
        XCTAssertEqual(SystemNotice.sentence(for: system("member_added", text: "me", subject: "Nico"), myUserID: "me"),
                       "Mira added you.")
        XCTAssertEqual(SystemNotice.sentence(for: system("member_removed", sender: "me", mine: true, text: "u2", subject: "Lola"), myUserID: "me"),
                       "You removed Lola.")
        XCTAssertEqual(SystemNotice.sentence(for: system("member_left"), myUserID: "me"), "Mira left.")
        XCTAssertEqual(SystemNotice.sentence(for: system("removed"), myUserID: "me"), "Mira removed you from this conversation.")
    }

    func testDeviceNotices() {
        XCTAssertEqual(SystemNotice.sentence(for: system("device_added"), myUserID: "me"),
                       "Mira added a new device. Their safety number is the same.")
        XCTAssertEqual(SystemNotice.sentence(for: system("device_removed", sender: "me", mine: true), myUserID: "me"),
                       "You removed a device.")
    }

    func testTimerNotices() {
        XCTAssertEqual(SystemNotice.sentence(for: system("timer_changed", text: "3600"), myUserID: "me"),
                       "Mira set messages to disappear after 1 hour.")
        XCTAssertEqual(SystemNotice.sentence(for: system("timer_changed", text: "0"), myUserID: "me"),
                       "Mira turned off disappearing messages.")
        XCTAssertEqual(SystemNotice.sentence(for: system("timer_changed", sender: "me", mine: true, text: "604800"), myUserID: "me"),
                       "You set messages to disappear after 1 week.")
    }

    func testCallNotices() {
        XCTAssertEqual(SystemNotice.sentence(for: system("call_missed"), myUserID: "me"), "You missed a call from Mira.")
        XCTAssertEqual(SystemNotice.sentence(for: system("call_missed_video"), myUserID: "me"), "You missed a video call from Mira.")
        XCTAssertEqual(SystemNotice.sentence(for: system("call_ended", text: "125000"), myUserID: "me"),
                       "Call ended after 2 minutes 5 seconds.")
        XCTAssertEqual(SystemNotice.sentence(for: system("call_ended_video", text: "45000"), myUserID: "me"),
                       "Video call ended after 45 seconds.")
        XCTAssertEqual(SystemNotice.sentence(for: system("call_unanswered", sender: "me", mine: true, text: "30000"), myUserID: "me"),
                       "Nobody answered your call.")
    }

    func testNoticesNeverUseDashesOrExclamationMarks() {
        let tags = ["member_added", "member_removed", "member_left", "removed", "device_added", "device_removed",
                    "timer_changed", "call_missed", "call_missed_video", "call_ended", "call_ended_video",
                    "call_unanswered", "call_unanswered_video", "something_new"]
        for tag in tags {
            for mine in [true, false] {
                let sentence = SystemNotice.sentence(for: system(tag, sender: mine ? "me" : "u1", mine: mine, text: "60000", subject: "Lola"),
                                                     myUserID: "me")
                XCTAssertFalse(sentence.contains("!"), sentence)
                XCTAssertFalse(sentence.contains("\u{2014}") || sentence.contains("\u{2013}"), sentence)
                XCTAssertTrue(sentence.hasSuffix("."), sentence)
            }
        }
    }

    func testDurationWords() {
        XCTAssertEqual(CallDuration.spoken(milliseconds: 1000), "1 second")
        XCTAssertEqual(CallDuration.spoken(milliseconds: 60_000), "1 minute")
        XCTAssertEqual(CallDuration.spoken(milliseconds: 3_780_000), "1 hour 3 minutes")
        XCTAssertEqual(CallDuration.clock(seconds: 5), "0:05")
        XCTAssertEqual(CallDuration.clock(seconds: 3723), "1:02:03")
    }

    // MARK: Grouping and day separators

    private func text(_ id: String, sender: String, at date: Date, mine: Bool = false) -> MessageView {
        MessageView(id: id, convID: "c", sender: sender, senderName: sender, mine: mine,
                    ts: Int64(date.timeIntervalSince1970 * 1000), text: id)
    }

    func testGroupingAndDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 15))!
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        let messages = [
            text("a", sender: "u1", at: yesterday),
            text("b", sender: "u1", at: yesterday.addingTimeInterval(60)),
            text("c", sender: "u1", at: yesterday.addingTimeInterval(120)),
            text("d", sender: "u2", at: now.addingTimeInterval(-200)),
            text("e", sender: "u2", at: now.addingTimeInterval(-60)),
            text("f", sender: "u1", at: now.addingTimeInterval(-30)),
        ]
        let rows = MessageGrouping.rows(for: messages, isGroup: true, calendar: calendar, now: now,
                                        locale: Locale(identifier: "en_US"))
        XCTAssertEqual(rows.count, 8)
        XCTAssertEqual(rows[0], .day(id: "2026-12-8", label: "Yesterday"))
        XCTAssertEqual(rows[1], .message(messages[0], position: .first, showSender: true))
        XCTAssertEqual(rows[2], .message(messages[1], position: .middle, showSender: false))
        XCTAssertEqual(rows[3], .message(messages[2], position: .last, showSender: false))
        XCTAssertEqual(rows[4], .day(id: "2026-12-9", label: "Today"))
        XCTAssertEqual(rows[5], .message(messages[3], position: .first, showSender: true))
        XCTAssertEqual(rows[6], .message(messages[4], position: .last, showSender: false))
        XCTAssertEqual(rows[7], .message(messages[5], position: .single, showSender: true))
    }

    func testGapAndSystemBreakGroups() {
        let base = Date(timeIntervalSince1970: 1_765_300_000)
        let notice = MessageView(id: "n", convID: "c", kind: "system", sender: "u1", ts: Int64(base.timeIntervalSince1970 * 1000 + 30_000),
                                 system: "member_left")
        let messages = [
            text("a", sender: "u1", at: base),
            notice,
            text("b", sender: "u1", at: base.addingTimeInterval(60)),
            text("c", sender: "u1", at: base.addingTimeInterval(60 + 6 * 60)),
        ]
        let rows = MessageGrouping.rows(for: messages, isGroup: false, now: base)
        let positions: [BubblePosition] = rows.compactMap {
            if case .message(_, let position, let showSender) = $0 { XCTAssertFalse(showSender); return position }
            return nil
        }
        XCTAssertEqual(positions, [.single, .single, .single])
        XCTAssertTrue(rows.contains(.notice(notice)))
    }

    // MARK: Links

    func testHTTPSInviteLink() {
        let link = InviteLink.parse("https://chat.example.org/i/22gygb24uiamac6z34#u7f3a")
        XCTAssertEqual(link, InviteLink(server: "https://chat.example.org", code: "22gygb24uiamac6z34", inviterUserID: "u7f3a"))
    }

    func testInviteLinkWithPortPathAndSurroundingText() {
        XCTAssertEqual(InviteLink.parse("Join me: http://127.0.0.1:7500/i/abc#u1 see you"),
                       InviteLink(server: "http://127.0.0.1:7500", code: "abc", inviterUserID: "u1"))
        XCTAssertEqual(InviteLink.parse("https://example.org/miisiij/i/abc"),
                       InviteLink(server: "https://example.org/miisiij", code: "abc", inviterUserID: nil))
    }

    func testSchemeInviteLink() {
        XCTAssertEqual(InviteLink.parse("miisiij://i/abc123?server=chat.example.org#u42"),
                       InviteLink(server: "chat.example.org", code: "abc123", inviterUserID: "u42"))
        XCTAssertEqual(InviteLink.parse("miisiij://i/abc123?server=127.0.0.1:7500"),
                       InviteLink(server: "127.0.0.1:7500", code: "abc123", inviterUserID: nil))
    }

    func testBadLinks() {
        XCTAssertNil(InviteLink.parse("miisiij://i/abc123"))            // no server
        XCTAssertNil(InviteLink.parse("miisiij://x/abc?server=a.b"))    // wrong host
        XCTAssertNil(InviteLink.parse("https://example.org/about"))     // no /i/
        XCTAssertNil(InviteLink.parse("https://example.org/i/"))        // no code
        XCTAssertNil(InviteLink.parse("ftp://example.org/i/abc"))
        XCTAssertNil(InviteLink.parse(""))
    }

    func testServerAddressNormalisation() {
        XCTAssertEqual(try ServerAddress.normalize("chat.example.org/", allowInsecure: false).get(), "https://chat.example.org")
        XCTAssertEqual(try ServerAddress.normalize(" https://x.org:8443 ", allowInsecure: false).get(), "https://x.org:8443")
        XCTAssertThrowsError(try ServerAddress.normalize("http://127.0.0.1:7500", allowInsecure: false).get())
        XCTAssertEqual(try ServerAddress.normalize("http://127.0.0.1:7500", allowInsecure: true).get(), "http://127.0.0.1:7500")
        XCTAssertThrowsError(try ServerAddress.normalize("   ", allowInsecure: true).get())
    }

    // MARK: Small helpers

    func testSafetyNumberGroups() {
        let digits = (0..<60).map { String($0 % 10) }.joined()
        let groups = SafetyNumberFormat.groups(digits)
        XCTAssertEqual(groups.count, 12)
        XCTAssertTrue(groups.allSatisfy { $0.count == 5 })
        XCTAssertEqual(SafetyNumberFormat.groups("12345 67890"), ["12345", "67890"])
    }

    func testDeliveryState() {
        var message = MessageView(id: "m", convID: "c", mine: true, ts: 1, text: "x", state: "sent")
        XCTAssertEqual(DeliveryState.of(message, otherMemberCount: 1), .sent)
        message.deliveredTo = ["u1"]
        XCTAssertEqual(DeliveryState.of(message, otherMemberCount: 1), .delivered)
        message.readBy = ["u1"]
        XCTAssertEqual(DeliveryState.of(message, otherMemberCount: 1), .read)
        XCTAssertEqual(DeliveryState.of(message, otherMemberCount: 2), .sent)   // one of two people
        message.deliveredTo = ["u1", "u2"]
        XCTAssertEqual(DeliveryState.of(message, otherMemberCount: 2), .delivered)
        message.state = "failed"
        XCTAssertEqual(DeliveryState.of(message, otherMemberCount: 1), .failed)
    }

    func testReactionSummary() {
        let summary = Reactions.summary(["u1": ["👍"], "u2": ["👍", "❤️"], "me": ["❤️"]], myUserID: "me")
        XCTAssertEqual(summary.map(\.emoji), ["👍", "❤️"])
        XCTAssertEqual(summary.map(\.count), [2, 2])
        XCTAssertEqual(summary.map(\.mine), [false, true])
    }

    func testPreviewLines() {
        let voice = Attachment(blobID: "b", key: "k", sha256: "s", size: 1, mime: "audio/mp4", voice: true)
        XCTAssertEqual(MessagePreview.line(for: MessageView(id: "1", convID: "c", ts: 1, attachments: [voice]), myUserID: nil),
                       "Voice message")
        XCTAssertEqual(MessagePreview.line(for: MessageView(id: "1", convID: "c", mine: true, ts: 1, text: "hi"), myUserID: nil),
                       "You: hi")
        XCTAssertEqual(MessagePreview.line(for: nil, myUserID: nil), "No messages yet.")
    }

    func testNotificationContentRespectsPreviews() {
        let message = MessageView(id: "1", convID: "c", sender: "u1", senderName: "Mira", ts: 1, text: "secret plan")
        let shown = MessageNotifier.content(for: message, conversation: nil, previews: true, myUserID: "me")
        XCTAssertEqual(shown.title, "Mira")
        XCTAssertEqual(shown.body, "secret plan")
        let hidden = MessageNotifier.content(for: message, conversation: nil, previews: false, myUserID: "me")
        XCTAssertEqual(hidden.body, "New message")
        XCTAssertFalse(hidden.title.contains("Mira"))
        XCTAssertFalse(hidden.body.contains("secret"))
    }

    // MARK: Engine answers

    func testEngineResponseParsing() throws {
        let ok = EngineResponse.parse(#"{"ok":{"id":"m1"},"events":[{"t":"msg_added","conv_id":"c","id":"m1"},{"t":"brand_new"}],"pending":true}"#)
        XCTAssertTrue(ok.pending)
        XCTAssertEqual(ok.events, [.msgAdded(convID: "c", id: "m1"), .unknown("brand_new")])
        XCTAssertEqual(try EngineResponse.decode(SentMessage.self, from: ok.result.get()).id, "m1")

        let err = EngineResponse.parse(#"{"err":{"code":"network","message":"no route"},"events":[],"pending":false}"#)
        XCTAssertFalse(err.pending)
        guard case .failure(let error) = err.result else { return XCTFail("expected an error") }
        XCTAssertEqual(error.code, "network")

        let null = EngineResponse.parse(#"{"ok":null,"events":[]}"#)
        XCTAssertFalse(null.pending)
        XCTAssertNil(try EngineResponse.decode(Account?.self, from: null.result.get()))
        _ = try EngineResponse.decode(Nothing.self, from: null.result.get())

        let garbage = EngineResponse.parse("not json")
        if case .success = garbage.result { XCTFail("garbage must not parse") }
    }

    func testCallViewKeepsKeyAsText() throws {
        let json = #"{"call_id":"k1","conv_id":"c","video":true,"key":"AbC-_xyz","key_index":3,"from_user":"u1","started_ts":5,"phase":"ringing","ended":null,"joined":false}"#
        let view = try JSONDecoder().decode(CallView.self, from: Data(json.utf8))
        XCTAssertEqual(view.key, "AbC-_xyz")
        XCTAssertEqual(view.keyIndex, 3)
        XCTAssertNil(view.url)
    }

    func testLanes() {
        for method in ["msg.send", "msg.list", "sync.push", "conv.mark_read", "contacts.get", "sync.ws"] {
            XCTAssertTrue(EngineHost.isInstant(method), method)
        }
        for method in ["sync.flush", "sync.run", "sync.tick", "call.start", "users.lookup", "devices.list", "link.poll", "conv.create_direct"] {
            XCTAssertFalse(EngineHost.isInstant(method), method)
        }
    }

    func testFlushCoalescing() {
        let state = FlushState()
        XCTAssertTrue(state.request())          // starts a flush
        XCTAssertFalse(state.request())         // one waiting
        XCTAssertFalse(state.request())         // still only one waiting
        XCTAssertTrue(state.finishedOneShouldRunAgain())   // runs the waiting one
        XCTAssertFalse(state.finishedOneShouldRunAgain())  // done
        XCTAssertTrue(state.request())          // a new request starts again
    }

    func testBackoff() {
        var seconds = 1
        var seen: [Int] = []
        for _ in 0..<7 { seen.append(seconds); seconds = SyncLoop.nextBackoff(after: seconds) }
        XCTAssertEqual(seen, [1, 2, 4, 8, 16, 30, 30])
    }
}
