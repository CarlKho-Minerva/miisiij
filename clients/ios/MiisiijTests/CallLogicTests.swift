import XCTest
@testable import Miisiij

final class CallLogicTests: XCTestCase {

    // MARK: Heartbeat codec

    func testHeartbeatEncodesTheDocumentedShape() {
        let data = Heartbeat(rxAudioAgeMs: 1234, mic: .on).encoded()
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"v":1,"rx_audio_age_ms":1234,"mic":"on"}"#)
        XCTAssertEqual(String(decoding: Heartbeat(rxAudioAgeMs: -5, mic: .blocked).encoded(), as: UTF8.self),
                       #"{"v":1,"rx_audio_age_ms":0,"mic":"blocked"}"#)
    }

    func testHeartbeatRoundTripAndWebShapes() {
        for mic in [MicReport.on, .muted, .blocked, .silent] {
            XCTAssertEqual(Heartbeat.decode(Heartbeat(rxAudioAgeMs: 42, mic: mic).encoded()), Heartbeat(rxAudioAgeMs: 42, mic: mic))
        }
        // A browser may send a fractional age and extra fields, in any key order.
        XCTAssertEqual(Heartbeat.decode(Data(#"{"mic":"muted","extra":true,"rx_audio_age_ms":250.7,"v":1}"#.utf8)),
                       Heartbeat(rxAudioAgeMs: 250, mic: .muted))
    }

    func testHeartbeatRejectsBadInput() {
        let bad = [
            #"{"v":2,"rx_audio_age_ms":1,"mic":"on"}"#,
            #"{"v":1,"rx_audio_age_ms":-1,"mic":"on"}"#,
            #"{"v":1,"rx_audio_age_ms":"5","mic":"on"}"#,
            #"{"v":1,"rx_audio_age_ms":5,"mic":"loud"}"#,
            #"{"v":1,"mic":"on"}"#,
            #"[1,2,3]"#,
            "not json",
            "{\"v\":1,\"rx_audio_age_ms\":1,\"mic\":\"on\",\"pad\":\"" + String(repeating: "x", count: 600) + "\"}",
        ]
        for text in bad { XCTAssertNil(Heartbeat.decode(Data(text.utf8)), text) }
    }

    func testEnergyWatchAge() {
        var watch = EnergyWatch(startedAt: 100)
        XCTAssertEqual(watch.ageMs(at: 102), 2000)        // nothing yet: since the start
        watch.ingest(totalEnergy: 0.5, at: 103)
        XCTAssertEqual(watch.ageMs(at: 104), 1000)
        watch.ingest(totalEnergy: 0.5, at: 110)           // no rise: still 103
        XCTAssertEqual(watch.ageMs(at: 110), 7000)
        watch.ingest(totalEnergy: 0.6, at: 111)
        XCTAssertEqual(watch.ageMs(at: 111), 0)
    }

    // MARK: "They cannot hear you" decision table

    private func input(mic: LocalMicState = .on, connected: Bool = true, reconnecting: Bool = false,
                       sending: Bool = true, beat: Heartbeat? = Heartbeat(rxAudioAgeMs: 100, mic: .on),
                       age: TimeInterval? = 1) -> HearingInput {
        HearingInput(mic: mic, connected: connected, reconnecting: reconnecting, sendingPackets: sending,
                     remotes: [RemoteHearing(name: "Mira", heartbeat: beat, heartbeatAge: age)])
    }

    func testHearingDecisionTable() {
        typealias Row = (HearingInput, HearingFix?, String?)
        let rows: [Row] = [
            (input(), nil, nil),
            (input(mic: .mutedByYou), .unmute, "Mira can't hear you. You muted your microphone."),
            (input(mic: .noPermission), .openSettings, "Mira can't hear you. Microphone access for Miisiij is off in Settings."),
            (input(mic: .mutedBySystem("A phone call took over.")), .reapplyAudio,
             "Mira can't hear you. Your microphone is muted by iOS. A phone call took over."),
            (input(mic: .notSending), .restartMicrophone, "Mira can't hear you. Your microphone stopped sending."),
            (input(mic: .silent(seconds: 3)), nil, nil),
            (input(mic: .silent(seconds: 8)), .reapplyAudio, "Mira can't hear you. Your microphone has sent no sound for 8 seconds."),
            (input(reconnecting: true), nil, "Mira can't hear you right now. The connection is being restored."),
            (input(sending: false), .restartMicrophone, "Mira can't hear you. Your audio is not leaving this phone."),
            (input(beat: Heartbeat(rxAudioAgeMs: 9000, mic: .on)), .restartMicrophone,
             "Mira can't hear you. Nothing from your microphone has reached them for 9 seconds."),
            // A stale heartbeat is not trusted.
            (input(beat: Heartbeat(rxAudioAgeMs: 9000, mic: .on), age: 20), nil, nil),
            // Just under the threshold is fine.
            (input(beat: Heartbeat(rxAudioAgeMs: 5999, mic: .on)), nil, nil),
            // No heartbeat at all (an older client): nothing is claimed.
            (input(beat: nil, age: nil), nil, nil),
            // Not connected yet: nothing is claimed.
            (input(mic: .mutedByYou, connected: false), nil, nil),
        ]
        for (index, row) in rows.enumerated() {
            let verdict = HearingDecider.decide(row.0)
            if let sentence = row.2 {
                XCTAssertEqual(verdict, .cannotHear(sentence: sentence, fix: row.1), "row \(index)")
            } else {
                XCTAssertEqual(verdict, .fine, "row \(index)")
            }
        }
    }

    func testHearingNamesInGroups() {
        let deaf = Heartbeat(rxAudioAgeMs: 7000, mic: .on)
        let fine = Heartbeat(rxAudioAgeMs: 10, mic: .on)
        let result = HearingDecider.decide(HearingInput(mic: .on, connected: true, reconnecting: false, sendingPackets: true, remotes: [
            RemoteHearing(name: "Mira", heartbeat: deaf, heartbeatAge: 1),
            RemoteHearing(name: "Lola", heartbeat: fine, heartbeatAge: 1),
            RemoteHearing(name: "Jun", heartbeat: deaf, heartbeatAge: 1),
        ]))
        XCTAssertEqual(result, .cannotHear(sentence: "Mira and Jun can't hear you. Nothing from your microphone has reached them for 7 seconds.",
                                           fix: .restartMicrophone))
        XCTAssertEqual(HearingDecider.names(["A", "B", "C", "D"]), "A and 3 others")
        XCTAssertEqual(HearingDecider.names([]), "The other person")
    }

    func testMicStateReportsAndSentences() {
        XCTAssertEqual(LocalMicState.on.report, .on)
        XCTAssertEqual(LocalMicState.mutedByYou.report, .muted)
        XCTAssertEqual(LocalMicState.mutedBySystem("x").report, .blocked)
        XCTAssertEqual(LocalMicState.noPermission.report, .blocked)
        XCTAssertEqual(LocalMicState.silent(seconds: 4).report, .silent)
        XCTAssertEqual(LocalMicState.silent(seconds: 4).sentence, "No sound from your microphone for 4 seconds.")
    }

    // MARK: Statistics derivation

    func testStatsDerivation() {
        var previous = StatsSample(at: 10)
        previous.audioPacketsReceived = 1000
        previous.audioPacketsLost = 10
        previous.audioBytesReceived = 100_000
        previous.audioBytesSent = 50_000
        var current = StatsSample(at: 12)
        current.audioPacketsReceived = 1098
        current.audioPacketsLost = 12
        current.audioBytesReceived = 108_000      // 8000 bytes in 2 s = 32 kbit/s
        current.audioBytesSent = 56_000           // 6000 bytes in 2 s = 24 kbit/s
        current.roundTripTime = 0.0425
        current.audioJitter = 0.012
        current.audioConcealedSamples = 480
        current.audioTotalSamplesReceived = 48_000
        current.candidateType = "relay"
        current.candidateProtocol = "tcp"
        current.videoWidth = 1280
        current.videoHeight = 720
        current.videoFPS = 29.6
        current.audioCodec = "Opus"
        let f = StatsDeriver.figures(previous: previous, current: current, reconnecting: false)
        XCTAssertEqual(f.roundTripMs, 43)
        XCTAssertEqual(f.jitterMs, 12)
        XCTAssertEqual(f.bitrateInKbps, 32)
        XCTAssertEqual(f.bitrateOutKbps, 24)
        XCTAssertEqual(f.lossInPercent!, 2.0, accuracy: 0.001)      // 2 lost of 100
        XCTAssertEqual(f.concealedPercent!, 1.0, accuracy: 0.001)
        XCTAssertEqual(f.path, "Relayed through the server, TCP")
        XCTAssertEqual(f.resolution, "1280×720")
        XCTAssertEqual(f.fps, 30)
        XCTAssertEqual(f.quality, .good)                             // 2% loss
    }

    func testFirstSampleHasNoRates() {
        let f = StatsDeriver.figures(previous: nil, current: StatsSample(at: 1), reconnecting: false)
        XCTAssertNil(f.bitrateInKbps)
        XCTAssertNil(f.lossInPercent)
        XCTAssertEqual(f.quality, .excellent)
        XCTAssertEqual(StatsDeriver.figures(previous: nil, current: StatsSample(at: 1), reconnecting: true).quality, .reconnecting)
    }

    func testQualityClassification() {
        func level(loss: Double? = nil, rtt: Int? = nil, jitter: Int? = nil) -> ConnectionHealthLevel {
            var f = CallHealthFigures()
            f.lossInPercent = loss
            f.roundTripMs = rtt
            f.jitterMs = jitter
            return StatsDeriver.classify(f)
        }
        XCTAssertEqual(level(loss: 0, rtt: 40, jitter: 5), .excellent)
        XCTAssertEqual(level(loss: 1.5), .good)
        XCTAssertEqual(level(rtt: 450), .weak)
        XCTAssertEqual(level(jitter: 60), .weak)
        XCTAssertEqual(level(loss: 12), .poor)
        XCTAssertEqual(level(rtt: 900), .poor)
    }

    func testQualitySentences() {
        XCTAssertEqual(StatsDeriver.sentence(level: .weak, videoReduced: true, videoOn: true),
                       "Weak network. Video reduced. Voice quality protected.")
        XCTAssertEqual(StatsDeriver.sentence(level: .weak, videoReduced: false, videoOn: false), "Weak network. Voice quality protected.")
        XCTAssertEqual(StatsDeriver.pathDescription(type: "host", transport: "udp"), "Direct, same network, UDP")
        XCTAssertEqual(StatsDeriver.pathDescription(type: "srflx", transport: nil), "Direct")
        XCTAssertNil(StatsDeriver.pathDescription(type: nil, transport: "udp"))
    }

    // MARK: Audio order, profiles, routes

    func testAudioOrderCheck() {
        typealias S = CallDiagnosticsRecord.Step
        XCTAssertTrue(CallDiagnosticsRecord.audioOrderIsValid([
            S(step: "category set without activation", atMs: 1), S(step: "callkit didActivate", atMs: 900),
            S(step: "engine availability on", atMs: 950), S(step: "engine willEnable", atMs: 960), S(step: "engine willStart", atMs: 970),
        ]))
        XCTAssertFalse(CallDiagnosticsRecord.audioOrderIsValid([
            S(step: "category set without activation", atMs: 1), S(step: "engine willStart", atMs: 5), S(step: "callkit didActivate", atMs: 9),
        ]))
        // After CallKit deactivates (a held call), the engine must not start again until reactivated.
        XCTAssertFalse(CallDiagnosticsRecord.audioOrderIsValid([
            S(step: "callkit didActivate", atMs: 1), S(step: "callkit didDeactivate", atMs: 5), S(step: "engine willStart", atMs: 9),
        ]))
    }

    func testCallProfileResolver() {
        let speaker = PortSnapshot(kind: .builtInReceiver, name: "Receiver")
        let mic = PortSnapshot(kind: .builtInMic, name: "iPhone Microphone")
        let audioOnly = CallProfileResolver.resolve(profile: .automatic, video: false, availableInputs: [mic], outputs: [speaker])
        XCTAssertEqual(audioOnly.decision?.profile, .phoneReceiver)
        let video = CallProfileResolver.resolve(profile: .automatic, video: true, availableInputs: [mic], outputs: [speaker])
        XCTAssertEqual(video.decision?.profile, .phoneSpeaker)
        XCTAssertEqual(video.request.outputOverride, .speaker)
        let usb = PortSnapshot(kind: .usbAudio, name: "Beoplay Grace Case")
        let grace = CallProfileResolver.resolve(profile: .automatic, video: true, availableInputs: [mic], outputs: [usb])
        XCTAssertEqual(grace.decision?.profile, .wiredOutputPhoneMic)
        let fixed = CallProfileResolver.resolve(profile: .bluetoothHandsFree, video: false, availableInputs: [], outputs: [])
        XCTAssertNil(fixed.decision)
        XCTAssertEqual(fixed.request, AudioProfile.profile(.bluetoothHandsFree).request)
    }

    func testRouteWordsAndChangeSentences() {
        let grace = PortSnapshot(kind: .usbAudio, name: "Beoplay Grace Case")
        let mic = PortSnapshot(kind: .builtInMic, name: "iPhone Microphone")
        XCTAssertEqual(RouteWords.output(grace), "Beoplay Grace Case, USB-C")
        XCTAssertEqual(RouteWords.input(mic), "iPhone microphone")
        let airpods = PortRef(kind: .bluetoothHFP, name: "AirPods Pro")
        let change = CallRouteChange(previous: RouteRef(inputs: [airpods], outputs: [airpods]),
                                     now: RouteRef(inputs: [PortRef(mic)], outputs: [PortRef(kind: .builtInReceiver, name: "Receiver")]),
                                     reasonRaw: 2, at: Date())
        XCTAssertEqual(change.sentence, "AirPods Pro disconnected. Sound now plays through Earpiece. iPhone microphone is the microphone now.")
        let same = CallRouteChange(previous: RouteRef(inputs: [PortRef(mic)], outputs: []), now: RouteRef(inputs: [PortRef(mic)], outputs: []),
                                   reasonRaw: 8, at: Date())
        XCTAssertNil(same.sentence)
    }

    // MARK: Push

    func testPushTokenAndPayload() {
        XCTAssertEqual(PushRegistration.hex(Data([0x00, 0xab, 0x10, 0xff])), "00ab10ff")
        let args = PushRegistration.arguments(voipToken: Data([1, 2]), bundleID: "com.example", environment: "development")
        XCTAssertEqual(args["platform"] as? String, "ios")
        XCTAssertEqual(args["apns_voip_token"] as? String, "0102")
        XCTAssertEqual(args["environment"] as? String, "development")
        XCTAssertEqual(args["bundle_id"] as? String, "com.example")
        XCTAssertNil(args["apns_token"])
        XCTAssertTrue(PushRegistration.isCallPayload(["miisiij": "call"]))
        XCTAssertFalse(PushRegistration.isCallPayload(["aps": ["alert": "x"]]))
        XCTAssertFalse(PushRegistration.isCallPayload(["miisiij": "message"]))
        XCTAssertEqual(PushRegistration.environment, "development")   // tests run Debug
    }

    // MARK: Diagnostics records

    @MainActor
    func testRecordVerdictAndPrivacy() throws {
        let recorder = CallRecorder(direction: "outgoing", video: false, group: false)
        recorder.accepted()
        recorder.e2eeVerified()
        recorder.firstAudio()
        recorder.routeChange(CallRouteChange(previous: nil,
                                             now: RouteRef(inputs: [PortRef(kind: .builtInMic, name: "iPhone Microphone")],
                                                           outputs: [PortRef(kind: .bluetoothA2DP, name: "Nico's AirPods Pro")]),
                                             reasonRaw: 1, at: Date()))
        recorder.event("Nico's AirPods Pro connected")
        var figures = CallHealthFigures()
        figures.quality = .excellent
        recorder.sample(figures: figures, mic: "on", hearing: nil, at: 0)
        let record = recorder.finish(outcome: "hangup")
        XCTAssertEqual(record.verdict, "Worked.")
        let json = String(decoding: try record.jsonData(), as: UTF8.self)
        XCTAssertFalse(json.contains("Nico"), "device names must be replaced")
        XCTAssertTrue(json.contains("Bluetooth headphones 1"))
        let decoded = try CallDiagnosticsRecord.decode(try record.jsonData())
        XCTAssertEqual(decoded.id, record.id)
        XCTAssertEqual(decoded.samples, record.samples)
        XCTAssertEqual(decoded.routeChanges, record.routeChanges)

        var failed = record
        failed.encryptionConfirmed = false
        failed.errors = [.init(atS: 1, text: "encryption not confirmed")]
        XCTAssertEqual(CallDiagnosticsRecord.verdict(for: failed), "Not connected: encryption could not be confirmed.")
    }

    func testCallURLPolicy() {
        XCTAssertTrue(CallSession.isAllowedCallURL("wss://calls.example.org"))
        XCTAssertTrue(CallSession.isAllowedCallURL("ws://127.0.0.1:7900"))   // Debug build
        XCTAssertFalse(CallSession.isAllowedCallURL("ftp://x"))
        XCTAssertFalse(CallSession.isAllowedCallURL("not a url"))
    }
}
