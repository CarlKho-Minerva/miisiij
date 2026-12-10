import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(AudioRouteManager.self) private var audio

    @State private var confirmSignOut = false
    @State private var confirmDelete = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        MiiList {
            if let account = model.account {
                Section {
                    NavigationLink(value: AppDestination.profile) {
                        HStack(spacing: 14) {
                            Avatar(seed: account.userID, name: account.displayName.isEmpty ? account.username : account.displayName, size: 56)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.displayName.isEmpty ? account.username : account.displayName)
                                    .font(Theme.Font.bodyEmphasis)
                                    .foregroundStyle(Theme.Ink.primary)
                                Text(account.username)
                                    .font(Theme.Font.secondary)
                                    .foregroundStyle(Theme.Ink.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityHint("Opens your profile.")
                    }
                }
                .listRowBackground(Theme.Fill.card)
            }

            Section {
                row(.audioVideo, "Audio and video", "The Audio Lab and the setup calls use.", "waveform")
                row(.notificationSettings, "Notifications", nil, "bell")
                row(.privacy, "Privacy and security", "Safety numbers, recovery kit and read receipts.", "lock")
                backupRow
                row(.linkedDevices, "Linked devices", nil, "laptopcomputer.and.iphone")
            }
            .listRowBackground(Theme.Fill.card)

            Section {
                row(.assistants, "Assistants (off)", "Optional helpers that run only on this iPhone.", "sparkles")
                row(.diagnostics, "Diagnostics", "Technical records of recent calls, kept on this iPhone.", "stethoscope")
                row(.about, "About", nil, "info.circle")
            }
            .listRowBackground(Theme.Fill.card)

            Section {
                Button("Sign out of this iPhone") { confirmSignOut = true }
                    .foregroundStyle(Theme.Signal.bad)
                    .disabled(busy)
                Button("Delete my account") { confirmDelete = true }
                    .foregroundStyle(Theme.Signal.bad)
                    .disabled(busy)
            }
            .listRowBackground(Theme.Fill.card)
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.large)
        // A running Audio Lab releases the microphone when you come back here.
        .onAppear { audio.stop() }
        .confirmationDialog("Sign out of this iPhone?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out and erase this iPhone", role: .destructive) {
                run { try await model.signOut() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This erases Miisiij's messages and keys from this iPhone. Your account and your other devices keep working. To free this iPhone's place on your account, remove it from Linked devices on another device.")
        }
        .confirmationDialog("Delete your account?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete my account", role: .destructive) {
                run { try await model.deleteAccount() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes your account on the server and erases this iPhone. People can no longer reach you, and your other devices are signed out. This cannot be undone.")
        }
        .alert("That did not work", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    /// Message backup, with its state underneath. Disabled when the server keeps no backups.
    private var backupRow: some View {
        let keeps = model.serverInfo.map(\.keepsMessageBackups)
        let disabled = keeps == false && model.backupStatus?.enabled != true
        return NavigationLink(value: AppDestination.messageBackup) {
            SettingsRowLabel(title: BackupWording.rowTitle,
                             subtitle: BackupWording.rowSubtitle(status: model.backupStatus, serverKeeps: keeps),
                             systemImage: "clock.arrow.circlepath")
                .opacity(disabled ? 0.55 : 1)
        }
        .disabled(disabled)
        .task { await model.refreshBackupStatus() }
    }

    private func row(_ destination: AppDestination, _ title: String, _ subtitle: String?, _ icon: String) -> some View {
        NavigationLink(value: destination) {
            SettingsRowLabel(title: title, subtitle: subtitle, systemImage: icon)
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        busy = true
        Task {
            do { try await action() } catch { self.error = error.plainSentence }
            busy = false
        }
    }
}

// MARK: - Profile

struct ProfileSettingsView: View {
    @Environment(AppModel.self) private var model

    @State private var displayName = ""
    @State private var deviceName = ""
    @State private var savingName = false
    @State private var savingDevice = false
    @State private var message: String?
    @State private var error: String?

    var body: some View {
        MiiForm {
            if let account = model.account {
                Section {
                    TextField("Your name", text: $displayName)
                        .textContentType(.name)
                        .submitLabel(.done)
                        .onSubmit { saveName() }
                    Button("Save name") { saveName() }
                        .disabled(savingName || trimmed(displayName).isEmpty || trimmed(displayName) == account.displayName)
                } header: {
                    Text("Name")
                } footer: {
                    Text("People see this name in conversations and calls.")
                }
                Section("Account") {
                    LabeledContent("Username", value: account.username)
                        .textSelection(.enabled)
                    LabeledContent("Server", value: account.server)
                        .textSelection(.enabled)
                }
                Section {
                    TextField("Name of this iPhone", text: $deviceName)
                        .submitLabel(.done)
                        .onSubmit { saveDevice() }
                    Button("Rename this iPhone") { saveDevice() }
                        .disabled(savingDevice || trimmed(deviceName).isEmpty || trimmed(deviceName) == account.deviceName)
                } header: {
                    Text("This iPhone")
                } footer: {
                    Text("Your other devices show this name in Linked devices.")
                }
                if let message {
                    Section { Text(message).foregroundStyle(Theme.Signal.good) }
                }
                if let error {
                    Section { FormError(message: error) }
                }
            }
        }
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            displayName = model.account?.displayName ?? ""
            deviceName = model.account?.deviceName ?? ""
        }
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func saveName() {
        let name = trimmed(displayName)
        guard !name.isEmpty else { return }
        savingName = true
        message = nil
        error = nil
        Task {
            do {
                try await model.setProfile(displayName: name)
                message = "Your name is saved."
            } catch {
                self.error = error.plainSentence
            }
            savingName = false
        }
    }

    private func saveDevice() {
        let name = trimmed(deviceName)
        guard !name.isEmpty else { return }
        savingDevice = true
        message = nil
        error = nil
        Task {
            do {
                try await model.renameDevice(name)
                message = "This iPhone is now called \(name)."
            } catch {
                self.error = error.plainSentence
            }
            savingDevice = false
        }
    }
}
