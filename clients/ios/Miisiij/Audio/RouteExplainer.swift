import Foundation

/// A plain explanation of the current audio situation, generated from the actual state.
struct RouteExplanation: Codable, Sendable, Equatable, Identifiable {
    enum Severity: Int, Codable, Sendable, Comparable {
        case info = 0
        case warning = 1
        case problem = 2
        static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    enum Action: String, Codable, Sendable {
        case openSettings
        case requestPermission
        case useBluetoothHeadset
        case useUSBMicrophone
        case useWiredOutputProfile
        case checkBluetoothEarbuds
        case rebuildEngine
        case reactivateSession
    }

    /// Stable identifier, used by tests and by the view to attach actions.
    var id: String
    var severity: Severity
    var title: String
    var body: String
    var action: Action?
}

/// Everything the explainer reads. All values, so tests can describe any situation.
struct ExplainerInput: Sendable {
    var state: AudioSessionState
    var activeProfile: ProfileID
    var automaticDecision: AutomaticDecision?
    var verification: VerificationResult?
    var signal: SignalState
    var health: PipelineHealth
    /// Bluetooth headsets found by the explicit "check for Bluetooth earbuds" probe, if it ran.
    var probedBluetooth: [PortRef]?
}

enum RouteExplainer {
    static func explain(_ input: ExplainerInput) -> [RouteExplanation] {
        var items: [RouteExplanation] = []
        let state = input.state
        let route = state.route
        let inKind = route.primaryInput?.kind
        let outKind = route.primaryOutput?.kind
        let outputs = route.outputs
        let availableHFP = state.availableInputs.filter { $0.kind == .bluetoothHFP }

        // Permission first: without it nothing else matters.
        switch state.recordPermission {
        case .denied:
            items.append(.init(id: "permission-denied", severity: .problem,
                               title: "Miisiij can't use the microphone.",
                               body: "Microphone access for Miisiij is turned off in Settings, so iOS hands the app silence instead of your voice. Turn on Microphone for Miisiij in Settings, then come back.",
                               action: .openSettings))
        case .undetermined:
            items.append(.init(id: "permission-undetermined", severity: .warning,
                               title: "Miisiij has not asked to use the microphone yet.",
                               body: "iOS will ask you once. Without permission the lab can show the route but cannot hear anything.",
                               action: .requestPermission))
        case .granted:
            break
        }

        if state.isInputMuted {
            items.append(.init(id: "input-muted", severity: .problem,
                               title: "The microphone is muted for this app.",
                               body: "iOS reports that Miisiij's input is muted, so the microphone sends silence. A call screen or a headset button may have muted it."))
        }

        if state.recordPermission == .granted, !state.isInputAvailable || route.inputs.isEmpty {
            items.append(.init(id: "no-input", severity: .problem,
                               title: "iOS has no microphone for Miisiij right now.",
                               body: "The current route has no input. This happens when another app, such as a phone call, holds the microphone, or when the only device connected is output-only and iOS did not fall back to the iPhone microphone.",
                               action: .reactivateSession))
        }

        if state.isOutputMuted == true {
            items.append(.init(id: "output-muted", severity: .warning,
                               title: "iOS reports this app's sound output as muted.",
                               body: "Sound the app plays is being zeroed by the system. Turning the volume up usually unmutes it."))
        }

        // Pipeline problems.
        switch input.signal {
        case .digitalZero:
            items.append(.init(id: "digital-zero", severity: .problem,
                               title: "The microphone sends exact digital silence.",
                               body: input.signal.sentence + " A working microphone always picks up a little room noise. Check that microphone access is on, that no other app is in a call, and that the selected microphone is really connected. If all of that is fine, rebuild the audio engine.",
                               action: .rebuildEngine))
        case .noBuffers:
            items.append(.init(id: "no-buffers", severity: .problem,
                               title: "The audio pipeline has stalled.",
                               body: input.signal.sentence + " The lab normally recovers on its own after a route change. If it did not, rebuild the audio engine.",
                               action: .rebuildEngine))
        default:
            break
        }

        for (index, mismatch) in input.health.sampleRateMismatches.enumerated() {
            items.append(.init(id: "sample-rate-\(index)", severity: .warning,
                               title: "The engine and the hardware disagree about the sample rate.",
                               body: mismatch + " This usually means the route changed and the engine has not caught up. Rebuilding the engine fixes it.",
                               action: .rebuildEngine))
        }

        if !state.isActive, state.recordPermission == .granted {
            items.append(.init(id: "session-inactive", severity: .warning,
                               title: "The audio session is not active.",
                               body: "iOS has not given this app the audio hardware, often because another app's audio or a call took it. Reactivate the session to ask again.",
                               action: .reactivateSession))
        }

        // The setup that was asked for, versus what iOS did.
        if let verification = input.verification, verification.verdict != .granted {
            var body = verification.sentence
            if !verification.problems.isEmpty { body += " " + verification.problems.joined(separator: " ") }
            body += " " + whyNotGranted(profile: input.activeProfile, automatic: input.automaticDecision, route: route)
            items.append(.init(id: "not-granted", severity: .warning,
                               title: "iOS did not give you the setup you chose.", body: body))
        }

        // Bluetooth output with the iPhone microphone.
        if let outKind, outKind == .bluetoothA2DP || outKind == .bluetoothLE, inKind == .builtInMic {
            var body = "Bluetooth headphones have two ways to carry sound. The music way (A2DP) sounds full but only goes one way, into your ears. The call way (hands-free) also carries your voice, but iOS narrows the sound to make room for the microphone, so it sounds more like a phone line. This setup keeps the full sound in your ears and lets the iPhone's microphone listen, so keep the phone close to your mouth."
            if route.primaryOutput.flatMap({ hq($0) })?.supported == true
                || state.availableInputs.contains(where: { hq($0)?.supported == true }) {
                body += " These headphones also support iOS 26's high-quality Bluetooth recording, which carries full sound both ways, but Apple says it adds delay and does not recommend it for live calls."
            }
            items.append(.init(id: "bluetooth-output-phone-mic", severity: .info,
                               title: "Your headphones play the sound and the iPhone microphone listens.",
                               body: body))
        }

        // Bluetooth hands-free in use.
        if inKind == .bluetoothHFP || outKind == .bluetoothHFP {
            items.append(.init(id: "bluetooth-hands-free", severity: .info,
                               title: "Your headset is in call mode.",
                               body: "In call mode (hands-free) the headset carries your voice and the other person's at the same time. iOS narrows the sound to fit both on Bluetooth, so music and voices sound thinner than usual. That is expected, not a fault. To keep full sound in your ears, choose the setup that uses the iPhone microphone instead."))
        }

        // USB microphone in, Bluetooth out.
        if inKind == .usbAudio, let outKind, outKind.isBluetooth {
            items.append(.init(id: "usb-mic-bluetooth-out", severity: .info,
                               title: "The USB microphone listens and your Bluetooth headphones play.",
                               body: outKind == .bluetoothHFP
                                ? "iOS has your headphones in call mode, which normally moves the microphone to the headset. If the USB microphone stops being used, choose the External USB microphone setup again."
                                : "iOS allows this because the headphones use the music connection for sound only. The USB microphone stays in use as long as the headphones do not switch to call mode."))
        }

        // A USB microphone that is connected but not used.
        if state.availableInputs.contains(where: { $0.kind == .usbAudio }), inKind != .usbAudio {
            items.append(.init(id: "usb-mic-not-used", severity: .warning,
                               title: "A USB microphone is connected but not in use.",
                               body: "iOS is listening through \(route.primaryInput?.displayName ?? "nothing"). Pick the USB microphone under Microphone, or choose the External USB microphone setup.",
                               action: .useUSBMicrophone))
        }

        // Wired or USB-C headphones.
        if let output = route.primaryOutput, output.kind.isWiredOutput {
            let hasOwnMic = route.primaryInput.map { $0.kind == .usbAudio || $0.kind == .headsetMic } ?? false
            var body = "iOS treats USB-C headphones and adapters as a USB audio device. Wired headphones always win over the earpiece: while they are plugged in, iOS will not play call audio through the earpiece, only through them or the speaker."
            body += hasOwnMic
                ? " They have their own microphone, and iOS is using it."
                : " They have no microphone that iOS offers, so the iPhone microphone listens."
            items.append(.init(id: "wired-output", severity: .info,
                               title: "Sound is going to \(output.displayName).", body: body))
        }

        // The Beo Grace case and Bluetooth.
        let usbOutput = outputs.first { $0.kind == .usbAudio }
        let bluetoothSeen: [PortRef] = availableHFP.map(PortRef.init)
            + outputs.filter { $0.kind.isBluetooth }.map(PortRef.init)
            + (input.probedBluetooth ?? [])
        if let usbOutput, !bluetoothSeen.isEmpty {
            let names = Set(bluetoothSeen.map(\.displayName)).sorted().joined(separator: ", ")
            items.append(.init(id: "usb-case-bluetooth-conflict", severity: .warning,
                               title: "Bluetooth earbuds are also connected to this phone.",
                               body: "Sound is going to \(usbOutput.displayName) over USB, and iOS also sees \(names) over Bluetooth. If those are the earbuds that sit in this case, such as the Beo Grace, Bang & Olufsen says the case only passes USB sound on when the earbuds have no Bluetooth call or audio link, so you will hear nothing. Disconnect the earbuds in Settings, Bluetooth (tap the info button next to them, then Disconnect), and run Test speaker again."))
        } else if let usbOutput, isGrace(usbOutput.name) {
            items.append(.init(id: "grace-case-usb", severity: .info,
                               title: "Sound is going to the Beo Grace case over USB.",
                               body: "iOS reports the case as the output. The case relays sound to the earbuds only while they have no Bluetooth link to a phone. If Test speaker is silent in the earbuds, check whether they are connected over Bluetooth. iOS only lists Bluetooth headsets when the setup allows Bluetooth, so the lab cannot see them in this setup; use Check for Bluetooth earbuds in Details.",
                               action: .checkBluetoothEarbuds))
        }
        if let bluetoothGrace = (outputs + availableHFP).first(where: { $0.kind.isBluetooth && isGrace($0.name) }),
           usbOutput == nil {
            items.append(.init(id: "grace-on-bluetooth", severity: .info,
                               title: "The Beo Grace earbuds are connected over Bluetooth.",
                               body: "\(bluetoothGrace.displayName) is talking to the phone directly over Bluetooth, not through the USB case. For the USB case with the iPhone microphone, disconnect the earbuds from Bluetooth first, plug the case in, then choose the USB or wired output setup.",
                               action: .useWiredOutputProfile))
        }

        // A Bluetooth headset that is connected but not selected.
        let routeUsesBluetooth = route.inputs.contains { $0.kind.isBluetooth } || outputs.contains { $0.kind.isBluetooth }
        if let headset = availableHFP.first, !routeUsesBluetooth, usbOutput == nil {
            items.append(.init(id: "bluetooth-not-selected", severity: .warning,
                               title: "\(headset.displayName) is connected but not in use.",
                               body: "iOS is using \(route.plainDescription). To use the headset, tap the output button and pick it, or choose the Bluetooth headset setup.",
                               action: .useBluetoothHeadset))
        }

        if state.isOtherAudioPlaying {
            items.append(.init(id: "other-audio", severity: .info,
                               title: "Another app is playing audio.",
                               body: state.secondaryAudioShouldBeSilenced
                                ? "Another app's main audio is playing, such as music or a podcast. During a call it would be paused or mixed in, depending on the app."
                                : "Another app is playing sound alongside this one."))
        }

        return items.sorted { $0.severity > $1.severity }
    }

    static func isGrace(_ name: String) -> Bool {
        name.range(of: "grace", options: .caseInsensitive) != nil
    }

    private static func hq(_ port: PortSnapshot) -> CapabilitySnapshot? {
        port.bluetoothHighQualityRecording
    }

    private static func whyNotGranted(profile: ProfileID, automatic: AutomaticDecision?, route: RouteSnapshot) -> String {
        let effective = profile == .automatic ? (automatic?.profile ?? .automatic) : profile
        let out = route.primaryOutput?.kind
        switch effective {
        case .phoneReceiver where out?.isWiredOutput == true:
            return "iOS always sends call audio to wired headphones while they are plugged in."
        case .phoneReceiver where out?.isBluetooth == true:
            return "iOS moved the call to the Bluetooth device, which the user picked in the output menu or which connected last."
        case .wiredOutputPhoneMic:
            return "iOS does not let an app pick an arbitrary output. It only uses the USB device if the device is connected and iOS considers it a valid output for a call. Unplug and reconnect it, then apply the setup again."
        case .bluetoothOutputPhoneMic:
            return "This only works when the headphones are connected and iOS offers them as music-quality output. If iOS put them in call mode, another app or the system may have asked for it."
        case .bluetoothHandsFree:
            return "The headset may be connected only for music, or another device may have taken the call audio."
        case .usbMicrophone:
            return "Unplug the microphone, plug it back in, and apply the setup again."
        default:
            return "Apply the setup again, or reset to Automatic."
        }
    }
}

// MARK: - The one-line summary

struct HealthSummary: Sendable, Equatable {
    var headline: String
    var health: ConnectionHealth

    static func make(state: AudioSessionState, pipeline: PipelineHealth, signal: SignalState,
                     verification: VerificationResult?, isRecovering: Bool) -> HealthSummary {
        if isRecovering {
            return HealthSummary(headline: "Rebuilding the audio path.", health: .reconnecting)
        }
        switch state.recordPermission {
        case .denied:
            return HealthSummary(headline: "Not working. Microphone access is off for Miisiij.", health: .poor)
        case .undetermined:
            return HealthSummary(headline: "Waiting for permission to use the microphone.", health: .weak)
        case .granted:
            break
        }
        if state.isInputMuted {
            return HealthSummary(headline: "Not working. The microphone is muted for this app.", health: .poor)
        }
        if state.route.inputs.isEmpty {
            return HealthSummary(headline: "Not working. iOS has given the app no microphone.", health: .poor)
        }
        if !pipeline.engineRunning {
            return HealthSummary(headline: "Stopped. The audio engine is not running.", health: .poor)
        }
        switch signal {
        case .noBuffers:
            return HealthSummary(headline: "Not working. The microphone has stopped sending sound.", health: .poor)
        case .digitalZero:
            return HealthSummary(headline: "Not working. The microphone sends only digital silence.", health: .poor)
        default:
            break
        }
        var headline = "Working. \(state.route.plainDescription)"
        if state.sampleRate > 0 { headline += ", \(PipelineHealth.khz(state.sampleRate))" }
        headline += "."
        let degraded = (verification.map { !$0.isGranted } ?? false)
            || !pipeline.sampleRateMismatches.isEmpty
            || signal == .waitingForFirstBuffer
        return HealthSummary(headline: headline, health: degraded ? .good : .excellent)
    }
}
