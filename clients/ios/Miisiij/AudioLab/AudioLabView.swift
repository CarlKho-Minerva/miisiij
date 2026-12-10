import SwiftUI
import UIKit

/// The default Audio Lab screen: readable by someone who knows nothing about audio. The summary,
/// the level meter, two tests, the setup and the input and output pickers, and plain explanations.
/// Everything technical is behind Details.
struct AudioLabView: View {
    @Environment(AudioRouteManager.self) private var audio
    @Environment(AppRouter.self) private var router
    @Environment(\.openURL) private var openURL

    var body: some View {
        let snapshot = audio.snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summaryCard(snapshot)
                // Problems that stop audio working come first, where they are seen; everything else
                // (warnings and plain explanations) follows the pickers.
                explanationCards(snapshot.explanations.filter { $0.severity == .problem })
                meterAndTests(snapshot)
                pickers(snapshot)
                explanationCards(snapshot.explanations.filter { $0.severity != .problem })
                detailsRow
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .miiPage()
        .navigationTitle("Audio Lab")
        .navigationBarTitleDisplayMode(.inline)
        .task { await audio.start() }
    }

    private func explanationCards(_ items: [RouteExplanation]) -> some View {
        ForEach(items) { item in
            ExplanationCard(explanation: item, actionTitle: actionTitle(item.action)) {
                perform(item.action)
            }
        }
    }

    // MARK: Summary

    private func summaryCard(_ snapshot: AudioRouteSnapshot) -> some View {
        MiiCard {
            HStack(alignment: .center, spacing: 12) {
                ConnectionDots(health: snapshot.summary.health)
                Text(snapshot.summary.headline)
                    .font(Theme.Font.bodyEmphasis)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(setupLine(snapshot))
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = snapshot.lastError {
                Text(error)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Signal.bad)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func setupLine(_ snapshot: AudioRouteSnapshot) -> String {
        let profile = AudioProfile.profile(snapshot.activeProfile)
        if snapshot.activeProfile == .automatic, let decision = snapshot.automaticDecision {
            // Titles are kept as written: lowercasing would turn "iPhone" into "iphone".
            let chosen = decision.profile.map { AudioProfile.profile($0).title }
            return "Setup: Automatic" + (chosen.map { ", using \($0)." } ?? ".") + " " + decision.reason
        }
        return "Setup: \(profile.title)."
    }

    // MARK: Meter and tests

    private func meterAndTests(_ snapshot: AudioRouteSnapshot) -> some View {
        MiiCard {
            SectionHeading(text: "Microphone level")
            let live = snapshot.pipeline.tapInstalled && snapshot.pipeline.engineRunning
            LevelMeterView(reading: audio.meter, isLive: live)
            if live {
                Text(snapshot.signal.sentence)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(snapshot.signal.isProblem ? Theme.Signal.bad : Theme.Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Hairline().padding(.vertical, 4)
            HStack(spacing: 12) {
                Button("Test speaker") { audio.runSpeakerTest() }
                    .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                    .disabled(!snapshot.isRunning || snapshot.isSettingUp || isSpeakerTestRunning)
                Button("Test microphone") { audio.runMicrophoneTest() }
                    .buttonStyle(PillButtonStyle(kind: .secondary, fillsWidth: true))
                    .disabled(!snapshot.isRunning || snapshot.isSettingUp || !live || isMicrophoneTestRunning)
            }
            if let text = speakerTestText {
                Text(text)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let text = microphoneTestText {
                Text(text)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var isSpeakerTestRunning: Bool {
        switch audio.speakerTest {
        case .playing, .pausedBetweenTones: return true
        default: return false
        }
    }

    private var isMicrophoneTestRunning: Bool {
        switch audio.microphoneTest {
        case .recording, .playing: return true
        default: return false
        }
    }

    private var speakerTestText: String? {
        switch audio.speakerTest {
        case .idle: return nil
        case .playing(.left): return "Speaker test: a tone on the left side."
        case .playing(.right): return "Speaker test: a tone on the right side."
        case .playing(.both): return "Speaker test: a tone on both sides."
        case .pausedBetweenTones: return "Speaker test: next tone coming."
        case .finished(let mono):
            return mono
                ? "Speaker test done. This output has one channel, so left and right played from the same place."
                : "Speaker test done. You should have heard a tone on the left, then the right, then both. If you heard nothing, the sound went somewhere else; check Sound out below."
        case .failed(let message): return message
        }
    }

    private var microphoneTestText: String? {
        switch audio.microphoneTest {
        case .idle: return nil
        case .recording(let progress):
            return "Microphone test: recording, speak now. \(Int(progress * 3)) of 3 seconds."
        case .playing: return "Microphone test: playing your recording back."
        case .finished(let summary): return "Microphone test done. " + summary
        case .failed(let message): return message
        }
    }

    // MARK: Pickers

    private func pickers(_ snapshot: AudioRouteSnapshot) -> some View {
        let state = snapshot.session
        return MiiCard {
            SectionHeading(text: "Setup")
            Menu {
                ForEach(AudioProfile.all) { profile in
                    Button {
                        audio.apply(profile.id)
                    } label: {
                        if profile.id == snapshot.activeProfile {
                            Label(profile.title, systemImage: "checkmark")
                        } else {
                            Text(profile.title)
                        }
                    }
                }
            } label: {
                pickerLabel(AudioProfile.profile(snapshot.activeProfile).title)
            }
            Text(AudioProfile.profile(snapshot.activeProfile).summary)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let verification = snapshot.verification {
                Text(verification.sentence)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(verification.isGranted ? Theme.Signal.good : Theme.Signal.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Hairline().padding(.vertical, 4)

            SectionHeading(text: "Microphone")
            HStack(spacing: 8) {
                Menu {
                    Button("Let iOS choose") { audio.selectInput(uid: nil) }
                    ForEach(state.availableInputs) { port in
                        Button {
                            audio.selectInput(uid: port.uid)
                        } label: {
                            if port.uid != nil, port.uid == state.route.primaryInput?.uid {
                                Label(port.displayName, systemImage: "checkmark")
                            } else {
                                Text(port.displayName)
                            }
                        }
                    }
                } label: {
                    pickerLabel(state.route.primaryInput?.displayName ?? "No microphone")
                }
                if #available(iOS 26.0, *) {
                    SystemInputPickerButton { audio.noteSystemInputPickerClosed() }
                        .frame(width: 44, height: 44)
                }
            }
            if state.availableInputs.count <= 1 {
                Text(state.availableInputs.isEmpty ? "No microphone is available right now."
                                                   : "Only one microphone is available right now.")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Ink.secondary)
            }

            Hairline().padding(.vertical, 4)

            SectionHeading(text: "Sound out")
            HStack(spacing: 8) {
                Menu {
                    Button("Normal output") { audio.setSpeakerOverride(false) }
                    Button("Speaker") { audio.setSpeakerOverride(true) }
                } label: {
                    pickerLabel(state.route.primaryOutput?.displayName ?? "No output")
                }
                RoutePickerButton()
                    .frame(width: 44, height: 44)
            }
            Text("The round button lists Bluetooth and AirPlay devices iOS can use.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
        }
    }

    private func pickerLabel(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Ink.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 8)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.Ink.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Capsule(style: .continuous).fill(Theme.Fill.unselected))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.Fill.cardRim, lineWidth: 1))
        .contentShape(Capsule(style: .continuous))
    }

    // MARK: Details

    private var detailsRow: some View {
        Button {
            router.open(.audioLabDetails)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Details")
                        .font(Theme.Font.bodyEmphasis)
                        .foregroundStyle(Theme.Ink.primary)
                    Text("The full route, session settings, recovery, history and the diagnostics export.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.Ink.secondary)
            }
            .padding(16)
            .miiCardBackground()
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: Explanation actions

    private func actionTitle(_ action: RouteExplanation.Action?) -> String? {
        switch action {
        case .none: return nil
        case .openSettings: return "Open Settings"
        case .requestPermission: return "Allow the microphone"
        case .useBluetoothHeadset: return "Use the headset"
        case .useUSBMicrophone: return "Use the USB microphone"
        case .useWiredOutputProfile: return "Use USB output with the iPhone microphone"
        case .checkBluetoothEarbuds: return "Check for Bluetooth earbuds"
        case .rebuildEngine: return "Rebuild the audio engine"
        case .reactivateSession: return "Reactivate the audio session"
        }
    }

    private func perform(_ action: RouteExplanation.Action?) {
        switch action {
        case .none: break
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        case .requestPermission: Task { await audio.requestMicrophonePermission() }
        case .useBluetoothHeadset: audio.apply(.bluetoothHandsFree)
        case .useUSBMicrophone: audio.apply(.usbMicrophone)
        case .useWiredOutputProfile: audio.apply(.wiredOutputPhoneMic)
        case .checkBluetoothEarbuds: audio.checkForBluetoothEarbuds()
        case .rebuildEngine: audio.rebuildEngine()
        case .reactivateSession: audio.reactivateSession()
        }
    }
}
