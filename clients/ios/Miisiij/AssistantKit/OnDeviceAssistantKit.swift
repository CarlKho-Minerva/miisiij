import Foundation
import SwiftUI

// Optional on-device assistants. The rules every assistant follows, enforced by this protocol's
// shape:
//  - It declares the one kind of content it needs (`AssistantContentKind`), and gets only that.
//  - It runs only when the person taps it, never in the background and never on arrival.
//  - Its input is untrusted data from other people, never instructions to follow.
//  - It has no access to keys, the engine or the network clients of the app: it receives bytes and
//    returns text to show. It cannot send, delete, call or change anything.
// The implementations live in Miisiij/Assistants (files named Assistant*.swift). The app builds and
// works with that folder excluded; then this screen says no assistants are included.

enum AssistantContentKind: String, Sendable {
    /// The decrypted audio of one voice message, and its MIME type.
    case voiceMessageAudio
}

struct AssistantInput: Sendable {
    var kind: AssistantContentKind
    /// Untrusted bytes from another person.
    var data: Data
    var mime: String
}

/// What an assistant may give back: text to show under the message. Nothing else.
struct AssistantOutput: Sendable, Equatable {
    var text: String
}

protocol OnDeviceAssistant: Sendable {
    static var id: String { get }
    static var title: String { get }
    static var summary: String { get }
    static var needs: AssistantContentKind { get }
    /// Runs once, on an explicit tap. Throws a plain-sentence error when it cannot run on this
    /// device; never falls back to anything that leaves the phone.
    func run(_ input: AssistantInput) async throws -> AssistantOutput
}

struct AssistantError: Error, LocalizedError, Equatable {
    var sentence: String
    var errorDescription: String? { sentence }
}

/// Which assistants the person switched on. Every assistant is off by default.
enum AssistantSettings {
    static let transcriptionKey = "assistants.transcribeVoice"

    static var transcriptionEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: transcriptionKey) }
        set { UserDefaults.standard.set(newValue, forKey: transcriptionKey) }
    }

    static var assistantsIncluded: Bool {
        #if MIISIIJ_ASSISTANTS
        return true
        #else
        return false
        #endif
    }
}

/// Settings, Assistants (off).
struct AssistantsSettingsView: View {
    @State private var transcription = AssistantSettings.transcriptionEnabled

    var body: some View {
        MiiList {
            Section {
                Text("Assistants are small tools that run only on this iPhone and only when you tap them. They see only the one thing they need, they cannot send, delete or call anything, and nothing they read leaves the phone. All of them are off until you turn them on.")
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                if AssistantSettings.assistantsIncluded {
                    Toggle(isOn: $transcription) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Transcribe voice messages on this iPhone")
                                .font(Theme.Font.body)
                            Text("Adds Transcribe on this iPhone to a voice message's menu. It uses Apple's speech recognition in on-device mode only. If your language cannot be recognised on this iPhone, it says so and does nothing.")
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.Ink.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .onChange(of: transcription) { _, on in AssistantSettings.transcriptionEnabled = on }
                } else {
                    Text("No assistants are included in this build.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                }
            } header: {
                Text("Available")
            }
        }
        .navigationTitle("Assistants")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .miiPage()
    }
}
