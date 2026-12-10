import Foundation

/// What the audio layer knows about the session while a call owns it.
struct CallAudioState: Sendable, Equatable {
    enum Phase: String, Sendable, Equatable {
        /// No call.
        case off
        /// Category set; waiting for CallKit to activate the session.
        case prepared
        /// CallKit activated the session; call audio may run.
        case active
        /// CallKit deactivated the session (held, interrupted, or ending).
        case deactivated
    }

    var phase: Phase = .off
    var profile: ProfileID = .automatic
    var video = false
    var decision: AutomaticDecision?
    var appliedRequest: SessionRequest?
    var appliedRule: VerificationRule?
    var verification: VerificationResult?
    var lastError: String?
    var interrupted = false
    var lastInterruption: String?
    var lastRouteChange: CallRouteChange?
    var mediaServicesResets = 0
    var appliedCount = 0
    var preparedAt: Date?
    var activatedAt: Date?

    init(phase: Phase = .off, profile: ProfileID = .automatic, video: Bool = false) {
        self.phase = phase
        self.profile = profile
        self.video = video
    }
}

/// One route change seen during a call.
struct CallRouteChange: Sendable, Equatable {
    var previous: RouteRef?
    var now: RouteRef
    var reasonRaw: UInt
    var at: Date

    /// A sentence for the call screen, or nil when nothing a person would notice changed.
    var sentence: String? {
        let oldOut = previous?.outputs.first
        let newOut = now.outputs.first
        let oldIn = previous?.inputs.first
        let newIn = now.inputs.first
        var parts: [String] = []
        if reasonRaw == 2, let oldOut, oldOut != newOut {
            parts.append("\(oldOut.displayName) disconnected.")
        } else if reasonRaw == 1, let newOut, newOut != oldOut {
            parts.append("\(newOut.displayName) connected.")
        }
        if oldOut != newOut, let newOut {
            parts.append("Sound now plays through \(newOut.displayName).")
        }
        if oldIn != newIn {
            if let newIn {
                parts.append("\(newIn.displayName) is the microphone now.")
            } else {
                parts.append("iOS gave the call no microphone.")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// Picks the concrete setup for a call. Pure, so it is unit-tested.
enum CallProfileResolver {
    struct Resolved: Equatable {
        var request: SessionRequest
        var rule: VerificationRule
        var decision: AutomaticDecision?
    }

    static func resolve(profile: ProfileID, video: Bool, availableInputs: [PortSnapshot], outputs: [PortSnapshot]) -> Resolved {
        guard profile == .automatic else {
            let chosen = AudioProfile.profile(profile)
            return Resolved(request: chosen.request, rule: chosen.rule, decision: nil)
        }
        var decision = ProfileSelector.automatic(availableInputs: availableInputs, outputs: outputs)
        // A video call with nothing connected is held in front of you, not at your ear.
        if video, decision.profile == .phoneReceiver {
            decision = AutomaticDecision(profile: .phoneSpeaker,
                                         reason: "Nothing is connected and this is a video call, so sound plays from the speaker.")
        }
        if let concrete = decision.profile.map(AudioProfile.profile) {
            return Resolved(request: concrete.request, rule: concrete.rule, decision: decision)
        }
        let automatic = AudioProfile.profile(.automatic)
        return Resolved(request: AudioProfile.surveyRequest, rule: automatic.rule, decision: decision)
    }
}

/// Where the person chose which setup calls use. Default Automatic.
enum CallAudioPreference {
    static let key = "calls.audioProfile"

    static var profile: ProfileID {
        get { UserDefaults.standard.string(forKey: key).flatMap(ProfileID.init(rawValue:)) ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}
