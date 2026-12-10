import AVFoundation
import Foundation

/// Runs the AVAudioSession calls that can block (category changes, activation, deactivation) on one
/// serial queue, so a slow or stuck activation never freezes the interface. Activation is
/// synchronous and can wait on the audio server: a Bluetooth handover, another app's call, or, in
/// the simulator, the Mac's own microphone permission prompt. The serial queue also keeps every
/// configure, activate and deactivate in the order they were asked for.
///
/// Only Sendable values cross back to the main actor.
final class AudioSessionWorker: Sendable {
    struct Outcome: Sendable {
        /// Whether the session is active after the call.
        var activated: Bool
        /// A plain sentence when something failed.
        var failure: String?
    }

    private let queue = DispatchQueue(label: "com.themildlyusefulcompany.miisiij.audio-session",
                                      qos: .userInitiated)

    /// Category, mode and options; activation; then the preferred input and the output override.
    func configure(_ request: SessionRequest) async -> Outcome {
        await run {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playAndRecord, mode: AudioSessionReader.mode(request.mode),
                                        options: AudioSessionReader.categoryOptions(request.options))
            } catch {
                return Outcome(activated: false, failure: AudioErrorWords.describe(error, doing: "set the audio category"))
            }
            do {
                try session.setActive(true)
            } catch {
                return Outcome(activated: false, failure: AudioErrorWords.describe(error, doing: "activate the audio session"))
            }
            do {
                switch request.input {
                case .systemChoice:
                    try session.setPreferredInput(nil)
                case .firstOf:
                    let available = (session.availableInputs ?? []).map(AudioSessionReader.port)
                    if let chosen = request.input.choose(from: available),
                       let port = session.availableInputs?.first(where: { $0.uid == chosen.uid }) {
                        try session.setPreferredInput(port)
                    }
                }
            } catch {
                return Outcome(activated: true, failure: AudioErrorWords.describe(error, doing: "choose the microphone"))
            }
            do {
                try session.overrideOutputAudioPort(request.outputOverride == .speaker ? .speaker : .none)
            } catch {
                return Outcome(activated: true, failure: AudioErrorWords.describe(error, doing: "choose the output"))
            }
            return Outcome(activated: true, failure: nil)
        }
    }

    /// Calls only. Sets category, mode and options WITHOUT activating the session: during a call,
    /// CallKit activates it (`provider(_:didActivate:)`), and activating it here first is what leaves
    /// a call with no audio after accepting.
    func setCategory(_ request: SessionRequest) async -> Outcome {
        await run {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playAndRecord, mode: AudioSessionReader.mode(request.mode),
                                        options: AudioSessionReader.categoryOptions(request.options))
                return Outcome(activated: false, failure: nil)
            } catch {
                return Outcome(activated: false, failure: AudioErrorWords.describe(error, doing: "set the audio category"))
            }
        }
    }

    /// Calls only, after CallKit activated the session. Changes the category if the request needs a
    /// different one, then the preferred input and the output override. Never calls `setActive`.
    func applyRouting(_ request: SessionRequest) async -> Outcome {
        await run {
            let session = AVAudioSession.sharedInstance()
            let mode = AudioSessionReader.mode(request.mode)
            let options = AudioSessionReader.categoryOptions(request.options)
            do {
                if session.category != .playAndRecord || session.mode != mode || session.categoryOptions != options {
                    try session.setCategory(.playAndRecord, mode: mode, options: options)
                }
            } catch {
                return Outcome(activated: true, failure: AudioErrorWords.describe(error, doing: "set the audio category"))
            }
            do {
                switch request.input {
                case .systemChoice:
                    try session.setPreferredInput(nil)
                case .firstOf:
                    let available = (session.availableInputs ?? []).map(AudioSessionReader.port)
                    if let chosen = request.input.choose(from: available),
                       let port = session.availableInputs?.first(where: { $0.uid == chosen.uid }) {
                        try session.setPreferredInput(port)
                    }
                }
            } catch {
                return Outcome(activated: true, failure: AudioErrorWords.describe(error, doing: "choose the microphone"))
            }
            do {
                try session.overrideOutputAudioPort(request.outputOverride == .speaker ? .speaker : .none)
            } catch {
                return Outcome(activated: true, failure: AudioErrorWords.describe(error, doing: "choose the output"))
            }
            return Outcome(activated: true, failure: nil)
        }
    }

    func setActive(_ active: Bool) async -> Outcome {
        await run {
            do {
                if active {
                    try AVAudioSession.sharedInstance().setActive(true)
                } else {
                    try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }
                return Outcome(activated: active, failure: nil)
            } catch {
                return Outcome(activated: !active,
                               failure: AudioErrorWords.describe(error, doing: active ? "activate the audio session"
                                                                                       : "release the audio session"))
            }
        }
    }

    /// Allows Bluetooth hands-free and music output for a moment and lists the Bluetooth devices
    /// iOS then reports. The caller applies its own setup again afterwards.
    func probeBluetooth() async -> (found: [PortRef], failure: String?) {
        await run {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playAndRecord, mode: .default,
                                        options: [.allowBluetoothHFP, .allowBluetoothA2DP])
            } catch {
                return ([], AudioErrorWords.describe(error, doing: "check for Bluetooth headsets"))
            }
            let inputs = (session.availableInputs ?? []).map(AudioSessionReader.port).filter { $0.kind.isBluetooth }
            let outputs = AudioSessionReader.route(session.currentRoute).outputs.filter { $0.kind.isBluetooth }
            var found: [PortRef] = []
            for ref in (inputs + outputs).map(PortRef.init) where !found.contains(ref) { found.append(ref) }
            return (found, nil)
        }
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }
}
