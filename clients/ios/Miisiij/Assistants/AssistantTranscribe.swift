#if MIISIIJ_ASSISTANTS
import Foundation
import Speech

/// Transcribes one voice message with Apple's speech recognition, on this iPhone only
/// (`requiresOnDeviceRecognition = true`). If on-device recognition is not available for the
/// language, it says so and does nothing: it never falls back to Apple's servers.
struct AssistantTranscribeVoice: OnDeviceAssistant {
    static let id = "transcribe-voice"
    static let title = "Transcribe on this iPhone"
    static let summary = "Turns a voice message into text, on this iPhone only."
    static let needs = AssistantContentKind.voiceMessageAudio

    var locale: Locale = .current

    func run(_ input: AssistantInput) async throws -> AssistantOutput {
        guard input.kind == Self.needs else { throw AssistantError(sentence: "This assistant only reads voice messages.") }
        let status = await Self.authorize()
        guard status == .authorized else {
            throw AssistantError(sentence: "Speech recognition is not allowed for Miisiij. You can allow it in Settings.")
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw AssistantError(sentence: "Speech recognition does not support \(locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier).")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw AssistantError(sentence: "This iPhone cannot recognise \(locale.localizedString(forIdentifier: locale.identifier) ?? "this language") without sending audio to Apple, so nothing was transcribed.")
        }
        guard recognizer.isAvailable else {
            throw AssistantError(sentence: "Speech recognition is not available right now. Try again in a moment.")
        }
        // The audio goes to a temporary file that only this app can read, and is deleted after.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        try input.data.write(to: url, options: [.atomic, .completeFileProtection])
        defer { try? FileManager.default.removeItem(at: url) }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let text: String = try await withCheckedThrowingContinuation { continuation in
            var finished = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !finished else { return }
                if let error {
                    finished = true
                    continuation.resume(throwing: AssistantError(sentence: "The voice message could not be transcribed: \(error.localizedDescription)."))
                } else if let result, result.isFinal {
                    finished = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                }
            }
        }
        return AssistantOutput(text: text.isEmpty ? "No words were recognised." : text)
    }

    private static func authorize() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }
}

/// The one entry point the chat uses, so the rest of the app never names an assistant type.
enum AssistantRegistry {
    static func transcribeVoice(attachment: Attachment, data: Data) async throws -> String {
        guard AssistantSettings.transcriptionEnabled else {
            throw AssistantError(sentence: "Transcription is off. Turn it on in Settings, Assistants.")
        }
        let output = try await AssistantTranscribeVoice().run(AssistantInput(kind: .voiceMessageAudio, data: data,
                                                                            mime: attachment.mime))
        return output.text
    }
}
#endif
