#if DEBUG
import AVFoundation
import Foundation
import UIKit

// Debug builds only; this whole file is compiled out of Release.
//
// Launch arguments (read through UserDefaults' argument domain):
//   -MiisiijAutoAnswer YES                answer every incoming call at once, through CallKit
//   -MiisiijServer <url> -MiisiijInvite <code> -MiisiijUser <username>
//                                          register with these when there is no account
//   -MiisiijOpen settings|audioLab|diagnostics|about   open a screen at launch (screenshots)
//   -MiisiijDefaultServer <url>            the server the first screen asks and a new family registers on
//                                          (DefaultServer.server; the local server in simulator tests)
//   -MiisiijOpenLink <url>                 without an account: open this invitation or family code link
//                                          as if it had been tapped (the same path as a universal link)
//   -MiisiijWriteFamilyCode YES            write a group's code link to Documents/family-code.txt when
//                                          its code screen shows, for a second test device
//   -MiisiijWriteInvite YES               write a new invitation link to Documents/invite.txt
//   -MiisiijCallUser <username>            after launch, start an audio call with this person
//                                          (the cross-client test's outgoing direction)
//   -MiisiijName <display name>            the display name used with -MiisiijUser (default: the username)
//   -MiisiijSendTo <conversation title>    after launch, send into that conversation, in this order:
//     -MiisiijSendPhoto <file>             a photo, through the same pipeline as the photo picker
//     -MiisiijSendVoice <file>             an audio file as a voice message, for simulators, which
//                                          cannot record without asking the Mac for its microphone
//     -MiisiijSendText <text>              a text message
//   Relative file names are read from the app's Documents folder.
// While a call runs, Documents/call-diag.json is rewritten every 2 seconds.

@MainActor
enum DebugLaunch {
    static func run(model: AppModel, router: AppRouter) async {
        let defaults = UserDefaults.standard
        if model.phase == .onboarding, let text = defaults.string(forKey: "MiisiijOpenLink"),
           let link = InviteLink.parse(text) {
            model.pendingInvite = link
        }
        if model.phase == .onboarding,
           let server = defaults.string(forKey: "MiisiijServer"),
           let invite = defaults.string(forKey: "MiisiijInvite"),
           let username = defaults.string(forKey: "MiisiijUser"),
           let host = model.host {
            do {
                let name = defaults.string(forKey: "MiisiijName") ?? username
                try await host.run("account.register", ["server": server, "invite": invite, "username": username,
                                                        "display_name": name, "device_name": "Simulator"])
                await model.finishOnboarding()
            } catch {
                model.notice = "Debug registration failed: \((error as? EngineError)?.sentence ?? error.localizedDescription)"
            }
        }
        guard model.phase == .ready else { return }
        await sendIfRequested(model: model)
        if defaults.bool(forKey: "MiisiijWriteInvite") {
            // Writes a fresh invitation link to Documents/invite.txt for a second test device.
            if let created = try? await model.createInvite(maxUses: 1, days: 1) {
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("invite.txt")
                try? created.url.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        switch defaults.string(forKey: "MiisiijOpen") {
        case "settings": router.open(.settings)
        case "audioLab": router.open(.audioLab)
        case "audioLabDetails": router.open(.audioLab); router.open(.audioLabDetails)
        case "diagnostics": router.open(.settings); router.open(.diagnostics)
        case "about": router.open(.settings); router.open(.about)
        case "privacy": router.open(.settings); router.open(.privacy)
        case "devices": router.open(.settings); router.open(.linkedDevices)
        case "notifications": router.open(.settings); router.open(.notificationSettings)
        case "audioVideo": router.open(.settings); router.open(.audioVideo)
        case "assistants": router.open(.settings); router.open(.assistants)
        case "profile": router.open(.settings); router.open(.profile)
        case "recovery": router.open(.settings); router.open(.privacy); router.open(.recoveryKit)
        case "backup": router.open(.settings); router.open(.messageBackup)
        case let value? where value.hasPrefix("chat"):
            await model.refreshConversations()
            if let first = model.conversations.first { router.open(.conversation(first.id)) }
            if value == "chatInfo", let first = model.conversations.first { router.open(.conversationInfo(first.id)) }
        default: break
        }
    }

    /// Sends what `-MiisiijSendTo` and its companions ask for, once that conversation is on this phone.
    static func sendIfRequested(model: AppModel) async {
        let defaults = UserDefaults.standard
        guard let title = defaults.string(forKey: "MiisiijSendTo") else { return }
        var conversation: ConversationView?
        for _ in 0..<30 {
            await model.refreshConversations()
            conversation = model.conversations.first { $0.title == title }
            if conversation != nil { break }
            try? await Task.sleep(for: .seconds(1))
        }
        guard let conv = conversation?.id else {
            model.notice = "Debug send failed: no conversation titled \(title)."
            return
        }
        func file(_ key: String) -> URL? {
            guard let name = defaults.string(forKey: key) else { return nil }
            if name.hasPrefix("/") { return URL(fileURLWithPath: name) }
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
        }
        do {
            if let url = file("MiisiijSendPhoto") {
                try await model.sendAttachment(AttachmentPreparer.photo(data: Data(contentsOf: url), name: url.lastPathComponent), to: conv)
            }
            if let url = file("MiisiijSendVoice") {
                try await model.sendAttachment(try voiceNote(url), to: conv)
            }
            if let text = defaults.string(forKey: "MiisiijSendText") {
                try await model.send(text: text, to: conv)
            }
        } catch {
            model.notice = "Debug send failed: \((error as? EngineError)?.sentence ?? error.localizedDescription)"
        }
    }

    /// An audio file as the voice message the recorder would have made: AAC in MP4, its length,
    /// and a waveform from the file's own loudness.
    private static func voiceNote(_ url: URL) throws -> PreparedAttachment {
        let file = try AVAudioFile(forReading: url)
        let frames = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw EngineError.host("The audio file could not be read.")
        }
        try file.read(into: buffer)
        var levels: [UInt8] = []
        if let samples = buffer.floatChannelData?[0] {
            let chunk = max(1, Int(buffer.frameLength) / 256)
            var start = 0
            while start < Int(buffer.frameLength) {
                let end = min(Int(buffer.frameLength), start + chunk)
                var sum: Float = 0
                for i in start..<end { sum += samples[i] * samples[i] }
                let rms = (sum / Float(end - start)).squareRoot()
                // The same loudness scale the recorder uses (decibels, as AVAudioRecorder meters).
                levels.append(MediaMath.waveformByte(dB: 20 * log10(max(rms, 0.000_001))))
                start = end
            }
        }
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        return PreparedAttachment(data: try Data(contentsOf: url), mime: "audio/mp4", name: "Voice message.m4a",
                                  durationMS: Int((seconds * 1000).rounded()), voice: true,
                                  waveform: MediaMath.downsample(levels))
    }

    /// Starts a call to `-MiisiijCallUser` once the conversation exists.
    static func callIfRequested(model: AppModel, calls: CallManager) async {
        guard let username = UserDefaults.standard.string(forKey: "MiisiijCallUser"), model.phase == .ready else { return }
        do {
            let person = try await model.lookup(username: username)
            let conv = try await model.createDirect(userID: person.userID)
            let video = UserDefaults.standard.bool(forKey: "MiisiijCallVideo")
            calls.startCall(conversationID: conv, video: video)
        } catch {
            model.notice = "Debug call failed: \((error as? EngineError)?.sentence ?? error.localizedDescription)"
        }
    }
}

@MainActor
enum DebugCallDiag {
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("call-diag.json")
    }

    static func write(session: CallSession, sample: StatsSample) {
        var remotes: [[String: Any]] = []
        for remote in session.debugRemoteFigures() {
            var entry = remote
            entry["identity"] = nil   // the test reads counts, not who
            remotes.append(entry)
        }
        let document: [String: Any] = [
            "e2ee": session.debugE2EEEnabled,
            "connection_state": session.debugConnectionState,
            "phase": "\(session.phase)",
            "remote_participants": remotes,
            "local": ["audio_packets_sent": session.debugLocalPacketsSent()],
            "audio_session": session.debugAudioPhase,
            "audio_order": session.recorder.record.audioOrder.map { ["step": $0.step, "at_ms": $0.atMs] },
            "audio_order_valid": CallDiagnosticsRecord.audioOrderIsValid(session.recorder.record.audioOrder),
            "written_at": ISO8601DateFormatter().string(from: Date()),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func finish() {
        guard let data = try? Data(contentsOf: url),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        object["connection_state"] = "disconnected"
        object["ended"] = true
        if let out = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: url, options: .atomic)
        }
    }
}
#endif
