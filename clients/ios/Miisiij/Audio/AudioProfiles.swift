import Foundation

// Call-audio setups ("profiles") as data. Each one is a request (what the app asks iOS for) and a
// verification rule (what the actual route must look like for the request to count as granted).
// The call screen reuses these through `AudioRouteManager.apply(_:)`.
//
// Every profile uses the playAndRecord category, because a call needs input and output at once.
// Mode and options matter more than they look. From AVAudioSessionTypes.h (iOS 26.5 SDK):
//  - Mode voiceChat "has the side effect of setting AVAudioSessionCategoryOptionAllowBluetoothHFP",
//    and videoChat sets both AllowBluetoothHFP and DefaultToSpeaker. So any profile that must keep
//    a Bluetooth headset from taking the microphone uses mode default, not voiceChat.
//  - With AllowBluetoothHFP and AllowBluetoothA2DP both set, "in cases where a single Bluetooth
//    device supports both HFP and A2DP, the HFP ports will be given a higher priority for routing".

/// Session modes the profiles use (`AVAudioSession.Mode`).
enum SessionModeChoice: String, Codable, Sendable {
    case `default`
    case voiceChat
    case videoChat
}

/// Category options the profiles use (`AVAudioSession.CategoryOptions`).
struct SessionOptions: OptionSet, Codable, Sendable, Hashable {
    let rawValue: Int
    static let allowBluetoothHFP = SessionOptions(rawValue: 1 << 0)
    static let allowBluetoothA2DP = SessionOptions(rawValue: 1 << 1)
    static let defaultToSpeaker = SessionOptions(rawValue: 1 << 2)
    static let allowAirPlay = SessionOptions(rawValue: 1 << 3)

    var names: [String] {
        var result: [String] = []
        if contains(.allowBluetoothHFP) { result.append("allowBluetoothHFP") }
        if contains(.allowBluetoothA2DP) { result.append("allowBluetoothA2DP") }
        if contains(.defaultToSpeaker) { result.append("defaultToSpeaker") }
        if contains(.allowAirPlay) { result.append("allowAirPlay") }
        return result
    }
}

/// Which input the profile prefers.
enum InputRule: Codable, Sendable, Equatable {
    /// Leave the choice to iOS (clears any preferred input).
    case systemChoice
    /// The first available input whose kind is in the list, in list order.
    case firstOf([PortKind])

    func choose(from available: [PortSnapshot]) -> PortSnapshot? {
        switch self {
        case .systemChoice:
            return nil
        case .firstOf(let kinds):
            for kind in kinds {
                if let port = available.first(where: { $0.kind == kind }) { return port }
            }
            return nil
        }
    }

    var plainDescription: String {
        switch self {
        case .systemChoice: return "iOS chooses the microphone"
        case .firstOf(let kinds): return "prefer " + kinds.map(\.plainName).joined(separator: ", then ")
        }
    }
}

enum OutputOverride: String, Codable, Sendable {
    case none
    case speaker
}

struct SessionRequest: Codable, Sendable, Equatable {
    var mode: SessionModeChoice
    var options: SessionOptions
    var input: InputRule
    var outputOverride: OutputOverride

    var plainDescription: String {
        var parts = ["Play and record", "mode \(mode.rawValue)"]
        parts.append(options.names.isEmpty ? "no Bluetooth or speaker options" : "options " + options.names.joined(separator: ", "))
        parts.append(input.plainDescription)
        if outputOverride == .speaker { parts.append("output forced to the speaker") }
        return parts.joined(separator: "; ")
    }
}

/// What the actual route must look like.
struct VerificationRule: Codable, Sendable, Equatable {
    /// Accepted input kinds. `nil` accepts any input, but there must be one.
    var inputs: Set<PortKind>?
    /// Accepted output kinds. `nil` accepts any output, but there must be one.
    var outputs: Set<PortKind>?
    /// Plain words for what was asked, used in the result sentence.
    var expectedInput: String
    var expectedOutput: String
}

struct VerificationResult: Codable, Sendable, Equatable {
    enum Verdict: String, Codable, Sendable {
        case granted
        case notGranted
        case cannotApply
    }

    var verdict: Verdict
    var sentence: String
    /// Specific mismatches, one per line, in plain words.
    var problems: [String] = []

    var isGranted: Bool { verdict == .granted }
}

enum ProfileID: String, Codable, Sendable, CaseIterable, Identifiable {
    case automatic
    case phoneReceiver
    case phoneSpeaker
    case bluetoothHandsFree
    case bluetoothOutputPhoneMic
    case wiredOutputPhoneMic
    case usbMicrophone

    var id: String { rawValue }
}

struct AudioProfile: Sendable, Equatable, Identifiable {
    var id: ProfileID
    var title: String
    var summary: String
    var request: SessionRequest
    var rule: VerificationRule
    /// Input kinds one of which must be available before the profile can be applied at all.
    var requiresAvailableInput: Set<PortKind>?
    /// What to say when the required input is missing.
    var missingRequirement: String?

    static func profile(_ id: ProfileID) -> AudioProfile {
        all.first { $0.id == id }!
    }

    /// The request Automatic applies first, so that every connected device becomes visible to the
    /// route and to `availableInputs`. It is what a typical call app asks for.
    static let surveyRequest = SessionRequest(mode: .voiceChat,
                                              options: [.allowBluetoothHFP, .allowBluetoothA2DP],
                                              input: .systemChoice, outputOverride: .none)

    static let all: [AudioProfile] = [
        AudioProfile(
            id: .automatic,
            title: "Automatic",
            summary: "Picks the best setup for what is connected and changes it when you plug in or connect something.",
            request: surveyRequest,
            rule: VerificationRule(inputs: nil, outputs: nil,
                                   expectedInput: "a microphone", expectedOutput: "an output")),
        AudioProfile(
            id: .phoneReceiver,
            title: "iPhone microphone and earpiece",
            summary: "Hold the phone to your ear, like a normal phone call.",
            request: SessionRequest(mode: .voiceChat, options: [], input: .firstOf([.builtInMic]),
                                    outputOverride: .none),
            rule: VerificationRule(inputs: [.builtInMic], outputs: [.builtInReceiver],
                                   expectedInput: "the iPhone microphone", expectedOutput: "the earpiece")),
        AudioProfile(
            id: .phoneSpeaker,
            title: "iPhone microphone and speaker",
            summary: "Speakerphone. Sound comes out of the bottom speaker.",
            request: SessionRequest(mode: .voiceChat, options: [.defaultToSpeaker],
                                    input: .firstOf([.builtInMic]), outputOverride: .speaker),
            rule: VerificationRule(inputs: [.builtInMic], outputs: [.builtInSpeaker],
                                   expectedInput: "the iPhone microphone", expectedOutput: "the speaker")),
        AudioProfile(
            id: .bluetoothHandsFree,
            title: "Bluetooth headset, both ways",
            summary: "AirPods or another headset carry your voice and the call. Sound is narrower than music.",
            request: SessionRequest(mode: .voiceChat, options: [.allowBluetoothHFP],
                                    input: .firstOf([.bluetoothHFP]), outputOverride: .none),
            rule: VerificationRule(inputs: [.bluetoothHFP], outputs: [.bluetoothHFP],
                                   expectedInput: "the Bluetooth headset microphone",
                                   expectedOutput: "the Bluetooth headset"),
            requiresAvailableInput: [.bluetoothHFP],
            missingRequirement: "No Bluetooth headset with a microphone is connected, or iOS is not offering it."),
        AudioProfile(
            id: .bluetoothOutputPhoneMic,
            title: "Bluetooth headphones with the iPhone microphone",
            summary: "Full music-quality sound in your ears; the iPhone listens. Keep the phone near your mouth.",
            // Mode default, not voiceChat: voiceChat would switch on Bluetooth hands-free and pull
            // the microphone onto the headset.
            request: SessionRequest(mode: .default, options: [.allowBluetoothA2DP],
                                    input: .firstOf([.builtInMic]), outputOverride: .none),
            rule: VerificationRule(inputs: [.builtInMic], outputs: [.bluetoothA2DP, .bluetoothLE],
                                   expectedInput: "the iPhone microphone",
                                   expectedOutput: "Bluetooth headphones")),
        AudioProfile(
            id: .wiredOutputPhoneMic,
            title: "USB or wired output with the iPhone microphone",
            summary: "Sound goes to a USB-C device or wired headphones, such as the Beo Grace case; the iPhone listens.",
            // No Bluetooth options and mode default, so no Bluetooth headset can take the route.
            request: SessionRequest(mode: .default, options: [], input: .firstOf([.builtInMic]),
                                    outputOverride: .none),
            rule: VerificationRule(inputs: [.builtInMic], outputs: [.usbAudio, .headphones, .lineOut],
                                   expectedInput: "the iPhone microphone",
                                   expectedOutput: "the USB or wired device")),
        AudioProfile(
            id: .usbMicrophone,
            title: "External USB microphone",
            summary: "A USB-C microphone such as a RØDE listens; sound stays on whatever output is active.",
            request: SessionRequest(mode: .default, options: [.allowBluetoothA2DP],
                                    input: .firstOf([.usbAudio]), outputOverride: .none),
            rule: VerificationRule(inputs: [.usbAudio], outputs: nil,
                                   expectedInput: "the USB microphone", expectedOutput: "any output"),
            requiresAvailableInput: [.usbAudio],
            missingRequirement: "No USB microphone is connected, or iOS is not offering it."),
    ]
}

// MARK: - Verification

enum ProfileVerifier {
    static func verify(_ rule: VerificationRule, route: RouteSnapshot) -> VerificationResult {
        var problems: [String] = []
        let input = route.primaryInput
        let output = route.primaryOutput

        if let input {
            if let accepted = rule.inputs, !accepted.contains(input.kind) {
                problems.append("You asked for \(rule.expectedInput), but iOS is listening through \(input.displayName).")
            }
        } else {
            problems.append("iOS gave the app no microphone at all.")
        }

        if let output {
            if let accepted = rule.outputs, !accepted.contains(output.kind) {
                problems.append("You asked for \(rule.expectedOutput), but iOS is playing through \(output.displayName).")
            }
        } else {
            problems.append("iOS gave the app no sound output at all.")
        }

        if problems.isEmpty {
            return VerificationResult(verdict: .granted,
                                      sentence: "iOS granted this setup: \(route.plainDescription).")
        }
        return VerificationResult(verdict: .notGranted,
                                  sentence: "iOS did not grant this setup. It is using \(route.plainDescription) instead.",
                                  problems: problems)
    }

    static func requirementProblem(for profile: AudioProfile, available: [PortSnapshot]) -> VerificationResult? {
        guard let required = profile.requiresAvailableInput else { return nil }
        if available.contains(where: { required.contains($0.kind) }) { return nil }
        return VerificationResult(verdict: .cannotApply,
                                  sentence: profile.missingRequirement ?? "The device this setup needs is not connected.")
    }
}

// MARK: - Automatic selection

struct AutomaticDecision: Sendable, Equatable {
    /// The concrete profile Automatic uses. `nil` means "keep the survey request and let iOS route",
    /// which is right for a wired headset that has its own microphone.
    var profile: ProfileID?
    var reason: String
}

enum ProfileSelector {
    /// Picks a setup from what is connected. `outputs` is the current route's outputs as seen under
    /// the survey request, which lets every Bluetooth and wired device show up.
    static func automatic(availableInputs: [PortSnapshot], outputs: [PortSnapshot]) -> AutomaticDecision {
        let inputKinds = Set(availableInputs.map(\.kind))
        let output = outputs.first

        if inputKinds.contains(.usbAudio) {
            // A USB input that is not the same device as a USB output is an external microphone.
            // A USB headset (input and output) is also fine to use for both directions.
            return AutomaticDecision(profile: .usbMicrophone,
                                     reason: "A USB microphone is connected, so the lab listens through it.")
        }
        if inputKinds.contains(.bluetoothHFP) {
            return AutomaticDecision(profile: .bluetoothHandsFree,
                                     reason: "A Bluetooth headset with a microphone is connected.")
        }
        if let output, output.kind.isWiredOutput {
            if inputKinds.contains(.headsetMic) {
                return AutomaticDecision(profile: nil,
                                         reason: "A wired headset with its own microphone is connected.")
            }
            return AutomaticDecision(profile: .wiredOutputPhoneMic,
                                     reason: "A USB or wired output with no microphone is connected, so the iPhone listens.")
        }
        if let output, output.kind == .bluetoothA2DP || output.kind == .bluetoothLE {
            return AutomaticDecision(profile: .bluetoothOutputPhoneMic,
                                     reason: "Bluetooth headphones without a usable microphone are connected.")
        }
        if let output, output.kind == .carAudio || output.kind == .airPlay || output.kind == .hdmi {
            return AutomaticDecision(profile: nil, reason: "iOS is using \(output.displayName), so the lab leaves routing to iOS.")
        }
        return AutomaticDecision(profile: .phoneReceiver,
                                 reason: "Nothing is connected, so the call uses the earpiece like a phone call.")
    }
}
