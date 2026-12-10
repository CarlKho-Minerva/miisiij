import Foundation

// Pure value types describing the audio state. Nothing here touches AVFoundation, so the logic that
// reads these types (profiles, explanations, sanitiser, health) can be unit-tested with described
// ports. `AudioSessionReader` converts the live AVAudioSession into these types.

/// The kind of an audio port, mirroring `AVAudioSession.Port`.
enum PortKind: String, Codable, Sendable, CaseIterable {
    case builtInMic
    case builtInReceiver
    case builtInSpeaker
    case headsetMic
    case headphones
    case lineIn
    case lineOut
    case bluetoothHFP
    case bluetoothA2DP
    case bluetoothLE
    case usbAudio
    case carAudio
    case airPlay
    case hdmi
    case continuityMicrophone
    case virtual
    case pci
    case fireWire
    case displayPort
    case avb
    case thunderbolt
    case unknown

    /// Plain words for the port type, used in the main view and in sanitised exports.
    var plainName: String {
        switch self {
        case .builtInMic: return "iPhone microphone"
        case .builtInReceiver: return "Earpiece"
        case .builtInSpeaker: return "Speaker"
        case .headsetMic: return "Wired headset microphone"
        case .headphones: return "Wired headphones"
        case .lineIn: return "Line in"
        case .lineOut: return "Line out"
        case .bluetoothHFP: return "Bluetooth headset"
        case .bluetoothA2DP: return "Bluetooth headphones"
        case .bluetoothLE: return "Bluetooth LE audio"
        case .usbAudio: return "USB audio device"
        case .carAudio: return "Car audio"
        case .airPlay: return "AirPlay"
        case .hdmi: return "HDMI"
        case .continuityMicrophone: return "Continuity microphone"
        case .virtual: return "Virtual audio device"
        case .pci: return "PCI audio device"
        case .fireWire: return "FireWire audio device"
        case .displayPort: return "DisplayPort audio"
        case .avb: return "AVB audio device"
        case .thunderbolt: return "Thunderbolt audio device"
        case .unknown: return "Unknown audio device"
        }
    }

    var isBuiltIn: Bool {
        self == .builtInMic || self == .builtInReceiver || self == .builtInSpeaker
    }

    var isBluetooth: Bool {
        self == .bluetoothHFP || self == .bluetoothA2DP || self == .bluetoothLE
    }

    /// Wired outputs: a USB-C audio device, wired headphones or a line out.
    var isWiredOutput: Bool {
        self == .usbAudio || self == .headphones || self == .lineOut
    }
}

struct ChannelSnapshot: Codable, Sendable, Equatable {
    var name: String
    var number: Int
}

struct DataSourceSnapshot: Codable, Sendable, Equatable, Identifiable {
    var id: Int
    var name: String
    var location: String?
    var orientation: String?
    var supportedPolarPatterns: [String]
    var selectedPolarPattern: String?
}

/// Whether a capability (iOS 26 Bluetooth microphone extension) is supported and enabled.
struct CapabilitySnapshot: Codable, Sendable, Equatable {
    var supported: Bool
    var enabled: Bool
}

struct PortSnapshot: Codable, Sendable, Equatable, Identifiable {
    var kind: PortKind
    /// The raw `AVAudioSession.Port` string, kept for the details view.
    var rawType: String
    /// The name iOS gives the port. Can be personal ("Nico's AirPods Pro").
    var name: String
    /// The system UID. Needed to select a port; never exported.
    var uid: String?
    var channels: [ChannelSnapshot] = []
    var dataSources: [DataSourceSnapshot] = []
    var selectedDataSourceName: String?
    var preferredDataSourceName: String?
    var hasHardwareVoiceCallProcessing = false
    /// iOS 26 and later: Bluetooth high-quality recording capability of this port, when iOS reports it.
    var bluetoothHighQualityRecording: CapabilitySnapshot?
    /// iOS 26.2 and later: far-field capture capability of this port, when iOS reports it.
    var bluetoothFarFieldCapture: CapabilitySnapshot?

    var id: String { uid ?? "\(kind.rawValue):\(name)" }

    /// The name to show a person: plain words for built-in ports, the device's own name otherwise.
    var displayName: String {
        kind.isBuiltIn ? kind.plainName : name
    }

    init(kind: PortKind, name: String, uid: String? = nil, rawType: String? = nil,
         channels: [ChannelSnapshot] = [], dataSources: [DataSourceSnapshot] = [],
         selectedDataSourceName: String? = nil, preferredDataSourceName: String? = nil,
         hasHardwareVoiceCallProcessing: Bool = false,
         bluetoothHighQualityRecording: CapabilitySnapshot? = nil,
         bluetoothFarFieldCapture: CapabilitySnapshot? = nil) {
        self.kind = kind
        self.rawType = rawType ?? kind.rawValue
        self.name = name
        self.uid = uid
        self.channels = channels
        self.dataSources = dataSources
        self.selectedDataSourceName = selectedDataSourceName
        self.preferredDataSourceName = preferredDataSourceName
        self.hasHardwareVoiceCallProcessing = hasHardwareVoiceCallProcessing
        self.bluetoothHighQualityRecording = bluetoothHighQualityRecording
        self.bluetoothFarFieldCapture = bluetoothFarFieldCapture
    }
}

/// A route as iOS reports it: what is actually in use, not what was requested.
struct RouteSnapshot: Codable, Sendable, Equatable {
    var inputs: [PortSnapshot]
    var outputs: [PortSnapshot]

    static let empty = RouteSnapshot(inputs: [], outputs: [])

    var primaryInput: PortSnapshot? { inputs.first }
    var primaryOutput: PortSnapshot? { outputs.first }

    /// "iPhone microphone into Earpiece", or a sentence that says what is missing.
    var plainDescription: String {
        switch (primaryInput, primaryOutput) {
        case let (input?, output?): return "\(input.displayName) into \(output.displayName)"
        case let (nil, output?): return "no microphone, sound to \(output.displayName)"
        case let (input?, nil): return "\(input.displayName), no sound output"
        case (nil, nil): return "no microphone and no sound output"
        }
    }
}

enum RecordPermissionState: String, Codable, Sendable {
    case undetermined
    case denied
    case granted
}

/// Everything the lab knows about the session at one moment.
struct AudioSessionState: Codable, Sendable, Equatable {
    var capturedAt: Date
    var category: String
    var mode: String
    /// Category options in effect, as words (for example "allowBluetoothHFP").
    var options: [String]
    /// Whether this app believes its session is active. iOS has no public getter for this, so the
    /// manager tracks its own successful activations and interruptions.
    var isActive: Bool
    var route: RouteSnapshot
    var availableInputs: [PortSnapshot]
    var preferredInputUID: String?
    var sampleRate: Double
    var preferredSampleRate: Double
    var ioBufferDuration: Double
    var inputLatency: Double
    var outputLatency: Double
    var inputNumberOfChannels: Int
    var outputNumberOfChannels: Int
    var inputGain: Float?
    var inputGainSettable: Bool
    var outputVolume: Float
    var isInputAvailable: Bool
    var isOtherAudioPlaying: Bool
    var secondaryAudioShouldBeSilenced: Bool
    var recordPermission: RecordPermissionState
    /// App-level input mute (`AVAudioApplication.isInputMuted`, iOS 17).
    var isInputMuted: Bool
    /// iOS 18.2 and later. `nil` when the system does not report it.
    var echoCancelledInputAvailable: Bool?
    var echoCancelledInputEnabled: Bool?
    /// iOS 26 and later. `nil` when the system does not report it.
    var isOutputMuted: Bool?

    static func empty(at date: Date = Date()) -> AudioSessionState {
        AudioSessionState(capturedAt: date, category: "", mode: "", options: [], isActive: false,
                          route: .empty, availableInputs: [], preferredInputUID: nil, sampleRate: 0,
                          preferredSampleRate: 0, ioBufferDuration: 0, inputLatency: 0, outputLatency: 0,
                          inputNumberOfChannels: 0, outputNumberOfChannels: 0, inputGain: nil,
                          inputGainSettable: false, outputVolume: 0, isInputAvailable: false,
                          isOtherAudioPlaying: false, secondaryAudioShouldBeSilenced: false,
                          recordPermission: .undetermined, isInputMuted: false,
                          echoCancelledInputAvailable: nil, echoCancelledInputEnabled: nil,
                          isOutputMuted: nil)
    }

    var preferredInput: PortSnapshot? {
        guard let uid = preferredInputUID else { return nil }
        return availableInputs.first { $0.uid == uid }
    }
}

/// The audio engine's view of the pipeline, sampled by the manager several times a second.
struct PipelineHealth: Codable, Sendable, Equatable {
    var engineRunning: Bool
    var tapInstalled: Bool
    var buffersPerSecond: Double
    /// Seconds since the tap last delivered a buffer. `nil` before the first buffer.
    var lastBufferAge: Double?
    var hardwareSampleRate: Double
    var engineInputSampleRate: Double
    var engineOutputSampleRate: Double
    var engineInputChannels: Int
    var voiceProcessingEnabled: Bool
    var rebuildCount: Int

    static let idle = PipelineHealth(engineRunning: false, tapInstalled: false, buffersPerSecond: 0,
                                     lastBufferAge: nil, hardwareSampleRate: 0, engineInputSampleRate: 0,
                                     engineOutputSampleRate: 0, engineInputChannels: 0,
                                     voiceProcessingEnabled: false, rebuildCount: 0)

    var tapDelivering: Bool {
        guard tapInstalled, let age = lastBufferAge else { return false }
        return age < 0.5
    }

    /// Sample rates that differ by more than one hertz. Empty when everything agrees.
    var sampleRateMismatches: [String] {
        var problems: [String] = []
        if hardwareSampleRate > 0, engineInputSampleRate > 0,
           abs(hardwareSampleRate - engineInputSampleRate) > 1 {
            problems.append("The microphone hardware runs at \(Self.khz(hardwareSampleRate)) but the engine's input expects \(Self.khz(engineInputSampleRate)).")
        }
        if hardwareSampleRate > 0, engineOutputSampleRate > 0,
           abs(hardwareSampleRate - engineOutputSampleRate) > 1 {
            problems.append("The output hardware runs at \(Self.khz(hardwareSampleRate)) but the engine's output expects \(Self.khz(engineOutputSampleRate)).")
        }
        return problems
    }

    static func khz(_ hertz: Double) -> String {
        let value = hertz / 1000
        if value.rounded() == value { return "\(Int(value)) kHz" }
        return String(format: "%.1f kHz", value)
    }
}
