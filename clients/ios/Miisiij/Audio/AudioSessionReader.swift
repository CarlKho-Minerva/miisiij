import AVFoundation
import Foundation

/// Reads the live `AVAudioSession` into the pure value types. Everything here reports what iOS says
/// is actually in effect (`currentRoute`, `categoryOptions`, `sampleRate`), never what was requested.
enum AudioSessionReader {

    static func read(_ session: AVAudioSession, isActive: Bool, now: Date = Date()) -> AudioSessionState {
        var state = AudioSessionState.empty(at: now)
        state.category = session.category.rawValue
        state.mode = session.mode.rawValue
        state.options = optionNames(session.categoryOptions)
        state.isActive = isActive
        state.route = route(session.currentRoute)
        state.availableInputs = (session.availableInputs ?? []).map(port)
        state.preferredInputUID = session.preferredInput?.uid
        state.sampleRate = session.sampleRate
        state.preferredSampleRate = session.preferredSampleRate
        state.ioBufferDuration = session.ioBufferDuration
        state.inputLatency = session.inputLatency
        state.outputLatency = session.outputLatency
        state.inputNumberOfChannels = session.inputNumberOfChannels
        state.outputNumberOfChannels = session.outputNumberOfChannels
        state.inputGainSettable = session.isInputGainSettable
        state.inputGain = session.isInputGainSettable ? session.inputGain : nil
        state.outputVolume = session.outputVolume
        state.isInputAvailable = session.isInputAvailable
        state.isOtherAudioPlaying = session.isOtherAudioPlaying
        state.secondaryAudioShouldBeSilenced = session.secondaryAudioShouldBeSilencedHint
        state.recordPermission = recordPermission()
        state.isInputMuted = AVAudioApplication.shared.isInputMuted
        if #available(iOS 18.2, *) {
            state.echoCancelledInputAvailable = session.isEchoCancelledInputAvailable
            state.echoCancelledInputEnabled = session.isEchoCancelledInputEnabled
        }
        if #available(iOS 26.0, *) {
            state.isOutputMuted = session.isOutputMuted
        }
        return state
    }

    static func recordPermission() -> RecordPermissionState {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return .granted
        case .denied: return .denied
        case .undetermined: return .undetermined
        @unknown default: return .undetermined
        }
    }

    static func route(_ description: AVAudioSessionRouteDescription) -> RouteSnapshot {
        RouteSnapshot(inputs: description.inputs.map(port), outputs: description.outputs.map(port))
    }

    static func port(_ description: AVAudioSessionPortDescription) -> PortSnapshot {
        var snapshot = PortSnapshot(
            kind: kind(description.portType),
            name: description.portName,
            uid: description.uid,
            rawType: description.portType.rawValue,
            channels: (description.channels ?? []).map {
                ChannelSnapshot(name: $0.channelName, number: Int($0.channelNumber))
            },
            dataSources: (description.dataSources ?? []).map(dataSource),
            selectedDataSourceName: description.selectedDataSource?.dataSourceName,
            preferredDataSourceName: description.preferredDataSource?.dataSourceName,
            hasHardwareVoiceCallProcessing: description.hasHardwareVoiceCallProcessing)
        if #available(iOS 26.0, *) {
            if let bluetooth = description.bluetoothMicrophoneExtension {
                snapshot.bluetoothHighQualityRecording = CapabilitySnapshot(
                    supported: bluetooth.highQualityRecording.isSupported,
                    enabled: bluetooth.highQualityRecording.isEnabled)
                snapshot.bluetoothFarFieldCapture = CapabilitySnapshot(
                    supported: bluetooth.farFieldCapture.isSupported,
                    enabled: bluetooth.farFieldCapture.isEnabled)
            }
        }
        return snapshot
    }

    static func dataSource(_ source: AVAudioSessionDataSourceDescription) -> DataSourceSnapshot {
        DataSourceSnapshot(id: source.dataSourceID.intValue,
                           name: source.dataSourceName,
                           location: source.location?.rawValue,
                           orientation: source.orientation?.rawValue,
                           supportedPolarPatterns: (source.supportedPolarPatterns ?? []).map(\.rawValue),
                           selectedPolarPattern: source.selectedPolarPattern?.rawValue)
    }

    static func kind(_ port: AVAudioSession.Port) -> PortKind {
        switch port {
        case .builtInMic: return .builtInMic
        case .builtInReceiver: return .builtInReceiver
        case .builtInSpeaker: return .builtInSpeaker
        case .headsetMic: return .headsetMic
        case .headphones: return .headphones
        case .lineIn: return .lineIn
        case .lineOut: return .lineOut
        case .bluetoothHFP: return .bluetoothHFP
        case .bluetoothA2DP: return .bluetoothA2DP
        case .bluetoothLE: return .bluetoothLE
        case .usbAudio: return .usbAudio
        case .carAudio: return .carAudio
        case .airPlay: return .airPlay
        case .HDMI: return .hdmi
        case .continuityMicrophone: return .continuityMicrophone
        case .virtual: return .virtual
        case .PCI: return .pci
        case .fireWire: return .fireWire
        case .displayPort: return .displayPort
        case .AVB: return .avb
        case .thunderbolt: return .thunderbolt
        default: return .unknown
        }
    }

    static func optionNames(_ options: AVAudioSession.CategoryOptions) -> [String] {
        var names: [String] = []
        if options.contains(.mixWithOthers) { names.append("mixWithOthers") }
        if options.contains(.duckOthers) { names.append("duckOthers") }
        if options.contains(.allowBluetoothHFP) { names.append("allowBluetoothHFP") }
        if options.contains(.defaultToSpeaker) { names.append("defaultToSpeaker") }
        if options.contains(.interruptSpokenAudioAndMixWithOthers) { names.append("interruptSpokenAudioAndMixWithOthers") }
        if options.contains(.allowBluetoothA2DP) { names.append("allowBluetoothA2DP") }
        if options.contains(.allowAirPlay) { names.append("allowAirPlay") }
        if options.contains(.overrideMutedMicrophoneInterruption) { names.append("overrideMutedMicrophoneInterruption") }
        if #available(iOS 26.0, *), options.contains(.bluetoothHighQualityRecording) {
            names.append("bluetoothHighQualityRecording")
        }
        // farFieldInput is iOS 26.2 and later; read it by its bit (1 << 18 in AVAudioSessionTypes.h)
        // so this file builds against any 26.x SDK.
        if options.rawValue & (1 << 18) != 0 { names.append("farFieldInput") }
        return names
    }

    static func categoryOptions(_ options: SessionOptions) -> AVAudioSession.CategoryOptions {
        var result: AVAudioSession.CategoryOptions = []
        if options.contains(.allowBluetoothHFP) { result.insert(.allowBluetoothHFP) }
        if options.contains(.allowBluetoothA2DP) { result.insert(.allowBluetoothA2DP) }
        if options.contains(.defaultToSpeaker) { result.insert(.defaultToSpeaker) }
        if options.contains(.allowAirPlay) { result.insert(.allowAirPlay) }
        return result
    }

    static func mode(_ choice: SessionModeChoice) -> AVAudioSession.Mode {
        switch choice {
        case .default: return .default
        case .voiceChat: return .voiceChat
        case .videoChat: return .videoChat
        }
    }
}

/// Turns AVAudioSession errors into sentences a person can act on.
enum AudioErrorWords {
    static func describe(_ error: Error, doing action: String) -> String {
        let nsError = error as NSError
        let reason: String
        if nsError.domain == NSOSStatusErrorDomain,
           let code = AVAudioSession.ErrorCode(rawValue: nsError.code) {
            switch code {
            case .insufficientPriority:
                reason = "another app with higher priority, such as a phone or FaceTime call, is using audio"
            case .isBusy:
                reason = "the audio system is busy with another change"
            case .cannotStartRecording:
                reason = "iOS would not start the microphone"
            case .cannotStartPlaying:
                reason = "iOS would not start playback"
            case .cannotInterruptOthers:
                reason = "this app is not allowed to interrupt the audio that is playing"
            case .mediaServicesFailed:
                reason = "the iOS media service failed"
            case .incompatibleCategory:
                reason = "the request does not fit the current audio category"
            case .resourceNotAvailable:
                reason = "the audio hardware is not available"
            case .siriIsRecording:
                reason = "Siri is using the microphone"
            case .sessionNotActive:
                reason = "the audio session is not active"
            case .badParam:
                reason = "iOS rejected the request as invalid"
            default:
                reason = "iOS returned error \(nsError.code)"
            }
        } else {
            reason = nsError.localizedDescription
        }
        return "Could not \(action): \(reason)."
    }
}
