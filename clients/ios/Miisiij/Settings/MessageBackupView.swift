import SwiftUI

/// Settings, Message backup: one switch, the engine's notice while it is on, the last backup in
/// plain words, Back up now, and the last error as the engine gives it.
struct MessageBackupView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    @State private var attempt: BackupScreenState.Attempt = .none
    @State private var busy = false
    @State private var confirmOff = false
    /// Turning it on waited for a recovery kit; try again when the person comes back here.
    @State private var retryAfterKit = false
    /// "Backed up." or "Nothing has changed since the last backup." after Back up now.
    @State private var result: String?

    private var state: BackupScreenState {
        BackupScreenState.make(serverInfo: model.serverInfo, status: model.backupStatus, attempt: attempt)
    }

    var body: some View {
        let state = state
        MiiForm {
            Section {
                Toggle(BackupWording.switchTitle, isOn: Binding(
                    get: { state.switchIsOn },
                    set: { on in
                        if on { Task { await enable() } } else { confirmOff = true }
                    }))
                    .tint(Theme.Signal.good)
                    .disabled(!state.switchIsEnabled || busy)
                if busy {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Please wait")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            } footer: {
                switch state {
                case .on(let notice, _, _): Text(notice)
                case .serverKeepsNone: Text(BackupWording.serverKeepsNone)
                case .loading: EmptyView()
                case .off, .needsKit: Text(BackupWording.offExplainer)
                }
            }

            switch state {
            case .needsKit(let message):
                Section {
                    Text(message)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(BackupWording.kitButton) {
                        retryAfterKit = true
                        router.open(.recoveryKit)
                    }
                }
            case .off(let note?):
                Section { FormError(message: note) }
            case .on(_, let lastBackup, let error):
                Section {
                    Text(lastBackup)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(BackupWording.backUpNow) { Task { await backUpNow() } }
                        .disabled(busy)
                    if let result {
                        Text(result)
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Signal.good)
                    }
                    FormError(message: error)
                } header: {
                    Text("Last backup")
                } footer: {
                    Text(BackupWording.schedule)
                }
            default:
                EmptyView()
            }
        }
        .navigationTitle(BackupWording.rowTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await model.refreshBackupStatus()
            await model.refreshServerInfo()
        }
        .onAppear {
            // Back from the recovery kit screen: try turning it on again, once.
            if retryAfterKit {
                retryAfterKit = false
                Task { await enable() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refreshBackupStatus() } }
        }
        .confirmationDialog(BackupWording.turnOffTitle, isPresented: $confirmOff, titleVisibility: .visible) {
            Button(BackupWording.turnOffButton, role: .destructive) { Task { await disable() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(BackupWording.turnOffMessage)
        }
    }

    private func enable() async {
        guard !busy else { return }
        busy = true
        result = nil
        defer { busy = false }
        do {
            try await model.setBackup(on: true)
            attempt = .none
        } catch let error as EngineError {
            attempt = .enableFailed(error)
        } catch {
            attempt = .enableFailed(.host(error.localizedDescription))
        }
    }

    private func disable() async {
        guard !busy else { return }
        busy = true
        result = nil
        defer { busy = false }
        do {
            try await model.setBackup(on: false)
            attempt = .none
        } catch let error as EngineError {
            attempt = .disableFailed(error)
        } catch {
            attempt = .disableFailed(.host(error.localizedDescription))
        }
    }

    private func backUpNow() async {
        guard !busy else { return }
        busy = true
        result = nil
        defer { busy = false }
        do {
            let done = try await model.backUpNow()
            attempt = .none
            result = done.message.isEmpty ? "Backed up." : done.message
        } catch let error as EngineError {
            attempt = .backupFailed(error)
        } catch {
            attempt = .backupFailed(.host(error.localizedDescription))
        }
        await model.refreshBackupStatus()
    }
}
