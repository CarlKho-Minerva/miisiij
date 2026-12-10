import AVFoundation
import XCTest
@testable import Miisiij

// Described ports used across the tests. Names are deliberately personal so the sanitiser tests
// can prove they never leak.
private enum Ports {
    static let builtInMic = PortSnapshot(kind: .builtInMic, name: "iPhone Microphone", uid: "Built-In Microphone")
    static let receiver = PortSnapshot(kind: .builtInReceiver, name: "Receiver", uid: "Built-In Receiver")
    static let speaker = PortSnapshot(kind: .builtInSpeaker, name: "Speaker", uid: "Built-In Speaker")
    static let airPodsHFPIn = PortSnapshot(kind: .bluetoothHFP, name: "Nico's AirPods Pro", uid: "AA:BB:CC:DD:EE:FF-tsco")
    static let airPodsHFPOut = PortSnapshot(kind: .bluetoothHFP, name: "Nico's AirPods Pro", uid: "AA:BB:CC:DD:EE:FF-tsco")
    static let airPodsA2DP = PortSnapshot(kind: .bluetoothA2DP, name: "Nico's AirPods Pro", uid: "AA:BB:CC:DD:EE:FF-tacl",
                                          bluetoothHighQualityRecording: CapabilitySnapshot(supported: true, enabled: false))
    static let rodeMic = PortSnapshot(kind: .usbAudio, name: "RØDE VideoMic GO II", uid: "AppleUSBAudioEngine:RODE:1234")
    static let graceCase = PortSnapshot(kind: .usbAudio, name: "Beo Grace Case", uid: "AppleUSBAudioEngine:BO:5678")
    static let usbHeadphones = PortSnapshot(kind: .usbAudio, name: "USB-C to 3.5mm Headphone Jack Adapter", uid: "usb-adapter")
    static let graceEarbudsHFP = PortSnapshot(kind: .bluetoothHFP, name: "Beoplay Grace", uid: "11:22:33:44:55:66-tsco")
}

private func state(inputs: [PortSnapshot], outputs: [PortSnapshot], available: [PortSnapshot],
                   permission: RecordPermissionState = .granted) -> AudioSessionState {
    var state = AudioSessionState.empty(at: Date(timeIntervalSince1970: 0))
    state.route = RouteSnapshot(inputs: inputs, outputs: outputs)
    state.availableInputs = available
    state.recordPermission = permission
    state.isInputAvailable = !inputs.isEmpty
    state.isActive = true
    state.sampleRate = 48_000
    state.category = "AVAudioSessionCategoryPlayAndRecord"
    state.mode = "AVAudioSessionModeVoiceChat"
    return state
}

private func explain(_ state: AudioSessionState, profile: ProfileID = .automatic,
                     probed: [PortRef]? = nil) -> [RouteExplanation] {
    RouteExplainer.explain(ExplainerInput(state: state, activeProfile: profile, automaticDecision: nil,
                                          verification: nil, signal: .signal, health: .idle,
                                          probedBluetooth: probed))
}

// MARK: - Route change reason decoding

final class RouteChangeDecodingTests: XCTestCase {
    func testEveryDocumentedReasonHasItsOwnSentence() {
        let documented: [UInt] = [0, 1, 2, 3, 4, 6, 7, 8]
        let sentences = documented.map { RouteChangeReasonDecoder.describe(rawValue: $0) }
        XCTAssertEqual(Set(sentences).count, documented.count)
        XCTAssertEqual(RouteChangeReasonDecoder.describe(rawValue: 1), "A new audio device became available.")
        XCTAssertEqual(RouteChangeReasonDecoder.describe(rawValue: 2), "An audio device was disconnected.")
        XCTAssertTrue(RouteChangeReasonDecoder.describe(rawValue: 7).contains("no route"))
    }

    func testUndocumentedReasonSaysSoWithItsCode() {
        XCTAssertTrue(RouteChangeReasonDecoder.describe(rawValue: 5).contains("code 5"))
        XCTAssertEqual(RouteChangeReasonDecoder.shortName(rawValue: 42), "undocumented(42)")
    }

    func testRawValuesMatchTheSDK() {
        // Guards against the decoder drifting from AVAudioSession.RouteChangeReason.
        XCTAssertEqual(RouteChangeReasonDecoder.shortName(rawValue: AVAudioSessionRouteChangeReasonRaw.newDevice), "newDeviceAvailable")
        XCTAssertEqual(RouteChangeReasonDecoder.shortName(rawValue: AVAudioSessionRouteChangeReasonRaw.oldDevice), "oldDeviceUnavailable")
        XCTAssertEqual(RouteChangeReasonDecoder.shortName(rawValue: AVAudioSessionRouteChangeReasonRaw.configuration), "routeConfigurationChange")
    }

    func testOnlyDeviceChangesTriggerAReapply() {
        XCTAssertTrue(RouteChangeReasonDecoder.devicesChanged(rawValue: 1))
        XCTAssertTrue(RouteChangeReasonDecoder.devicesChanged(rawValue: 2))
        // Category changes and overrides are caused by the lab itself; reacting to them would loop.
        XCTAssertFalse(RouteChangeReasonDecoder.devicesChanged(rawValue: 3))
        XCTAssertFalse(RouteChangeReasonDecoder.devicesChanged(rawValue: 4))
        XCTAssertFalse(RouteChangeReasonDecoder.devicesChanged(rawValue: 8))
    }

    func testInterruptionDecoding() {
        XCTAssertTrue(InterruptionDecoder.title(typeRaw: 1, reasonRaw: 0, shouldResume: false).contains("phone call"))
        XCTAssertTrue(InterruptionDecoder.title(typeRaw: 1, reasonRaw: 2, shouldResume: false).contains("muted by the hardware"))
        XCTAssertTrue(InterruptionDecoder.title(typeRaw: 1, reasonRaw: 4, shouldResume: false).contains("disconnected"))
        XCTAssertTrue(InterruptionDecoder.title(typeRaw: 1, reasonRaw: nil, shouldResume: false).contains("did not give a reason"))
        XCTAssertTrue(InterruptionDecoder.title(typeRaw: 0, reasonRaw: nil, shouldResume: true).contains("may resume"))
        XCTAssertTrue(InterruptionDecoder.title(typeRaw: 0, reasonRaw: nil, shouldResume: false).contains("did not say"))
    }
}

/// The SDK's raw values, read from the real enum so the test fails if Apple renumbers them.
private enum AVAudioSessionRouteChangeReasonRaw {
    static let newDevice = AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
    static let oldDevice = AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
    static let configuration = AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue
}

// MARK: - Automatic profile selection

final class ProfileSelectionTests: XCTestCase {
    func testNothingConnectedUsesTheEarpiece() {
        let decision = ProfileSelector.automatic(availableInputs: [Ports.builtInMic], outputs: [Ports.receiver])
        XCTAssertEqual(decision.profile, .phoneReceiver)
    }

    func testAirPodsWithMicrophoneUseHandsFree() {
        let decision = ProfileSelector.automatic(availableInputs: [Ports.builtInMic, Ports.airPodsHFPIn],
                                                 outputs: [Ports.airPodsHFPOut])
        XCTAssertEqual(decision.profile, .bluetoothHandsFree)
    }

    func testUSBMicrophoneWinsEvenWithAirPods() {
        let decision = ProfileSelector.automatic(availableInputs: [Ports.builtInMic, Ports.airPodsHFPIn, Ports.rodeMic],
                                                 outputs: [Ports.airPodsHFPOut])
        XCTAssertEqual(decision.profile, .usbMicrophone)
    }

    func testOutputOnlyUSBDeviceUsesTheIPhoneMicrophone() {
        let decision = ProfileSelector.automatic(availableInputs: [Ports.builtInMic], outputs: [Ports.graceCase])
        XCTAssertEqual(decision.profile, .wiredOutputPhoneMic)
    }

    func testWiredHeadsetWithItsOwnMicrophoneIsLeftToIOS() {
        let headsetMic = PortSnapshot(kind: .headsetMic, name: "Headset Microphone", uid: "wired-mic")
        let headphones = PortSnapshot(kind: .headphones, name: "Headphones", uid: "wired-out")
        let decision = ProfileSelector.automatic(availableInputs: [Ports.builtInMic, headsetMic], outputs: [headphones])
        XCTAssertNil(decision.profile)
    }

    func testMusicOnlyBluetoothUsesTheIPhoneMicrophone() {
        let decision = ProfileSelector.automatic(availableInputs: [Ports.builtInMic], outputs: [Ports.airPodsA2DP])
        XCTAssertEqual(decision.profile, .bluetoothOutputPhoneMic)
    }

    func testInputRuleChoosesInListOrder() {
        let rule = InputRule.firstOf([.usbAudio, .builtInMic])
        XCTAssertEqual(rule.choose(from: [Ports.builtInMic, Ports.rodeMic])?.uid, Ports.rodeMic.uid)
        XCTAssertEqual(rule.choose(from: [Ports.builtInMic])?.uid, Ports.builtInMic.uid)
        XCTAssertNil(InputRule.systemChoice.choose(from: [Ports.builtInMic]))
    }

    func testProfilesThatMustKeepBluetoothOffTheMicrophoneAvoidVoiceChat() {
        // voiceChat implicitly sets allowBluetoothHFP (AVAudioSessionTypes.h), which would let a
        // headset take the microphone. These profiles must not use it.
        for id in [ProfileID.bluetoothOutputPhoneMic, .wiredOutputPhoneMic] {
            let profile = AudioProfile.profile(id)
            XCTAssertEqual(profile.request.mode, .default, "\(id)")
            XCTAssertFalse(profile.request.options.contains(.allowBluetoothHFP), "\(id)")
        }
        XCTAssertTrue(AudioProfile.profile(.wiredOutputPhoneMic).request.options.isEmpty)
    }

    func testEveryProfileIdHasExactlyOneProfile() {
        for id in ProfileID.allCases {
            XCTAssertEqual(AudioProfile.all.filter { $0.id == id }.count, 1, "\(id)")
        }
    }
}

// MARK: - Profile verification

final class ProfileVerificationTests: XCTestCase {
    func testGraceRequestGrantedWhenRouteMatches() {
        let rule = AudioProfile.profile(.wiredOutputPhoneMic).rule
        let result = ProfileVerifier.verify(rule, route: RouteSnapshot(inputs: [Ports.builtInMic], outputs: [Ports.graceCase]))
        XCTAssertEqual(result.verdict, .granted)
        XCTAssertTrue(result.sentence.contains("Beo Grace Case"))
    }

    func testGraceRequestNotGrantedWhenIOSPicksTheSpeaker() {
        let rule = AudioProfile.profile(.wiredOutputPhoneMic).rule
        let result = ProfileVerifier.verify(rule, route: RouteSnapshot(inputs: [Ports.builtInMic], outputs: [Ports.speaker]))
        XCTAssertEqual(result.verdict, .notGranted)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertTrue(result.problems[0].contains("Speaker"))
    }

    func testHandsFreeNeedsBothDirections() {
        let rule = AudioProfile.profile(.bluetoothHandsFree).rule
        let half = ProfileVerifier.verify(rule, route: RouteSnapshot(inputs: [Ports.builtInMic], outputs: [Ports.airPodsHFPOut]))
        XCTAssertEqual(half.verdict, .notGranted)
        let full = ProfileVerifier.verify(rule, route: RouteSnapshot(inputs: [Ports.airPodsHFPIn], outputs: [Ports.airPodsHFPOut]))
        XCTAssertEqual(full.verdict, .granted)
    }

    func testEmptyRouteIsNeverGranted() {
        let rule = AudioProfile.profile(.automatic).rule
        let result = ProfileVerifier.verify(rule, route: .empty)
        XCTAssertEqual(result.verdict, .notGranted)
        XCTAssertEqual(result.problems.count, 2)
    }

    func testUSBMicrophoneAcceptsAnyOutput() {
        let rule = AudioProfile.profile(.usbMicrophone).rule
        let result = ProfileVerifier.verify(rule, route: RouteSnapshot(inputs: [Ports.rodeMic], outputs: [Ports.airPodsA2DP]))
        XCTAssertEqual(result.verdict, .granted)
    }

    func testRequirementReportedWhenDeviceMissing() {
        let problem = ProfileVerifier.requirementProblem(for: AudioProfile.profile(.bluetoothHandsFree),
                                                         available: [Ports.builtInMic])
        XCTAssertEqual(problem?.verdict, .cannotApply)
        XCTAssertNil(ProfileVerifier.requirementProblem(for: AudioProfile.profile(.bluetoothHandsFree),
                                                        available: [Ports.builtInMic, Ports.airPodsHFPIn]))
        XCTAssertNil(ProfileVerifier.requirementProblem(for: AudioProfile.profile(.phoneReceiver), available: []))
    }
}

// MARK: - Explanations

final class ExplanationTests: XCTestCase {
    private func ids(_ items: [RouteExplanation]) -> Set<String> { Set(items.map(\.id)) }

    func testAirPodsOutputWithIPhoneMicrophone() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.airPodsA2DP], available: [Ports.builtInMic]))
        let item = items.first { $0.id == "bluetooth-output-phone-mic" }
        XCTAssertNotNil(item)
        XCTAssertTrue(item!.body.contains("A2DP"))
        XCTAssertTrue(item!.body.contains("hands-free"))
        // The port reports high-quality recording support, so the iOS 26 note is included.
        XCTAssertTrue(item!.body.contains("high-quality Bluetooth recording"))
    }

    func testUSBMicrophoneInAirPodsOut() {
        let items = explain(state(inputs: [Ports.rodeMic], outputs: [Ports.airPodsA2DP],
                                  available: [Ports.builtInMic, Ports.rodeMic]))
        XCTAssertTrue(ids(items).contains("usb-mic-bluetooth-out"))
        XCTAssertFalse(ids(items).contains("usb-mic-not-used"))
    }

    func testUSBMicrophoneConnectedButNotUsed() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.receiver],
                                  available: [Ports.builtInMic, Ports.rodeMic]))
        let item = items.first { $0.id == "usb-mic-not-used" }
        XCTAssertEqual(item?.action, .useUSBMicrophone)
    }

    func testWiredUSBCHeadphones() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.usbHeadphones], available: [Ports.builtInMic]))
        let item = items.first { $0.id == "wired-output" }
        XCTAssertNotNil(item)
        XCTAssertTrue(item!.body.contains("USB audio device"))
        XCTAssertTrue(item!.body.contains("iPhone microphone listens"))
    }

    func testBluetoothConnectedButNotSelected() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.receiver],
                                  available: [Ports.builtInMic, Ports.airPodsHFPIn]))
        let item = items.first { $0.id == "bluetooth-not-selected" }
        XCTAssertEqual(item?.title, "Nico's AirPods Pro is connected but not in use.")
        XCTAssertEqual(item?.action, .useBluetoothHeadset)
    }

    func testGraceCaseWithEarbudsAlsoOnBluetooth() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.graceCase],
                                  available: [Ports.builtInMic, Ports.graceEarbudsHFP]))
        let item = items.first { $0.id == "usb-case-bluetooth-conflict" }
        XCTAssertNotNil(item)
        XCTAssertEqual(item?.severity, .warning)
        XCTAssertTrue(item!.body.contains("Disconnect"))
        // The conflict replaces the generic "connected but not in use" warning.
        XCTAssertFalse(ids(items).contains("bluetooth-not-selected"))
    }

    func testGraceCaseConflictFoundByTheProbe() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.graceCase], available: [Ports.builtInMic]),
                            profile: .wiredOutputPhoneMic,
                            probed: [PortRef(Ports.graceEarbudsHFP)])
        XCTAssertTrue(ids(items).contains("usb-case-bluetooth-conflict"))
    }

    func testGraceCaseAloneSuggestsTheBluetoothCheck() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.graceCase], available: [Ports.builtInMic]),
                            profile: .wiredOutputPhoneMic)
        XCTAssertEqual(items.first { $0.id == "grace-case-usb" }?.action, .checkBluetoothEarbuds)
    }

    func testGraceEarbudsDirectlyOnBluetooth() {
        let items = explain(state(inputs: [Ports.graceEarbudsHFP], outputs: [Ports.graceEarbudsHFP],
                                  available: [Ports.builtInMic, Ports.graceEarbudsHFP]))
        XCTAssertTrue(ids(items).contains("grace-on-bluetooth"))
        XCTAssertTrue(ids(items).contains("bluetooth-hands-free"))
    }

    func testPermissionDeniedComesFirstWithSettingsAction() {
        let items = explain(state(inputs: [Ports.builtInMic], outputs: [Ports.receiver], available: [Ports.builtInMic],
                                  permission: .denied))
        XCTAssertEqual(items.first?.id, "permission-denied")
        XCTAssertEqual(items.first?.action, .openSettings)
    }

    func testDigitalZeroIsAProblem() {
        let input = ExplainerInput(state: state(inputs: [Ports.builtInMic], outputs: [Ports.receiver], available: [Ports.builtInMic]),
                                   activeProfile: .automatic, automaticDecision: nil, verification: nil,
                                   signal: .digitalZero(seconds: 4), health: .idle, probedBluetooth: nil)
        let items = RouteExplainer.explain(input)
        XCTAssertEqual(items.first?.id, "digital-zero")
        XCTAssertEqual(items.first?.severity, .problem)
    }

    func testNoTextUsesExclamationMarksOrDashes() {
        let situations = [
            state(inputs: [Ports.builtInMic], outputs: [Ports.airPodsA2DP], available: [Ports.builtInMic, Ports.rodeMic]),
            state(inputs: [Ports.builtInMic], outputs: [Ports.graceCase], available: [Ports.builtInMic, Ports.graceEarbudsHFP]),
            state(inputs: [], outputs: [], available: [], permission: .denied),
        ]
        for situation in situations {
            for item in explain(situation) {
                for text in [item.title, item.body] {
                    XCTAssertFalse(text.contains("!"), text)
                    XCTAssertFalse(text.contains("\u{2014}"), text)
                    XCTAssertFalse(text.contains("\u{2013}"), text)
                }
            }
        }
    }

    func testSummaryLine() {
        var pipeline = PipelineHealth.idle
        pipeline.engineRunning = true
        pipeline.tapInstalled = true
        let working = HealthSummary.make(state: state(inputs: [Ports.builtInMic], outputs: [Ports.graceCase], available: [Ports.builtInMic]),
                                         pipeline: pipeline, signal: .signal,
                                         verification: VerificationResult(verdict: .granted, sentence: ""), isRecovering: false)
        XCTAssertEqual(working.headline, "Working. iPhone microphone into Beo Grace Case, 48 kHz.")
        XCTAssertEqual(working.health, .excellent)

        let zero = HealthSummary.make(state: state(inputs: [Ports.builtInMic], outputs: [Ports.receiver], available: []),
                                      pipeline: pipeline, signal: .digitalZero(seconds: 5), verification: nil, isRecovering: false)
        XCTAssertEqual(zero.health, .poor)

        let rebuilding = HealthSummary.make(state: state(inputs: [], outputs: [], available: []), pipeline: pipeline,
                                            signal: .signal, verification: nil, isRecovering: true)
        XCTAssertEqual(rebuilding.health, .reconnecting)
    }
}

// MARK: - Sanitiser

final class SanitizerTests: XCTestCase {
    private func report() -> DiagnosticsReport {
        var session = state(inputs: [Ports.airPodsHFPIn], outputs: [Ports.airPodsHFPOut],
                            available: [Ports.builtInMic, Ports.airPodsHFPIn, Ports.rodeMic])
        session.route.inputs[0].channels = [ChannelSnapshot(name: "Nico's AirPods Pro", number: 0)]
        session.preferredInputUID = Ports.airPodsHFPIn.uid
        let events = [
            AudioEvent(kind: .routeChange, title: "A new audio device became available.",
                       detail: "Before: iPhone microphone into Earpiece. Now: Nico's AirPods Pro into Nico's AirPods Pro.",
                       previousRoute: RouteRef(inputs: [PortRef(Ports.builtInMic)], outputs: [PortRef(Ports.receiver)]),
                       newRoute: RouteRef(inputs: [PortRef(Ports.airPodsHFPIn)], outputs: [PortRef(Ports.airPodsHFPOut)]),
                       rawReason: 1),
            AudioEvent(kind: .probe, title: "The Bluetooth check found Beoplay Grace connected to this phone.",
                       mentioned: [PortRef(Ports.graceEarbudsHFP)]),
        ]
        let explanations = explain(session)
        return DiagnosticsReport(
            generatedAt: Date(timeIntervalSince1970: 0), includesDeviceNames: true,
            app: .init(version: "0.1.0", build: "1"),
            device: .init(model: "iPhone18,2", systemName: "iOS", systemVersion: "26.5"),
            summary: "Working. Nico's AirPods Pro into Nico's AirPods Pro, 48 kHz.",
            session: session, pipeline: .idle,
            profile: .init(active: .automatic, automaticChoice: .bluetoothHandsFree,
                           automaticReason: "A Bluetooth headset with a microphone is connected.",
                           request: AudioProfile.surveyRequest,
                           verification: VerificationResult(verdict: .granted, sentence: "iOS granted this setup: Nico's AirPods Pro into Nico's AirPods Pro.")),
            signal: .init(sentence: "The microphone hears you.", rmsDBFS: -30, peakDBFS: -12, clippedRecently: false),
            explanations: explanations, events: events)
    }

    private func json(_ report: DiagnosticsReport) throws -> String {
        String(decoding: try report.jsonData(), as: UTF8.self)
    }

    func testNamesAndUIDsAreGoneWhenSwitchIsOff() throws {
        let sanitized = DiagnosticsSanitizer.sanitize(report(), includeDeviceNames: false)
        let text = try json(sanitized)
        for secret in ["Nico", "AirPods", "RØDE", "Grace", "AA:BB:CC", "AppleUSBAudioEngine", "tsco", "Built-In Microphone"] {
            XCTAssertFalse(text.contains(secret), "export leaked \(secret)")
        }
        XCTAssertFalse(sanitized.includesDeviceNames)
        XCTAssertNil(sanitized.session.preferredInputUID)
    }

    func testAliasesAreStableWithinOneExport() throws {
        let sanitized = DiagnosticsSanitizer.sanitize(report(), includeDeviceNames: false)
        XCTAssertEqual(sanitized.session.route.inputs[0].name, "Bluetooth headset 1")
        XCTAssertEqual(sanitized.session.route.outputs[0].name, "Bluetooth headset 1")
        XCTAssertEqual(sanitized.session.availableInputs.map(\.name),
                       ["iPhone microphone", "Bluetooth headset 1", "USB audio device 1"])
        XCTAssertEqual(sanitized.events[0].newRoute?.inputs.first?.name, "Bluetooth headset 1")
        XCTAssertTrue(sanitized.events[0].detail!.contains("Bluetooth headset 1 into Bluetooth headset 1"))
        XCTAssertEqual(sanitized.summary, "Working. Bluetooth headset 1 into Bluetooth headset 1, 48 kHz.")
        XCTAssertEqual(sanitized.session.route.inputs[0].channels.first?.name, "Channel 1")
    }

    func testNamesKeptButUIDsRemovedWhenSwitchIsOn() throws {
        let sanitized = DiagnosticsSanitizer.sanitize(report(), includeDeviceNames: true)
        let text = try json(sanitized)
        XCTAssertTrue(text.contains("Nico's AirPods Pro"))
        XCTAssertFalse(text.contains("AA:BB:CC"))
        XCTAssertFalse(text.contains("AppleUSBAudioEngine"))
        XCTAssertTrue(sanitized.session.availableInputs.allSatisfy { $0.uid == nil })
    }

    func testExportContainsNoAudio() throws {
        let text = try json(DiagnosticsSanitizer.sanitize(report(), includeDeviceNames: false))
        XCTAssertFalse(text.contains("samples"))
        XCTAssertTrue(text.contains(DiagnosticsReport.schema))
    }
}

// MARK: - Level meter maths

final class LevelMathTests: XCTestCase {
    func testFullScaleSineIsMinusThreeDB() {
        let samples = (0..<48_000).map { Float(sin(2 * Double.pi * 1000 * Double($0) / 48_000)) }
        let stats = LevelMath.stats(samples)
        XCTAssertEqual(stats.rmsDB, -3.01, accuracy: 0.05)
        XCTAssertEqual(stats.peakDB, 0, accuracy: 0.01)
        XCTAssertTrue(stats.clipped)
        XCTAssertFalse(stats.allZero)
    }

    func testHalfScaleSquareWave() {
        let samples = (0..<1000).map { $0 % 2 == 0 ? Float(0.5) : Float(-0.5) }
        let stats = LevelMath.stats(samples)
        XCTAssertEqual(stats.rmsDB, -6.02, accuracy: 0.01)
        XCTAssertEqual(stats.peakDB, -6.02, accuracy: 0.01)
        XCTAssertFalse(stats.clipped)
    }

    func testDigitalSilenceIsFlaggedAndFloored() {
        let stats = LevelMath.stats([Float](repeating: 0, count: 512))
        XCTAssertTrue(stats.allZero)
        XCTAssertEqual(stats.rmsDB, LevelMath.floorDB)
        XCTAssertEqual(LevelMath.decibels(.nan), LevelMath.floorDB)
        XCTAssertEqual(LevelMath.decibels(-1), LevelMath.floorDB)
    }

    func testTinyNoiseIsNotZero() {
        var samples = [Float](repeating: 0, count: 512)
        samples[100] = 1e-6
        XCTAssertFalse(LevelMath.stats(samples).allZero)
    }

    func testEmptyBuffer() {
        XCTAssertEqual(LevelMath.stats([]), .empty)
    }

    func testCombineWeightsByFrames() {
        let loud = LevelMath.Stats(rms: 1, peak: 1, frameCount: 100, allZero: false, clipped: true)
        let silent = LevelMath.Stats(rms: 0, peak: 0, frameCount: 300, allZero: true, clipped: false)
        let combined = LevelMath.combine([loud, silent])
        XCTAssertEqual(combined.rms, 0.5, accuracy: 0.0001)
        XCTAssertEqual(combined.frameCount, 400)
        XCTAssertFalse(combined.allZero)
        XCTAssertTrue(combined.clipped)
    }

    func testMeterFraction() {
        XCTAssertEqual(LevelMath.meterFraction(db: -60), 0)
        XCTAssertEqual(LevelMath.meterFraction(db: -30), 0.5, accuracy: 0.0001)
        XCTAssertEqual(LevelMath.meterFraction(db: 0), 1)
        XCTAssertEqual(LevelMath.meterFraction(db: 6), 1)
    }

    func testToneSequenceChannels() {
        let rate = 8_000.0
        let (left, right) = ToneSequence.samples(sampleRate: rate)
        let segments = ToneSequence.segments
        func slice(_ channel: [Float], _ segment: ToneSequence.Segment) -> [Float] {
            Array(channel[Int(segment.start * rate)..<Int((segment.start + segment.duration) * rate)])
        }
        XCTAssertFalse(LevelMath.stats(slice(left, segments[0])).allZero)
        XCTAssertTrue(LevelMath.stats(slice(right, segments[0])).allZero)
        XCTAssertTrue(LevelMath.stats(slice(left, segments[1])).allZero)
        XCTAssertFalse(LevelMath.stats(slice(right, segments[1])).allZero)
        XCTAssertFalse(LevelMath.stats(slice(left, segments[2])).allZero)
        XCTAssertFalse(LevelMath.stats(slice(right, segments[2])).allZero)
        XCTAssertLessThan(LevelMath.stats(left).peak, 0.31)
        XCTAssertEqual(ToneSequence.segment(at: 0.1)?.side, .left)
        XCTAssertNil(ToneSequence.segment(at: ToneSequence.toneDuration + 0.1))
    }
}

// MARK: - Silence versus zero buffers

final class SignalWatchdogTests: XCTestCase {
    private let zero = LevelMath.Stats(rms: 0, peak: 0, frameCount: 1024, allZero: true, clipped: false)
    private let roomNoise = LevelMath.Stats(rms: 0.0003, peak: 0.001, frameCount: 1024, allZero: false, clipped: false) // about -70 dBFS
    private let speech = LevelMath.Stats(rms: 0.05, peak: 0.3, frameCount: 1024, allZero: false, clipped: false) // about -26 dBFS

    private func run(_ batch: LevelMath.Stats?, seconds: Double, from start: Double = 0,
                     watchdog: inout SignalWatchdog) -> SignalState {
        var state = SignalState.waitingForFirstBuffer
        var time = start
        while time <= start + seconds {
            state = watchdog.ingest(batch, at: time)
            time += 0.1
        }
        return state
    }

    func testAllZeroBuffersAreDigitalZeroNotSilence() {
        var watchdog = SignalWatchdog()
        let state = run(zero, seconds: 4, watchdog: &watchdog)
        guard case .digitalZero(let seconds) = state else { return XCTFail("got \(state)") }
        XCTAssertGreaterThanOrEqual(seconds, 3)
    }

    func testQuietRoomIsQuietNotZero() {
        var watchdog = SignalWatchdog()
        let state = run(roomNoise, seconds: 4, watchdog: &watchdog)
        guard case .quiet = state else { return XCTFail("got \(state)") }
    }

    func testSpeechIsSignal() {
        var watchdog = SignalWatchdog()
        XCTAssertEqual(run(speech, seconds: 4, watchdog: &watchdog), .signal)
    }

    func testNoBuffersAtAll() {
        var watchdog = SignalWatchdog()
        let state = run(nil, seconds: 4, watchdog: &watchdog)
        guard case .noBuffers = state else { return XCTFail("got \(state)") }
    }

    func testBuffersThatStop() {
        var watchdog = SignalWatchdog()
        _ = run(speech, seconds: 2, watchdog: &watchdog)
        let state = run(nil, seconds: 4, from: 2.1, watchdog: &watchdog)
        guard case .noBuffers = state else { return XCTFail("got \(state)") }
    }

    func testNotReportedBeforeTheAlarmTime() {
        var watchdog = SignalWatchdog()
        XCTAssertFalse(run(zero, seconds: 2, watchdog: &watchdog).isProblem)
        var waiting = SignalWatchdog()
        XCTAssertEqual(run(nil, seconds: 2, watchdog: &waiting), .waitingForFirstBuffer)
    }

    func testRecoversWhenSoundReturns() {
        var watchdog = SignalWatchdog()
        _ = run(zero, seconds: 4, watchdog: &watchdog)
        XCTAssertEqual(watchdog.ingest(speech, at: 4.2), .signal)
    }
}

// MARK: - Event log

final class EventLogTests: XCTestCase {
    func testKeepsOnlyTheLast200() {
        var log = AudioEventLog()
        for index in 0..<250 { log.append(AudioEvent(kind: .routeChange, title: "event \(index)")) }
        XCTAssertEqual(log.events.count, 200)
        XCTAssertEqual(log.events.first?.title, "event 50")
        XCTAssertEqual(log.events.last?.title, "event 249")
    }

    func testRoundTripsThroughJSON() throws {
        var log = AudioEventLog(capacity: 5)
        log.append(AudioEvent(date: Date(timeIntervalSince1970: 1_000), kind: .interruptionBegan, title: "x", rawReason: 0))
        let decoded = try AudioEventLog.decode(log.encoded(), capacity: 5)
        XCTAssertEqual(decoded.events, log.events)
    }
}
