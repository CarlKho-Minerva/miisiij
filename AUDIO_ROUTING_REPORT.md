# Miisiij audio routing report

Written 2026-12-09, alongside the first iOS build of the Audio Lab. It covers four things: what Apple's public audio APIs allow and forbid for each configuration we care about, what the lab implements, what was verified in the simulator, and a hands-on checklist to run on a real iPhone for each piece of hardware.

Every claim about iOS below names its source. "Header" means the iOS 26.5 SDK installed with Xcode 26.6, under `/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/`. Line numbers refer to that SDK. Anything that could not be confirmed from a header, or by running it, is marked **unconfirmed**. Nothing in this report has been tested on a physical iPhone with real accessories yet. That is what the checklist at the end is for.

## 1. What the iOS APIs allow, configuration by configuration

### Ground rules that apply to every configuration

A call needs input and output at once, so every profile uses the `playAndRecord` category. Inside that category, three things decide where the sound goes.

**The mode has side effects that are easy to miss.** Mode `voiceChat` "has the side effect of setting AVAudioSessionCategoryOptionAllowBluetoothHFP" (AVAudioSessionTypes.h, line 141). Mode `videoChat` sets both AllowBluetoothHFP and DefaultToSpeaker (same file, lines 168 to 170). So a call app that asks for `voiceChat` has invited every Bluetooth headset to take the microphone, whether it meant to or not. This is the most important single fact for the AirPods and Beo Grace cases.

**The Bluetooth options have new names in this SDK.** The old `AVAudioSessionCategoryOptionAllowBluetooth` is deprecated, with `AVAudioSessionCategoryOptionAllowBluetoothHFP` as its replacement and the same value, 0x4 (AVAudioSessionTypes.h, lines 468 to 487). In Swift these are `.allowBluetoothHFP` and `.allowBluetoothA2DP`. The code uses the new name.

- `allowBluetoothHFP` in `playAndRecord` lets a paired hands-free device "appear as an available route for input, while playing through the category-appropriate output" (lines 471 to 479). It is off by default.
- `allowBluetoothA2DP` in `playAndRecord` lets an A2DP device "appear as an available route for output, while recording through the category-appropriate input" (lines 519 to 525). It is off by default. In `record` and `multiRoute` it cannot be turned on (line 528).
- With both set, "in cases where a single Bluetooth device supports both HFP and A2DP, the HFP ports will be given a higher priority for routing. For HFP and A2DP ports on separate hardware devices, the last-in wins rule applies" (lines 534 to 538).

**An app can ask, but iOS decides.** `setPreferredInput` takes only a port from `availableInputs`. If that port is already in the route it has no effect; otherwise it "will initiate a route change" (AVAudioSession.h, lines 146 to 154). `availableInputs` "only applies to the session's current category and mode" (AVAudioSession.h, line 458). That is why a Bluetooth headset is invisible to an app whose options do not allow Bluetooth. Output has no general picker in the API. `overrideOutputAudioPort` can only force the built-in speaker, only in `playAndRecord`, and only "until the current route changes" (AVAudioSession.h, lines 132 to 143). Every other output choice belongs to iOS and to the person, through the system route picker (`AVRoutePickerView`, AVKit). There is no public API that lists available outputs. For that reason the lab never claims a configuration works because it asked for it. It reads `currentRoute` back and says what iOS actually did.

**There is a new input picker in iOS 26.** AVKit adds `AVInputPickerInteraction` (AVInputPickerInteraction.h, available from iOS 26.0, lines 17 and 57). It is a `UIInteraction` that presents the system's own microphone picker for a given audio session. With a session that cannot record, "the input list will be empty" (line 87). AVFAudio also adds `AVAudioSessionAvailableInputsChangeNotification` in iOS 26.0 (AVAudioSessionTypes.h, line 363). The lab uses both, behind `#available(iOS 26.0, *)`.

**There is a new high-quality Bluetooth microphone option in iOS 26.** `AVAudioSessionCategoryOptionBluetoothHighQualityRecording` (iOS 26.0, AVAudioSessionTypes.h, lines 581 to 602) enables "full-bandwidth audio in both input & output directions, if the Bluetooth route supports it (e.g. certain AirPods models)". It works only with mode `default`. Per port, support and state are reported through `AVAudioSessionPortDescription.bluetoothMicrophoneExtension.highQualityRecording` (AVAudioSessionRoute.h, lines 140 to 150 and 230). Apple's own note says it "may increase input latency when enabled and is therefore not recommended for real-time communication usage" (line 597). So the lab reports the capability but does not use it for calls. Two more additions are iOS 26.2 only: `AVAudioSessionCategoryOptionFarFieldInput` (line 579) and `AVAudioSessionModeDualRoute` (line 213), which is valid only with `multiRoute`. Neither is used. The lab reads the far-field capability for display.

**A muted microphone delivers zeros, not silence.** A session can stay active while the built-in microphone is muted in hardware, and then "microphone sample buffers would continue to be produced but all microphone samples would have a value of zero" (AVAudioSessionTypes.h, lines 545 to 554). This is why the lab tells a buffer of exact zeros (something upstream muted it) apart from a quiet but live microphone (a real noise floor).

### Configuration by configuration

| Configuration | What the API allows | Source | Status |
|---|---|---|---|
| iPhone microphone and earpiece | Default for `playAndRecord` with no Bluetooth options and no override. | AVAudioSessionTypes.h, DefaultToSpeaker note, lines 489 to 495 | Confirmed by header |
| iPhone microphone and speaker | `overrideOutputAudioPort(.speaker)`, or `.defaultToSpeaker`, which applies "when no other audio route is connected". | AVAudioSession.h, lines 132 to 143; AVAudioSessionTypes.h, lines 489 to 495 | Confirmed by header |
| AirPods (or another headset) both ways | `allowBluetoothHFP` (or mode `voiceChat`), then the HFP port as preferred input. | AVAudioSessionTypes.h, lines 141, 471 to 487 | Confirmed by header |
| AirPods output with the iPhone microphone | `allowBluetoothA2DP` without `allowBluetoothHFP` and with mode `default` (not `voiceChat`, because of its HFP side effect), then the built-in microphone as preferred input. The header says A2DP output is allowed "while recording through the category-appropriate input". | AVAudioSessionTypes.h, lines 141, 519 to 525 | Allowed by header. Whether AirPods really stay in A2DP while the built-in microphone records is **unconfirmed** until tested on the phone |
| The trade-off in sound quality | A2DP carries one direction at music quality. HFP carries both directions, and in practice at a narrower bandwidth. The header says nothing about HFP bandwidth. The iOS 26 high-quality option exists because ordinary HFP is not full bandwidth (line 582). | AVAudioSessionTypes.h, lines 581 to 602 for the iOS 26 option | The narrowband claim is general Bluetooth knowledge, **unconfirmed** from headers |
| USB-C microphone in, AirPods out | A USB input appears in `availableInputs` and can be the preferred input. With `allowBluetoothA2DP` and mode `default`, A2DP output and a non-Bluetooth input are allowed together. | AVAudioSession.h, lines 146 to 154; AVAudioSessionTypes.h, lines 519 to 525 | Allowed by header. Not tested with a RØDE microphone, so **unconfirmed** in practice |
| Wired USB-C headphones | They appear as `USBAudio` ports (or `Headphones` and `HeadsetMic` through an analogue adapter). With no microphone on them, the built-in microphone is the input. That wired output takes priority over the earpiece is long-standing iOS behaviour ("last in wins"), but no header in this SDK states it for wired devices. | AVAudioSessionTypes.h, lines 30 to 37, 63 to 64 | Port types confirmed. Priority over the earpiece **unconfirmed** from headers |
| Bluetooth device connected but not selected | Visible only when the options allow it: an HFP device appears in `availableInputs` only with `allowBluetoothHFP`. Under a setup without Bluetooth options, the app cannot see it at all. | AVAudioSession.h, line 458; AVAudioSessionTypes.h, lines 471 to 479 | Confirmed by header |
| USB output with the iPhone microphone (Beo Grace case) | See the next section. | | Partly confirmed, partly **unconfirmed** |
| Arbitrary input and output pairs | Not offered. The only category that lets an app address outputs separately is `multiRoute`, and there "input is limited to the last-in input port", while the built-in speaker "is only allowed to be used when there are no other eligible outputs connected". | AVAudioSessionTypes.h, lines 112 to 124 | Confirmed by header. Not used, because a call needs one coherent route and voice processing |

### The Beoplay Grace case over USB-C

The goal for this case is sound out through the case over USB, with the iPhone's built-in microphone as input. Here is what the API says, and what it leaves open.

1. **The request the lab makes.** Category `playAndRecord`, mode `default`, **no** category options (no `allowBluetoothHFP`, no `allowBluetoothA2DP`), preferred input = the built-in microphone port, output override = none. This is the profile "USB or wired output with the iPhone microphone" in `AudioProfiles.swift`.
2. **Why mode `default` and no Bluetooth options.** Mode `voiceChat` would quietly turn on `allowBluetoothHFP` (line 141). If the Grace earbuds are paired with the phone, HFP gets priority (lines 534 to 538), and the route would jump to the earbuds over Bluetooth instead of the case. With no Bluetooth options, no Bluetooth device can take the route at the audio-session level.
3. **Does the output stay on USB when the preferred input is the built-in microphone?** The header only says `setPreferredInput` changes the input. It does not say what happens to the output. The case exposes no microphone over USB (found by testing the case on computers), so the built-in microphone is the only input on offer, and iOS is expected to keep output on the case. This is **unconfirmed**. The lab does not assume it: after applying the profile it reads `currentRoute` and shows either "iOS granted this setup: iPhone microphone into Beo Grace Case." or "iOS did not grant this setup. It is using X into Y instead.", with the reason.
4. **Can `overrideOutputAudioPort` help?** No. It can only force the built-in speaker (AVAudioSession.h, lines 132 to 143). The lab sets it to `.none` in this profile, so a leftover speaker override cannot pull sound off the case.
5. **The "earbuds also on Bluetooth" conflict.** According to Bang & Olufsen's support article, as it was reported for this work, the case only passes USB sound on when the earbuds have no active Bluetooth call or audio link. The article itself was not checked for this report, so treat that as reported, not confirmed. The audio session can only see Bluetooth devices when its options allow them (point 2), so in the Grace setup the earbuds are invisible. The lab handles this in two ways:
   - If any Bluetooth device is visible at the same time as a USB output (in `availableInputs` or in the route), it shows "Bluetooth earbuds are also connected to this phone" and tells you to disconnect them in Settings.
   - The "Check for Bluetooth earbuds" button (on the Grace explanation card, and in Details under Recovery) briefly switches the session to `allowBluetoothHFP` plus `allowBluetoothA2DP` with mode `default`, lists every Bluetooth input and output iOS then reports, and puts the Grace setup back. Sound may jump to the earbuds for a moment while it does this. Whether a music-only (A2DP-only) link is always visible this way is **unconfirmed**. An A2DP device appears only as an output, and only if iOS routes to it.
6. **What iOS will call the case.** Computers show it as "Beo Grace Case". On iOS the port type should be `USBAudio`, but the name and type are **unconfirmed** until the first test. The lab recognises the name "grace" (any case) for its Grace-specific wording, and judges the setup by port type, so any USB output counts.
7. **Echo cancellation.** The header says chat processing (echo cancellation, gain control) comes from the voice-processing IO unit, or from an engine with voice processing on: even `voiceChat` without it "will not be loaded" (lines 141 to 144). A call screen that wants echo cancellation in this setup has to turn on voice processing on the engine (`AVAudioInputNode.setVoiceProcessingEnabled`). The lab has a "Call-style voice processing" switch in Details for exactly this test. Whether voice processing changes the route in this setup is **unconfirmed**.

This report does not claim the Grace configuration works. The exact steps to find out are in section 4, under "Beo Grace case".

## 2. What the lab implements

All paths are under `clients/ios/`.

**The project.** `project.yml` (XcodeGen 2.47) builds the app target `Miisiij` (bundle `com.themildlyusefulcompany.miisiij`, team `S35G9CF8LF`, automatic signing, iOS 17.0, iPhone only, portrait, Swift 5 with strict concurrency set to complete) and the test target `MiisiijTests`. `Miisiij/Info.plist` holds the four usage descriptions in plain words, `UIBackgroundModes` `audio` and `voip`, and `ITSAppUsesNonExemptEncryption` false. A comment there and in `project.yml` says it must be revisited before any App Store or TestFlight submission, because the app uses encryption.

**The design layer.** `Miisiij/Design/` has `Theme.swift` (every DESIGN.md colour token for light and dark, the type sizes, radii and the 1 px hairline), `ConnectionHealth.swift` and `ConnectionDots.swift` (the four-dot indicator with five states, pulsing when reconnecting, held steady under Reduce Motion), `ButtonStyles.swift` (pill and 64 pt round buttons) and `Wordmark.swift`.

**The shell.** `Miisiij/App/`. The root screen has the wordmark and exactly two destinations, Audio Lab and About and privacy. `AppRouter.swift` is the integration seam: an `AppDestination` enum with a comment that says where the conversation and call screens go when the Rust core ships.

**The reusable audio layer.** `Miisiij/Audio/` has no SwiftUI anywhere.

- `AudioRouteManager.swift` is main-actor isolated and `@Observable`. It publishes one `AudioRouteSnapshot` value (session, pipeline health, active profile, verification, summary line, explanations), plus `meter`, `events`, `speakerTest` and `microphoneTest`. The call screen should use `apply(_ profile:)`, `snapshot`, `selectInput(uid:)`, `setSpeakerOverride(_:)` and the recovery methods.
- `AudioSessionWorker.swift` runs category changes, activation and deactivation on one serial queue. This was added after the simulator showed that `setActive(true)` can block for as long as the audio server takes, which froze the whole interface. Now the screen says "Setting up audio.", and after three seconds "Still waiting for iOS to hand over the audio hardware".
- `AudioProfiles.swift` holds the seven profiles as data. Each one is a `SessionRequest` (mode, options, input rule, output override) and a `VerificationRule` against the actual route. `ProfileSelector.automatic` picks one from what is connected. Automatic first applies a survey request (`voiceChat` with HFP and A2DP allowed, so every device becomes visible), then applies the concrete profile it chose.
- `AudioSessionReader.swift` turns the live session into value types: `currentRoute` with port type, name, selected data source and channels, plus `availableInputs` with data sources and polar patterns, the preferred input, sample rate, IO buffer, latencies, input gain when settable, category, mode, the options actually in effect, other audio playing, the secondary-audio hint, record permission, app input mute, echo-cancelled input (iOS 18.2) and output mute (iOS 26). The Bluetooth high-quality and far-field capabilities are read on iOS 26.
- `AudioPipeline.swift` holds the engine. Its input tap computes RMS, peak and the all-zero flag on the audio thread and hands them over under a lock. It also generates the speaker test (left, then right, then both) and runs the three-second loopback recording, which lives in memory only.
- `LevelMeter.swift` holds the dBFS maths and the `SignalWatchdog`. The watchdog tells apart four states: no buffers at all, buffers of exact zeros, a quiet but live microphone, and real signal.
- `AudioEvents.swift` decodes route-change and interruption reasons into words and keeps the last 200 events, persisted to `Application Support/AudioLab/audio-events.json` (excluded from backup).
- `RouteExplainer.swift` generates the plain explanations from the actual state, and the one-line summary ("Working. iPhone microphone into Beo Grace Case, 48 kHz.").
- `Diagnostics.swift` builds the export. UIDs are always removed. Unless "Include device names" is on (it is off by default), every non-built-in device name becomes "<port type> <n>", stable within one export, inside sentences and history too.

**Automatic recovery.** A route change for a new or lost device, waking from sleep, or "no suitable route" re-applies the profile after 400 ms. An engine configuration change reinstalls the tap and restarts the engine. An interruption that ends with should-resume reactivates. A media-services reset rebuilds the engine and session, as QA1749 asks. App background and foreground transitions, the silence-secondary-audio hint, input mute and the iOS 26 available-inputs change are all logged.

**The lab screens.** `Miisiij/AudioLab/`. The main view has the summary with the four dots, any blocking problem with its fix button, the level meter, Test speaker and Test microphone, the setup, microphone and sound-out pickers (with the iOS 26 microphone picker and `AVRoutePickerView` beside them), then the explanations and a Details row. Details has pipeline health, the route in use, available microphones with "Use this" buttons, the session as iOS reports it, every setup with Apply, the recovery buttons, the export with a full preview and the share sheet, and the history.

## 3. What was verified, and what was not

**Build.** `xcodegen generate`, then `xcodebuild ... -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build`, succeeded with zero compiler warnings under strict concurrency. The one warning the first build raised was fixed.

**Unit tests.** 54 tests, 54 passed, 0 failed, 0 skipped (from the result bundle). They cover route-change and interruption decoding (including a check against the SDK's own enum values), automatic profile selection from described ports, verification, explanation generation for each required case, the sanitiser, the level-meter maths and the tone sequence, the silence-versus-zero watchdog, and the 200-event cap. To check that the tests can fail at all, the sanitiser was disabled on purpose. Eleven assertions failed, naming the leaked strings, and the file was then restored.

**Simulator run.** Root, Audio Lab and Details screens were captured in light and dark and looked at. Fixes made from them: blocking problems moved above the meter, a contradictory "not running" plus "waiting for sound" pair removed, the test buttons kept on one line, "iPhone" no longer lowercased, the zero-microphone wording corrected, and no verdict shown while a setup is still being applied.

**The simulator's audio needs the Mac.** The first launch froze, and a stack sample showed `setActive(true)` waiting on the Mac's audio service. The cause was a macOS prompt on the Mac's screen, "SimulatorTrampoline.xpc would like to access the Microphone", which was left unanswered because it is a privacy decision for the Mac's owner. While it was unanswered, Core Audio itself killed the simulator app after ten seconds ("Initialize: RPC timeout. Apparently deadlocked. Aborting now."). After the session work moved to its own queue, a run with the app's simulator microphone permission revoked worked end to end. The session activated as `playAndRecord` at 48 kHz, the route read "iPhone microphone into Speaker", the engine ran, and the tap correctly reported no input. The lab correctly said "iOS did not grant this setup", because the simulator has no earpiece, and showed the permission card with Open Settings.

**Not verified anywhere yet:** the live level meter with real sound, the speaker test and the loopback test, route changes, interruptions, media-services resets, the export share sheet, the iOS 26 input picker, and every accessory behaviour in this report. All of these need the phone.

**Device install.** The signed development build installed on an iPhone 17 Pro Max. It was not launched there.

## 4. Physical test checklist

Run these on the iPhone with Miisiij open on the Audio Lab. If a step does not show what it says, open Details, then Diagnostics export, leave "Include device names" off, preview it, and share it. The export carries the route, the session settings, the setup and its verdict, and the last 200 events. It holds no audio.

Before you start: close other apps that use audio, turn the ringer on, and set volume to about half. The first time, allow microphone access when iOS asks.

### iPhone alone

1. Disconnect every accessory and turn Bluetooth off. Open the Audio Lab. **Expect:** four green dots and "Working. iPhone microphone into Earpiece, 48 kHz." (the number may be 24 or 16), with Setup "Automatic, using iPhone microphone and earpiece".
2. Speak normally. **Expect:** the bar moves, and the line under it says "The microphone hears you." Stay silent for five seconds. **Expect:** "Quiet for N seconds. The microphone is working, because it hears faint room noise". It must not say "digital silence".
3. Hold the phone to your ear and tap Test speaker. **Expect:** three tones from the earpiece, and the final note says "This output has one channel, so left and right played from the same place."
4. Choose Sound out, then Speaker, and tap Test speaker again. **Expect:** the summary changes to "into Speaker", and you hear left, then right, then both. Most iPhones play stereo across both speakers in portrait, but this is **unconfirmed**.
5. Tap Test microphone, speak for three seconds, and listen. **Expect:** your voice plays back, and the note gives a loudest moment above about -30 dBFS.
6. In Settings, turn off Microphone for Miisiij and return. **Expect:** one red dot, "Not working. Microphone access is off for Miisiij.", and a card with Open Settings that takes you straight there. Turn it back on.
7. Start a phone or FaceTime call from another device to this iPhone, accept it, then end it. **Expect:** the history (Details) shows "Audio was interrupted. Another app's audio took over..." and then an end event. If iOS said to resume, the lab comes back by itself. If not, use Reactivate the audio session.
   **Export if:** the dots stay red, the summary says "digital silence", or the history shows a reset with no recovery.

### AirPods, both directions

1. Turn Bluetooth on, put the AirPods in your ears, and open the lab with Setup on Automatic. **Expect:** Setup "Automatic, using Bluetooth headset, both ways", the summary "<your AirPods> into <your AirPods>", and the card "Your headset is in call mode", which explains the narrower sound.
2. Speak, then tap Test microphone. **Expect:** the bar moves when you speak, and the playback in your ears sounds like a phone call. That is expected for hands-free.
3. Tap Test speaker. **Expect:** tones in both ears.
4. In Details, under Route in use, check "Bluetooth high-quality recording". **Expect:** "supported" or "not supported" for your model. Write down which.
5. Take one AirPod out, then put it back. Then put both in the case. **Expect:** history entries "An audio device was disconnected." with Before and Now routes, then "A device changed, so the setup was applied again.", and the summary moves to the earpiece. Take them out again, and the summary moves back to the AirPods within a second or two.
   **Export if:** the route stays on the earpiece while the AirPods are in your ears, the microphone shows "digital silence" on the AirPods, or it takes more than a few seconds to switch.

### AirPods output with the iPhone microphone

1. With the AirPods in, choose Setup, then "Bluetooth headphones with the iPhone microphone". **Expect:** "iOS granted this setup: iPhone microphone into <your AirPods>." and the card "Your headphones play the sound and the iPhone microphone listens".
2. Tap Test speaker. **Expect:** left, right, then both in your ears, at full music quality.
3. Speak with the phone near your mouth, then tap Test microphone. **Expect:** the bar moves with your voice. The playback in your ears should sound clearer than in hands-free mode.
4. Cover the bottom of the phone and speak. **Expect:** the level drops, which proves the iPhone microphone is the one listening, not the AirPods.
   **Export if:** the verdict says "did not grant", especially if iOS put the AirPods back in call mode. This is the most useful unknown to settle.

### RØDE USB-C microphone

1. Plug in the RØDE, with no other accessories connected. **Expect:** Setup "Automatic, using External USB microphone", and the summary starting with the RØDE's name. In Details, under Microphones available, the RØDE is listed as "USB audio device (USBAudio)" and marked in use.
2. Speak into the RØDE, then into the phone's own microphone. **Expect:** the bar moves far more for the RØDE.
3. Look at Sound out. If the RØDE has a headphone jack, iOS may move output to it. Write down what the summary says.
4. Put the AirPods in as well, with Setup still Automatic. **Expect:** the summary "RØDE ... into <your AirPods>" and the card "The USB microphone listens and your Bluetooth headphones play". Tap Test speaker, and you should hear it in the AirPods.
5. Choose Microphone, then the iPhone microphone. **Expect:** the card "A USB microphone is connected but not in use", with a button to switch back.
   **Export if:** the RØDE is not in the microphone list, the verdict says "did not grant", or the AirPods switch to call mode and take the microphone.

### Wired USB-C headphones

1. Plug in USB-C headphones without a microphone (or the USB-C to 3.5 mm adapter with plain headphones). **Expect:** Setup "Automatic, using USB or wired output with the iPhone microphone", the summary "iPhone microphone into <their name>", and the card "Sound is going to <their name>" saying the iPhone microphone listens.
2. Tap Test speaker. **Expect:** left, right, both in the headphones.
3. Choose Setup, then "iPhone microphone and earpiece". **Expect:** "iOS did not grant this setup", because wired headphones win over the earpiece. This confirms or refutes the **unconfirmed** priority rule from section 1.
4. If you have a USB-C headset with a microphone, repeat step 1. **Expect:** the summary uses the headset's microphone, and Setup says Automatic left routing to iOS or chose the USB microphone.
   **Export if:** the headphones do not appear as the output at all.

### Another Bluetooth device (a speaker, a car, or headphones without a microphone)

1. Connect it and open the lab. **Expect:** with a music-only device, "Automatic, using Bluetooth headphones with the iPhone microphone". With a device that has a microphone, the headset setup.
2. If the device has a microphone, choose Setup, then "Bluetooth headset, both ways", and then choose Microphone, then iPhone microphone. **Expect:** the warning "<device> is connected but not in use", with a button "Use the headset". Then choose Setup, then "iPhone microphone and earpiece". **Expect:** the warning goes away, because that setup does not allow Bluetooth, so iOS no longer lists the device to the app. This is the limit described in section 1, not a fault.
3. Use the round output button next to Sound out to pick the device. **Expect:** the system picker lists it, and after you choose it, the summary follows.
   **Export if:** the device is listed in iOS's picker but the summary never changes.

### Beo Grace case over USB-C, earbuds NOT on Bluetooth

1. In Settings, Bluetooth, tap the info button next to the Grace earbuds and choose Disconnect. (Turning Bluetooth off entirely is a stronger version of the same test.) Put the earbuds in the case's charging slots only if that is how the case relays sound; otherwise wear them as B&O describes.
2. Plug the case into the iPhone by USB-C. Open the lab on Automatic. **Expect:** Setup "Automatic, using USB or wired output with the iPhone microphone", and the summary "Working. iPhone microphone into Beo Grace Case, 48 kHz." Write down the exact output name and, in Details under Route in use, the type in brackets (expected `USBAudio`).
3. Choose Setup, then "USB or wired output with the iPhone microphone" explicitly. **Expect:** "iOS granted this setup: iPhone microphone into Beo Grace Case." and the card "Sound is going to the Beo Grace case over USB".
4. Tap Test speaker. **Expect:** tones in the earbuds, left, then right, then both. If you hear nothing, the route is right on paper but silent in practice. That is the case's Bluetooth rule, or a case setting, not iOS.
5. Speak, then tap Test microphone. **Expect:** the bar moves from the iPhone microphone, and the playback is heard in the earbuds.
6. In Details, tap Check for Bluetooth earbuds. **Expect:** "Last check: no Bluetooth headset is connected", and the setup returns to the Grace setup afterwards.
7. In Details, turn on Call-style voice processing and repeat steps 4 and 5. **Expect:** the same route. If the route changes, that answers the **unconfirmed** point 7 in section 1.
   **Export if:** the verdict says "did not grant" (that is the key unknown about preferred input versus USB output), the case is not listed as the output, or the history shows the route bouncing.

### Beo Grace case over USB-C, earbuds ALSO on Bluetooth

1. Reconnect the earbuds to the iPhone over Bluetooth, with the case still plugged in.
2. With Setup on Automatic. **Expect:** iOS prefers the earbuds over Bluetooth, so Automatic chooses "Bluetooth headset, both ways", and the card "The Beo Grace earbuds are connected over Bluetooth" explains how to switch to the USB case.
3. Choose Setup, then "USB or wired output with the iPhone microphone". **Expect:** the summary "iPhone microphone into Beo Grace Case", and the Grace card. Tap Test speaker. Per B&O, you should hear nothing, because the earbuds hold a Bluetooth link.
4. Tap Check for Bluetooth earbuds on that card. **Expect:** the warning "Bluetooth earbuds are also connected to this phone", naming the earbuds and telling you to disconnect them in Settings.
5. Disconnect them as the card says, then tap Test speaker again. **Expect:** the tones now play through the case.
   **Export if:** the check finds nothing while the earbuds are connected (a music-only link may be invisible to it, which is **unconfirmed**), or the sound only starts after you turn Bluetooth fully off. That difference is worth knowing.

### When to send an export

Send one whenever a step does not match its "Expect" line. Also send one after the two Grace sections, even if everything matched, because those exports settle the unconfirmed points in section 1.

## 5. During calls

Added 2026-12-09 with the first build that makes real calls. Calls use the LiveKit Swift SDK 2.21.0 with end-to-end encryption required, CallKit for the system call interface, and the same `AudioRouteManager` the Audio Lab uses. Paths are under `clients/ios/Miisiij/`.

### Who owns the audio session

Three things want the audio session during a call: CallKit, which decides when the session may be active; LiveKit's WebRTC audio engine, which records and plays; and `AudioRouteManager`, which knows which microphone and output the person wants. The rule is that only one of them changes the session at a time, in a fixed order.

1. **LiveKit never touches the session by itself.** At launch `CallManager` sets `AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false` and `isAutomaticDeactivationEnabled = false`, and holds the engine off with `AudioManager.shared.setEngineAvailability(.none)`. In SDK 2.21.0 the WebRTC audio device module is built on `AVAudioEngine`; the older WebRTC switch `RTCAudioSession.useManualAudio` / `isAudioEnabled` is no longer on its path, and `setEngineAvailability` is the SDK's replacement for it ("useful when you need to set up connections without touching the audio device yet (e.g., CallKit flows)", `AudioManager.swift` in the SDK). With the engine held off, the room can connect, publish the microphone track and subscribe, while no audio unit starts.
2. **Before CallKit activates, only the category is set.** In `CXStartCallAction` and `CXAnswerCallAction`, `AudioRouteManager.prepareForCall(profile:video:)` calls `AudioSessionWorker.setCategory`, which sets `playAndRecord` with the profile's mode and options and does **not** call `setActive`. Then the action is fulfilled.
3. **CallKit activates the session and calls `provider(_:didActivate:)`.** Only then does `AudioRouteManager.callAudioActivated()` choose the concrete setup (Automatic looks at what is connected at that moment; a video call with nothing connected uses the speaker), apply the preferred input and the output override with `AudioSessionWorker.applyRouting` (never `setActive`), and verify the real route. After that, `CallManager` allows the engine to start with `setEngineAvailability(.default)` (output only, if microphone access is off, so the person still hears the other side).
4. **`provider(_:didDeactivate:)`** holds the engine off again and marks the session deactivated. Hanging up ends the call mode and gives the session back.

Activating the session from the app before CallKit does is what causes the classic "no audio after accepting": CallKit then activates a session the app has already activated with a different priority, and the engine started too early never gets audio. The order above avoids it.

**How the order is checked.** `CallEngineObserver` sits first in LiveKit's audio-engine observer chain and timestamps `engineWillEnable`, `engineWillStart` and `engineDidStop`. `CallManager` timestamps "category set without activation", "callkit didActivate", "engine availability on" and "callkit didDeactivate". All of these go into each call's diagnostics record as `audioOrder`, and `CallDiagnosticsRecord.audioOrderIsValid` checks that no engine step comes before an activation (unit-tested in `CallLogicTests.testAudioOrderCheck`). The call record screen says in one sentence whether the order held, and Debug builds write the same list to `Documents/call-diag.json` every 2 seconds.

**Answering fast.** While an incoming call rings, the app calls the engine's `call.prepare`, connects to the room and confirms encryption, but publishes nothing, and call audio stays off because the engine is still held off. When the person answers, CallKit's answer action sets the category, `call.accept {prepared: true}` goes out, the microphone is published, and the audio starts only at `didActivate`, as above. A device never publishes before the person accepts. If preparing fails, answering connects the plain way. The caller shows "Calling" until the engine reports the call active; the other device appearing in the room does not count.

**In the simulator** CallKit accepts a call request and then ends it within about 100 milliseconds: the simulator's call service logs "Disconnecting call because there wont be a UI to host the call". So there, and only there (`#if targetEnvironment(simulator)`), the app runs the same steps without CallKit: it activates the session through `AudioRouteManager.activateForSelfManagedCall()` at the point where CallKit would, and records that step as "self-managed activation". On an iPhone CallKit is always used.

**When the network path changes** (Wi-Fi to cellular, or a new address), the LiveKit SDK 2.21.0 reconnects by itself only after connectivity was lost and then came back. A switch with no gap is reported inside the SDK as `didSwitch`, which its `Room` ignores, so the call would wait for ICE to time out. The call session therefore watches `NWPathMonitor` itself and, on a change of the interfaces in use, asks the SDK for its quick reconnect (an ICE restart) with the public `Room.debug_simulate(scenario: .quickReconnect)`, which runs the same `startReconnect` the SDK uses for its own network switch. The screen says "Your network changed. Moving the call to the new network."

**Voice protection.** When the statistics show the voice is at risk (round trip above 400 ms and rising, concealed audio above 3 percent, outbound loss above 5 percent, or less than 300 kbit/s available upstream, in two samples in a row), the call trades video for voice one step at a time, at least 4 seconds apart: first incoming camera video drops to its lowest layer at 15 frames a second; then the phone's own camera is re-published at 360p, 15 frames a second, 200 kbit/s; then incoming video is paused, and the phone's own camera too if the upstream is the problem. Audio is never touched; it already has high bitrate and network priority. Each step is undone only after 10 healthy seconds, one at a time. The screen says "Weak network. Video reduced. Voice quality protected." or "Video paused to keep your voice clear.", and says when video comes back. Each step goes into the call's record. To make this possible, the SDK's adaptive stream is off, because the SDK refuses per-track quality settings while it is on. The decision table is unit-tested; it has not been measured on a shaped network from the iPhone.

### What happens when the route changes during a call

`AudioRouteManager` keeps observing route changes, interruptions and media-services resets while a call runs. A device coming or going (AirPods taken out, a USB device unplugged) re-applies the call setup after 400 ms, without hanging up. A media-services reset re-applies it too. Each change is turned into a sentence on the call screen ("AirPods Pro disconnected. Sound now plays through Earpiece.") and into a sanitised entry in the call's record. An interruption (a phone call) is shown as "iOS muted your microphone" with the reason, and the "they cannot hear you" card offers "Set up the audio again". The call screen always shows the real current route from `currentRoute`, as two lines when input and output differ ("Beoplay Grace Case, USB-C" and "iPhone microphone").

The setup calls use is chosen in Settings, Audio and video (default Automatic); the profiles are the same seven the Audio Lab uses. The lab is paused while a call uses the audio.

### Physical call checklist

Do these on the iPhone with a second person (or a second device) on the call. After each, open Settings, Diagnostics, open the call, and check the first card says "Call audio started only after iOS handed the call its audio session." If anything below does not match, tap "Send this report to the server" or Share on that record.

1. **Lock screen answer.** Lock the iPhone (after it has been unlocked once since starting). Call it. **Expect:** the system call screen rings; answer it; you hear the other person within a second or two and they hear you; unlocking and opening Miisiij shows "End-to-end encrypted" and the timer. This is the "no audio after accepting" case.
2. **iPhone alone, then speaker.** Answer with nothing connected. **Expect:** sound in the earpiece; the route lines read "Earpiece" and "iPhone microphone". Tap the speaker button. **Expect:** "Speaker".
3. **AirPods.** Put the AirPods in before the call. **Expect:** one line "<your AirPods>, Bluetooth" (both ways). Take one out and put both in the case during the call. **Expect:** a line saying they disconnected and that sound now plays through the earpiece; the call continues. Put them back in. **Expect:** the call moves back to them within a few seconds.
4. **RØDE USB-C microphone.** Plug it in before or during the call. **Expect:** the microphone line names the RØDE; the other person hears the RØDE (cover the phone's own microphone to be sure). Unplug it mid-call. **Expect:** "iPhone microphone is the microphone now." and no hang-up.
5. **Wired USB-C headphones.** **Expect:** "<their name>, USB-C" as output and "iPhone microphone" as input (or their own microphone if they have one).
6. **Beo Grace case with the iPhone microphone.** Set Audio and video to "USB or wired output with the iPhone microphone", with the earbuds not connected over Bluetooth. **Expect:** two lines, "Beoplay Grace Case, USB-C" and "iPhone microphone", and no warning under them. If a warning says iOS did not grant the setup, send the report: that settles the open question in section 1.
7. **Switching routes mid-call.** Use the route button (AirPlay icon) and the iOS 26 microphone button on the call screen to switch output and input. **Expect:** the lines follow within a second.
8. **A phone call interrupts.** During a Miisiij call, receive a normal phone call and answer it (hold and accept). **Expect:** Miisiij goes on hold; the other person's screen says you cannot be heard (your microphone is blocked). End the phone call. **Expect:** Miisiij comes back and both sides hear each other; if not, the card's "Set up the audio again" button fixes it.
9. **Wi-Fi to cellular.** Start a call on Wi-Fi, walk out of range or turn Wi-Fi off. **Expect:** the dots pulse and the screen says "Reconnecting. The call stays open."; then "Reconnected." The record lists the reconnect.
10. **Mute both ways.** Mute from the system call screen (lock screen) and then from Miisiij. **Expect:** both always agree, and the other person's screen says you muted your microphone.

Push wake-ups (calls while Miisiij is not running) are not testable yet: the server has no Apple push key. Until it has one, an incoming call rings only while Miisiij is open on screen or was sent to the background moments ago; once iOS suspends the app, a call does not reach it.
