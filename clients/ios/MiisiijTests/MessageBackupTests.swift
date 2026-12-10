import XCTest
@testable import Miisiij

/// Message backup: what the screen shows in each state, the words, the due check that decides
/// whether to back up, and when the daily background run is asked for.
final class MessageBackupTests: XCTestCase {
    private let notice = "Miisiij keeps an encrypted copy of your messages on your family's server. Your devices and your recovery kit can open it. Anyone who gets your recovery kit could read it too."

    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }()
    private let locale = Locale(identifier: "en_US")

    /// 2026-12-10 at 3:10 AM, Pacific time.
    private var threeTen: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 3, minute: 10))!
    }
    private var noon: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 12))!
    }

    private func info(keeps bytes: Int64?) -> ServerInfo {
        ServerInfo(name: "miisiij", protocol: 1, version: nil, maxBlobBytes: nil, callsEnabled: true, push: nil,
                   openSignup: false, maxArchiveBytes: bytes)
    }

    /// The system's time format puts a narrow no-break space before AM; compare with a plain one.
    private func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private func millis(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    private func state(_ server: ServerInfo?, _ status: ArchiveStatus?,
                       _ attempt: BackupScreenState.Attempt = .none) -> BackupScreenState {
        BackupScreenState.make(serverInfo: server, status: status, attempt: attempt, now: noon, calendar: calendar, locale: locale)
    }

    // MARK: Decoding

    func testStatusDecodesTheEnginesExample() throws {
        let json = #"{"enabled": true, "last_success": null, "size": 0, "last_error": null, "due": true, "notice": "N"}"#
        let status = try JSONDecoder().decode(ArchiveStatus.self, from: Data(json.utf8))
        XCTAssertTrue(status.enabled)
        XCTAssertNil(status.lastSuccess)
        XCTAssertTrue(status.due)
        XCTAssertEqual(status.notice, "N")
    }

    func testServerInfoArchiveCap() throws {
        let with = try JSONDecoder().decode(ServerInfo.self, from: Data(#"{"name":"m","max_archive_bytes":67108864}"#.utf8))
        XCTAssertTrue(with.keepsMessageBackups)
        let zero = try JSONDecoder().decode(ServerInfo.self, from: Data(#"{"name":"m","max_archive_bytes":0}"#.utf8))
        XCTAssertFalse(zero.keepsMessageBackups)
        let older = try JSONDecoder().decode(ServerInfo.self, from: Data(#"{"name":"m","protocol":1}"#.utf8))
        XCTAssertFalse(older.keepsMessageBackups, "an older server leaves the field out, which means no backups")
    }

    func testRestoreAndRestoredFlagDecode() throws {
        let restore = try JSONDecoder().decode(ArchiveRestore.self, from: Data(#"{"found": true, "conversations": 2, "messages": 4, "already_present": 0}"#.utf8))
        XCTAssertEqual(restore, ArchiveRestore(found: true, conversations: 2, messages: 4, alreadyPresent: 0))
        let conv = try JSONDecoder().decode(ConversationView.self, from: Data(#"{"id":"c1","kind":"direct","left":true,"restored":true}"#.utf8))
        XCTAssertTrue(conv.restored)
        XCTAssertFalse(BlockRules.canSend(in: conv), "a restored conversation cannot be written to")
        let plain = try JSONDecoder().decode(ConversationView.self, from: Data(#"{"id":"c2"}"#.utf8))
        XCTAssertFalse(plain.restored)
    }

    func testArchiveReadsAreOnTheInstantLane() {
        XCTAssertTrue(EngineHost.isInstant("archive.status"))
        XCTAssertTrue(EngineHost.isInstant("archive.due"))
        XCTAssertFalse(EngineHost.isInstant("archive.set_enabled"))
        XCTAssertFalse(EngineHost.isInstant("archive.backup_now"))
        XCTAssertFalse(EngineHost.isInstant("archive.restore"))
    }

    // MARK: Screen states

    func testLoadingUntilTheStatusIsRead() {
        XCTAssertEqual(state(info(keeps: 64), nil), .loading)
        XCTAssertFalse(BackupScreenState.loading.switchIsEnabled)
    }

    func testOff() {
        let s = state(info(keeps: 64 << 20), ArchiveStatus(enabled: false, notice: notice))
        XCTAssertEqual(s, .off(note: nil))
        XCTAssertFalse(s.switchIsOn)
        XCTAssertTrue(s.switchIsEnabled)
    }

    func testOnShowsTheNoticeAndTheLastBackup() {
        let status = ArchiveStatus(enabled: true, lastSuccess: millis(threeTen), size: 65_571, notice: notice)
        let s = state(info(keeps: 64 << 20), status)
        guard case .on(let shownNotice, let last, let error) = s else { return XCTFail("\(s)") }
        XCTAssertEqual(shownNotice, notice)
        XCTAssertEqual(plain(last), "Last backed up today at 3:10 AM. The copy on the server is 66 KB.")
        XCTAssertNil(error)
        XCTAssertTrue(s.switchIsOn)
    }

    func testOnBeforeTheFirstBackup() {
        let s = state(info(keeps: 64 << 20), ArchiveStatus(enabled: true, notice: notice))
        XCTAssertEqual(s, .on(notice: notice, lastBackup: "Not backed up yet.", error: nil))
    }

    func testNeedsKitShowsTheEnginesSentence() {
        let refusal = EngineError(code: "archive_needs_kit", message: "Make a recovery kit first, so a new phone can open your backup.")
        let s = state(info(keeps: 64), ArchiveStatus(enabled: false, notice: notice), .enableFailed(refusal))
        XCTAssertEqual(s, .needsKit(message: "Make a recovery kit first, so a new phone can open your backup."))
        XCTAssertFalse(s.switchIsOn)
        XCTAssertTrue(s.switchIsEnabled, "the person can try again after making a kit")
    }

    func testServerThatKeepsNone() {
        for server in [info(keeps: 0), info(keeps: nil)] {
            let s = state(server, ArchiveStatus(enabled: false, notice: notice))
            XCTAssertEqual(s, .serverKeepsNone)
            XCTAssertFalse(s.switchIsEnabled)
        }
        // An older server that did not report its cap, and then refused.
        let refusal = EngineError(code: "archive_unavailable", message: "This server does not keep message backups. Ask the person who runs it to turn them on.")
        XCTAssertEqual(state(nil, ArchiveStatus(enabled: false), .enableFailed(refusal)), .serverKeepsNone)
        // Still on from before: the switch stays usable so the person can turn it off.
        guard case .on = state(info(keeps: 0), ArchiveStatus(enabled: true, notice: notice)) else { return XCTFail() }
    }

    func testTheLastErrorIsTheEnginesSentence() {
        let status = ArchiveStatus(enabled: true, lastSuccess: millis(threeTen), size: 100,
                                   lastError: "Your messages are too large to back up on this server, which keeps backups of up to 67.1 MB. Ask the person who runs it to raise the limit.",
                                   notice: notice)
        guard case .on(_, _, let error) = state(info(keeps: 64), status) else { return XCTFail() }
        XCTAssertEqual(error, status.lastError)
        // Back up now failed and the status had nothing recorded: the engine's archive sentence.
        let failed = EngineError(code: "archive_too_large", message: "Your messages are too large to back up on this server, which keeps backups of up to 1 MB. Ask the person who runs it to raise the limit.")
        guard case .on(_, _, let shown) = state(info(keeps: 64), ArchiveStatus(enabled: true, notice: notice), .backupFailed(failed)) else { return XCTFail() }
        XCTAssertEqual(shown, failed.message)
    }

    func testTurningOffWhileOfflineSaysTheRemovalWaits() {
        let engineSentence = "Backups are off on this device. The copy on the server will be removed when the network is back."
        let s = state(info(keeps: 64), ArchiveStatus(enabled: false, notice: notice),
                      .disableFailed(EngineError(code: "network", message: engineSentence)))
        XCTAssertEqual(s, .off(note: engineSentence))
    }

    func testTurningOnWhileOffline() {
        let s = state(info(keeps: 64), ArchiveStatus(enabled: false), .enableFailed(EngineError(code: "network", message: "connection refused")))
        XCTAssertEqual(s, .off(note: BackupWording.enableOffline))
    }

    // MARK: Words

    func testRowSubtitles() {
        let at = { (status: ArchiveStatus?, keeps: Bool?) in
            BackupWording.rowSubtitle(status: status, serverKeeps: keeps, now: self.noon, calendar: self.calendar, locale: self.locale)
                .map(self.plain)
        }
        XCTAssertEqual(at(ArchiveStatus(enabled: false), true), "Off")
        XCTAssertEqual(at(ArchiveStatus(enabled: true), true), "On, not backed up yet")
        XCTAssertEqual(at(ArchiveStatus(enabled: true, lastSuccess: millis(threeTen)), true), "Last backed up today at 3:10 AM")
        XCTAssertEqual(at(ArchiveStatus(enabled: false), false), "This server does not keep message backups.")
        XCTAssertEqual(at(nil, false), "This server does not keep message backups.")
        XCTAssertNil(at(nil, true))
    }

    func testWhenSaysYesterdayAndOlderDays() {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: threeTen)!
        XCTAssertEqual(plain(BackupWording.when(yesterday, now: noon, calendar: calendar, locale: locale)), "yesterday at 3:10 AM")
        let older = calendar.date(byAdding: .day, value: -5, to: threeTen)!
        XCTAssertEqual(plain(BackupWording.when(older, now: noon, calendar: calendar, locale: locale)), "on December 5 at 3:10 AM")
    }

    func testRestoreResults() {
        let found = BackupWording.restoreResult(ArchiveRestore(found: true, conversations: 3, messages: 120, alreadyPresent: 0))
        XCTAssertEqual(found.title, "Your messages are back")
        XCTAssertTrue(found.body.hasPrefix("Restored 120 messages in 3 conversations."))
        let one = BackupWording.restoreResult(ArchiveRestore(found: true, conversations: 1, messages: 1, alreadyPresent: 0))
        XCTAssertTrue(one.body.hasPrefix("Restored 1 message in 1 conversation."))
        let none = BackupWording.restoreResult(ArchiveRestore(found: false, conversations: 0, messages: 0, alreadyPresent: 0))
        XCTAssertTrue(none.body.hasPrefix("There was no message backup for this account"))
    }

    func testScheduleWordingIsHonestAboutIOS() {
        XCTAssertTrue(BackupWording.schedule.contains("about once a day, usually overnight"))
        XCTAssertFalse(BackupWording.schedule.lowercased().contains("every night"))
    }

    func testEverySentenceIsPlain() {
        var texts = [BackupWording.switchTitle, BackupWording.rowTitle, BackupWording.serverKeepsNone, BackupWording.turnOffTitle,
                     BackupWording.turnOffMessage, BackupWording.turnOffButton, BackupWording.offExplainer, BackupWording.schedule,
                     BackupWording.notBackedUpYet, BackupWording.enableOffline, BackupWording.removalWaits, BackupWording.kitButton,
                     BackupWording.backUpNow, BackupWording.restoredLine]
        for r in [ArchiveRestore(found: true, conversations: 2, messages: 4, alreadyPresent: 0),
                  ArchiveRestore(found: true, conversations: 0, messages: 0, alreadyPresent: 0),
                  ArchiveRestore(found: false, conversations: 0, messages: 0, alreadyPresent: 0)] {
            let words = BackupWording.restoreResult(r)
            texts += [words.title, words.body]
        }
        for text in texts {
            XCTAssertFalse(text.contains("!"), text)
            XCTAssertFalse(text.contains("\u{2014}"), text)
            XCTAssertFalse(text.contains("\u{2013}"), text)
        }
        XCTAssertEqual(BackupWording.restoredLine, "You'll be back in this conversation when someone in it opens Miisiij.")
        XCTAssertEqual(BackupWording.turnOffMessage, "This removes the copy on the server.")
    }

    // MARK: The due check

    @MainActor
    func testNotDueNeverBacksUp() async {
        let engine = FakeBackupEngine(due: false)
        let outcome = await BackupRunner().runIfDue(engine)
        XCTAssertEqual(outcome, .notDue)
        XCTAssertEqual(engine.dueCalls, 1)
        XCTAssertEqual(engine.backupCalls, 0)
    }

    @MainActor
    func testDueBacksUpExactlyOnce() async {
        let engine = FakeBackupEngine(due: true)
        let outcome = await BackupRunner().runIfDue(engine)
        XCTAssertEqual(outcome, .backedUp(FakeBackupEngine.done))
        XCTAssertEqual(engine.backupCalls, 1)
    }

    @MainActor
    func testAFailureIsNotRetriedInALoop() async {
        let engine = FakeBackupEngine(due: true, fail: EngineError(code: "network", message: "down"))
        let outcome = await BackupRunner().runIfDue(engine)
        XCTAssertEqual(outcome, .failed(EngineError(code: "network", message: "down")))
        XCTAssertEqual(engine.dueCalls, 1)
        XCTAssertEqual(engine.backupCalls, 1, "one try; the next due check tries again")
    }

    @MainActor
    func testOverlappingRunsCollapse() async {
        let engine = FakeBackupEngine(due: true, delay: .milliseconds(200))
        let runner = BackupRunner()
        async let first = runner.runIfDue(engine)
        try? await Task.sleep(for: .milliseconds(20))
        let second = await runner.runIfDue(engine)
        let firstOutcome = await first
        XCTAssertEqual(second, .busy)
        XCTAssertEqual(firstOutcome, .backedUp(FakeBackupEngine.done))
        XCTAssertEqual(engine.backupCalls, 1)
    }

    // MARK: The daily background run

    func testBackgroundRunIsAskedForAboutADayAfterTheLastBackup() {
        let now = noon
        let last = now.addingTimeInterval(-3600)
        XCTAssertEqual(BackupBackgroundTask.earliestBegin(lastSuccess: last, now: now), last.addingTimeInterval(20 * 3600))
        // Overdue, or never backed up: soon, but not at once.
        XCTAssertEqual(BackupBackgroundTask.earliestBegin(lastSuccess: now.addingTimeInterval(-3 * 86400), now: now),
                       now.addingTimeInterval(15 * 60))
        XCTAssertEqual(BackupBackgroundTask.earliestBegin(lastSuccess: nil, now: now), now.addingTimeInterval(15 * 60))
    }

    func testBackgroundRequestNeedsNetworkNotPower() {
        let request = BackupBackgroundTask.request(lastSuccess: nil, now: noon)
        XCTAssertEqual(request.identifier, "com.themildlyusefulcompany.miisiij.message-backup")
        XCTAssertTrue(request.requiresNetworkConnectivity)
        XCTAssertFalse(request.requiresExternalPower)
    }

    func testInfoPlistPermitsTheTaskAndItsMode() {
        let info = Bundle.main.infoDictionary ?? [:]
        let ids = info["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? []
        XCTAssertTrue(ids.contains(BackupBackgroundTask.identifier))
        let modes = info["UIBackgroundModes"] as? [String] ?? []
        XCTAssertTrue(modes.contains("processing"))
        XCTAssertTrue(BackupBackgroundTask.identifier.hasPrefix(Bundle.main.bundleIdentifier ?? "missing"))
    }
}

/// A stand-in for the engine's two backup calls, counting how often each is made.
final class FakeBackupEngine: BackupEngine, @unchecked Sendable {
    static let done = ArchiveBackup(uploaded: true, message: "Backed up.", size: 65_571, conversations: 2, messages: 4)

    private let lock = NSLock()
    private let due: Bool
    private let fail: EngineError?
    private let delay: Duration
    private var _dueCalls = 0
    private var _backupCalls = 0

    init(due: Bool, fail: EngineError? = nil, delay: Duration = .zero) {
        self.due = due
        self.fail = fail
        self.delay = delay
    }

    var dueCalls: Int { lock.withLock { _dueCalls } }
    var backupCalls: Int { lock.withLock { _backupCalls } }

    func archiveDue() async throws -> Bool {
        lock.withLock { _dueCalls += 1 }
        return due
    }

    func archiveBackupNow() async throws -> ArchiveBackup {
        lock.withLock { _backupCalls += 1 }
        if delay > .zero { try await Task.sleep(for: delay) }
        if let fail { throw fail }
        return Self.done
    }
}
