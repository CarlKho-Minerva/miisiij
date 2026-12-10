import BackgroundTasks
import Foundation

// Message backup (the engine's archive.* methods): the words the screens show, what the backup
// screen looks like in each state, when to back up, and the daily background task. The wording and
// the state are pure, so they are unit-tested in MiisiijTests/MessageBackupTests.swift.

// MARK: - Words

enum BackupWording {
    static let switchTitle = "Back up my messages"
    static let rowTitle = "Message backup"
    static let serverKeepsNone = "This server does not keep message backups."
    static let turnOffTitle = "Turn off message backup?"
    static let turnOffMessage = "This removes the copy on the server."
    static let turnOffButton = "Turn off and remove the copy"
    static let offExplainer = "When this is on, Miisiij keeps an encrypted copy of your messages on your family's server. If you lose this iPhone, your recovery kit brings them back on a new one."
    static let schedule = "Miisiij backs up about once a day, usually overnight, when iOS lets it run in the background. It also backs up when you open Miisiij and the last backup is more than a day old. Photos and files are not in the backup."
    static let notBackedUpYet = "Not backed up yet."
    static let enableOffline = "Miisiij could not reach the server, so backup is still off. Try again when you are online."
    static let removalWaits = "Backups are off on this iPhone. The copy on the server will be removed when the network is back."
    static let kitButton = "Make a recovery kit"
    static let backUpNow = "Back up now"
    static let restoredLine = "You'll be back in this conversation when someone in it opens Miisiij."

    /// "today at 3:10 AM", "yesterday at 3:10 AM", or "on 8 December at 3:10 AM".
    static func when(_ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let time = DateFormatter()
        time.locale = locale
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.dateStyle = .none
        time.timeStyle = .short
        let clock = time.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(clock)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday at \(clock)"
        }
        let day = DateFormatter()
        day.locale = locale
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        day.setLocalizedDateFormatFromTemplate(sameYear ? "dMMMM" : "dMMMMyyyy")
        return "on \(day.string(from: date)) at \(clock)"
    }

    /// "66 KB", in the units the Files app uses.
    static func size(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }

    /// The subtitle of the Settings row.
    static func rowSubtitle(status: ArchiveStatus?, serverKeeps: Bool?, now: Date = Date(),
                            calendar: Calendar = .current, locale: Locale = .current) -> String? {
        if serverKeeps == false, status?.enabled != true { return serverKeepsNone }
        guard let status else { return nil }
        guard status.enabled else { return "Off" }
        guard let last = status.lastSuccessDate else { return "On, not backed up yet" }
        return "Last backed up " + when(last, now: now, calendar: calendar, locale: locale)
    }

    /// "Last backed up today at 3:10 AM. The copy on the server is 66 KB."
    static func lastBackup(_ status: ArchiveStatus, now: Date = Date(), calendar: Calendar = .current,
                           locale: Locale = .current) -> String {
        guard let last = status.lastSuccessDate else { return notBackedUpYet }
        var sentence = "Last backed up \(when(last, now: now, calendar: calendar, locale: locale))."
        if status.size > 0 { sentence += " The copy on the server is \(size(status.size))." }
        return sentence
    }

    /// What `archive.restore` brought back, in one or two sentences.
    static func restoreResult(_ result: ArchiveRestore) -> (title: String, body: String) {
        guard result.found else {
            return ("Your account is back",
                    "There was no message backup for this account, so earlier messages do not come back. Your conversations return as the people in them open Miisiij.")
        }
        guard result.messages > 0 else {
            return ("Your account is back", "Your message backup was found, but it held no messages.")
        }
        let messages = result.messages == 1 ? "1 message" : "\(result.messages) messages"
        let conversations = result.conversations == 1 ? "1 conversation" : "\(result.conversations) conversations"
        return ("Your messages are back",
                "Restored \(messages) in \(conversations). You can read them now. You'll be back in each conversation when someone in it opens Miisiij.")
    }

    /// The sentence for a failed archive call: the engine's own sentence for its archive codes,
    /// the usual host sentence for everything else.
    static func sentence(for error: Error) -> String {
        guard let engine = error as? EngineError else { return error.localizedDescription }
        if engine.code.hasPrefix("archive_"), !engine.message.isEmpty { return engine.message }
        return engine.sentence
    }
}

// MARK: - The screen

/// What the message backup screen shows. Built from the server's answer, the engine's status and
/// the last thing the person tried.
enum BackupScreenState: Equatable {
    case loading
    /// The server keeps no backups: the switch is disabled with one sentence.
    case serverKeepsNone
    /// Backups are off. `note` is a sentence about the last attempt (still waiting to remove the
    /// server copy, or why turning it on did not work).
    case off(note: String?)
    /// Turning it on was refused until there is a recovery kit; `message` is the engine's sentence.
    case needsKit(message: String)
    case on(notice: String, lastBackup: String, error: String?)

    /// What the person last tried, and how it went.
    enum Attempt: Equatable {
        case none
        case enableFailed(EngineError)
        case disableFailed(EngineError)
        case backupFailed(EngineError)
    }

    static func make(serverInfo: ServerInfo?, status: ArchiveStatus?, attempt: Attempt, now: Date = Date(),
                     calendar: Calendar = .current, locale: Locale = .current) -> BackupScreenState {
        guard let status else { return .loading }
        if case .enableFailed(let error) = attempt, error.code == "archive_needs_kit" {
            return .needsKit(message: error.message.isEmpty ? "Make a recovery kit first, so a new phone can open your backup." : error.message)
        }
        if status.enabled {
            var error = status.lastError
            if case .backupFailed(let failure) = attempt { error = status.lastError ?? BackupWording.sentence(for: failure) }
            if case .disableFailed(let failure) = attempt { error = BackupWording.sentence(for: failure) }
            return .on(notice: status.notice, lastBackup: BackupWording.lastBackup(status, now: now, calendar: calendar, locale: locale),
                       error: error)
        }
        if let serverInfo, !serverInfo.keepsMessageBackups { return .serverKeepsNone }
        switch attempt {
        case .enableFailed(let error) where error.code == "archive_unavailable":
            return .serverKeepsNone
        case .enableFailed(let error):
            return .off(note: error.code == "network" ? BackupWording.enableOffline : BackupWording.sentence(for: error))
        case .disableFailed(let error) where error.code == "network":
            // The switch is off here; the server copy goes when the network is back.
            return .off(note: error.message.isEmpty ? BackupWording.removalWaits : error.message)
        case .disableFailed(let error):
            return .off(note: BackupWording.sentence(for: error))
        case .none, .backupFailed:
            return .off(note: nil)
        }
    }

    var switchIsOn: Bool { if case .on = self { return true } else { return false } }
    var switchIsEnabled: Bool { self != .loading && self != .serverKeepsNone }
}

// MARK: - When to back up

/// The two engine calls a backup run needs. The engine host is the real one; tests use a fake.
protocol BackupEngine: AnyObject, Sendable {
    func archiveDue() async throws -> Bool
    func archiveBackupNow() async throws -> ArchiveBackup
}

extension EngineHost: BackupEngine {
    func archiveDue() async throws -> Bool { try await call("archive.due", as: ArchiveDue.self).due }
    func archiveBackupNow() async throws -> ArchiveBackup { try await call("archive.backup_now", as: ArchiveBackup.self) }
}

/// One due check, and at most one backup when the engine says one is due. Never loops: a failure is
/// recorded by the engine in `last_error`, and the next due check (the next return to the
/// foreground, or the next background run) tries again.
@MainActor
final class BackupRunner {
    enum Outcome: Equatable {
        case notDue
        case backedUp(ArchiveBackup)
        case failed(EngineError)
        /// Another run was already going.
        case busy
    }

    private(set) var running = false

    func runIfDue(_ engine: BackupEngine) async -> Outcome {
        guard !running else { return .busy }
        running = true
        defer { running = false }
        do {
            guard try await engine.archiveDue() else { return .notDue }
            return .backedUp(try await engine.archiveBackupNow())
        } catch let error as EngineError {
            return .failed(error)
        } catch {
            return .failed(EngineError.host(error.localizedDescription))
        }
    }
}

// MARK: - The daily background task

enum BackupBackgroundTask {
    /// Listed in Info.plist under BGTaskSchedulerPermittedIdentifiers.
    static let identifier = "com.themildlyusefulcompany.miisiij.message-backup"
    /// `archive.due` turns true 20 hours after the last success.
    static let dueAfter: TimeInterval = 20 * 3600
    /// The soonest a background run is asked for.
    static let minimumDelay: TimeInterval = 15 * 60

    /// When to ask iOS for the next run: about a day after the last backup, never sooner than a
    /// quarter of an hour from now. iOS decides when it really runs.
    static func earliestBegin(lastSuccess: Date?, now: Date = Date()) -> Date {
        let next = lastSuccess.map { $0.addingTimeInterval(dueAfter) } ?? now
        return max(next, now.addingTimeInterval(minimumDelay))
    }

    /// A processing task that needs the network and not external power.
    static func request(lastSuccess: Date?, now: Date = Date()) -> BGProcessingTaskRequest {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = earliestBegin(lastSuccess: lastSuccess, now: now)
        return request
    }

    /// Asks iOS for the next run, replacing any earlier request.
    static func schedule(lastSuccess: Date?) {
        do {
            try BGTaskScheduler.shared.submit(request(lastSuccess: lastSuccess))
        } catch {
            // The simulator and some states (Background App Refresh turned off) refuse requests.
            // The foreground check still backs up whenever one is due.
        }
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    /// Registers the handler. Called once, before the app finishes launching.
    @MainActor
    static func register(run: @escaping @MainActor () async -> Bool) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            let box = TaskBox(task)
            let work = Task { @MainActor in
                let ok = await run()
                box.complete(ok)
            }
            task.expirationHandler = {
                work.cancel()
                box.complete(false)
            }
        }
    }

    /// Completes a background task exactly once, from whichever side finishes first.
    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: BGTask?

        init(_ task: BGTask) { self.task = task }

        func complete(_ success: Bool) {
            lock.lock()
            let pending = task
            task = nil
            lock.unlock()
            pending?.setTaskCompleted(success: success)
        }
    }
}
