import LiveKit
import SwiftUI
import UIKit

/// The call screen: calm and nearly empty. Who, how long, that it is end-to-end encrypted, and four
/// large buttons. A status pill appears only when something is wrong, and opens into one plain
/// sentence, a fix, and the audio details. Everything else (outputs, microphones, screen sharing,
/// the connection figures) is one tap away in the Audio sheet.
struct CallScreen: View {
    @Environment(CallManager.self) private var calls

    var body: some View {
        ZStack {
            if let session = calls.session {
                CallContent(session: session)
            } else {
                ZStack {
                    Theme.Call.page.ignoresSafeArea()
                    VStack(spacing: 16) {
                        Text(calls.lastProblem ?? "The call ended.")
                            .font(Theme.Font.body)
                            .foregroundStyle(Theme.Ink.primary)
                            .multilineTextAlignment(.center)
                        Button("Close") { calls.isCallScreenPresented = false }
                            .buttonStyle(.primaryPill)
                    }
                    .padding(24)
                }
            }
        }
        // Call screens are dark whatever the phone's appearance.
        .environment(\.colorScheme, .dark)
    }
}

private struct CallContent: View {
    @Bindable var session: CallSession

    var body: some View {
        if session.phase == .ringing {
            IncomingCallView(session: session)
        } else if showsVideo {
            VideoCallView(session: session)
        } else {
            VoiceCallView(session: session)
        }
    }

    private var showsVideo: Bool {
        if session.cameraOn { return true }
        if session.participants.contains(where: { $0.videoTrack != nil && $0.videoDecrypts }) { return true }
        #if DEBUG
        if session.debugSampleVideo { return true }
        #endif
        return false
    }
}

// MARK: - Shared pieces

/// Who the call is with, for the avatar and the glow.
@MainActor
struct CallPeer {
    let session: CallSession
    let conversation: ConversationView?

    var seed: String {
        guard let conversation else { return session.convID }
        return conversation.isGroup ? conversation.id : ConversationAvatar.personSeed(conversation)
    }


    @ViewBuilder
    func avatar(_ size: CGFloat) -> some View {
        if let conversation {
            ConversationAvatar(conversation: conversation, size: size)
        } else {
            Avatar(seed: session.convID, name: session.title, size: size)
        }
    }
}

/// What the status pill says when something is wrong. Nil when the call is healthy.
struct CallProblem: Equatable {
    var short: String
    var sentence: String
    var fix: HearingFix?
    var isWarning: Bool
}

enum CallProblems {
    @MainActor
    static func current(_ session: CallSession, audio: AudioRouteManager) -> CallProblem? {
        guard session.phase.isLive || session.phase == .securing || session.phase == .connecting else { return nil }
        if case .cannotHear(let sentence, let fix) = session.hearing {
            let who = session.isGroup ? "The others" : session.title
            return CallProblem(short: "\(who) can't hear you", sentence: sentence, fix: fix, isWarning: false)
        }
        if session.phase == .reconnecting {
            return CallProblem(short: "Reconnecting", sentence: "The connection dropped. Miisiij is bringing the call back.",
                               fix: nil, isWarning: true)
        }
        if let verification = audio.call.verification, !verification.isGranted {
            return CallProblem(short: "Audio setup", sentence: verification.sentence, fix: .reapplyAudio, isWarning: true)
        }
        if let protection = VoiceProtection.sentence(level: session.protectionLevel, localCameraPaused: session.localCameraPausedByProtection) {
            return CallProblem(short: "Saving your voice", sentence: protection, fix: nil, isWarning: true)
        }
        if session.phase.isLive, session.figures.quality == .poor {
            let sentence = StatsDeriver.sentence(level: session.figures.quality, videoReduced: session.figures.videoReduced,
                                                 videoOn: session.cameraOn)
            return CallProblem(short: "Weak connection", sentence: sentence, fix: nil, isWarning: true)
        }
        return nil
    }
}

/// The call actions every call screen shares.
@MainActor
struct CallActions {
    let session: CallSession
    let calls: CallManager
    let audio: AudioRouteManager
    let model: AppModel
    let router: AppRouter
    let openURL: OpenURLAction

    func minimise() { calls.isCallScreenPresented = false }

    /// Hides the call into the floating tile and opens its conversation.
    func openChat() {
        calls.isCallScreenPresented = false
        if model.visibleConversationID != session.convID {
            router.openConversation(session.convID)
        }
    }

    func perform(_ fix: HearingFix) {
        switch fix {
        case .unmute: calls.setMuted(false)
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        case .reapplyAudio: audio.reapplyCallSetup()
        case .restartMicrophone: Task { await session.restartMicrophone() }
        }
    }

    static func fixTitle(_ fix: HearingFix) -> String {
        switch fix {
        case .unmute: return "Unmute"
        case .openSettings: return "Open Settings"
        case .reapplyAudio: return "Set up the audio again"
        case .restartMicrophone: return "Restart my microphone"
        }
    }

    var isSpeaker: Bool { audio.snapshot.session.route.primaryOutput?.kind == .builtInSpeaker }

    /// More than the phone's own speaker and earpiece: a headset, a car, AirPlay, Bluetooth.
    var hasOtherAudioDevices: Bool {
        let state = audio.snapshot.session
        let otherInput = state.availableInputs.contains { !$0.kind.isBuiltIn }
        let otherOutput = state.route.outputs.contains { !$0.kind.isBuiltIn }
        return otherInput || otherOutput
    }
}

/// The call timer, or the phase in words before the call is live.
struct CallTimeLine: View {
    let session: CallSession
    var font: Font = Theme.Font.callTimer
    var color: Color = Theme.Call.secondaryText

    var body: some View {
        if let connected = session.connectedAt, session.phase.isLive {
            TimelineView(.periodic(from: connected, by: 1)) { context in
                Text(CallDuration.clock(seconds: Int(context.date.timeIntervalSince(connected))))
                    .font(font)
                    .foregroundStyle(color)
                    .accessibilityLabel("Call time \(CallDuration.spoken(milliseconds: Int(context.date.timeIntervalSince(connected) * 1000)))")
            }
        } else {
            Text(phaseWords)
                .font(font)
                .foregroundStyle(color)
                .multilineTextAlignment(.center)
        }
    }

    private var phaseWords: String {
        switch session.phase {
        case .ringing: return session.video ? "Incoming video call" : "Incoming call"
        case .calling: return "Calling"
        case .connecting: return "Connecting"
        case .securing: return "Turning on encryption"
        case .connected: return ""
        case .reconnecting: return "Reconnecting"
        case .ended(let sentence): return sentence
        }
    }
}

/// "End-to-end encrypted" with a small green lock, said only once encryption is confirmed.
struct EncryptionLine: View {
    let session: CallSession
    var onMedia = false

    var body: some View {
        if session.e2eeVerified {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.semibold))
                Text("End-to-end encrypted")
                    .font(Theme.Font.caption)
            }
            .foregroundStyle(onMedia ? Color.white.opacity(0.85) : Theme.Call.secondaryText)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("This call is end-to-end encrypted.")
        } else if let problem = session.e2eeProblem {
            Label(problem, systemImage: "lock.slash.fill")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Signal.bad)
                .multilineTextAlignment(.center)
        }
    }
}

/// One thin ring around an avatar that widens a little with the other person's voice. The level is
/// the one LiveKit measures for the remote participants; before the call is live it breathes slowly.
/// Flat white at low opacity: no glow, no gradient.
struct LevelRings<Content: View>: View {
    let session: CallSession
    let diameter: CGFloat
    @ViewBuilder var content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: reduceMotion)) { context in
            let level = currentLevel(at: context.date)
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.16), lineWidth: 1.5)
                    .frame(width: diameter * 1.18, height: diameter * 1.18)
                    .scaleEffect(1 + level * 0.10)
                content
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: level)
        }
        .frame(width: diameter * 1.32, height: diameter * 1.32)
        .accessibilityHidden(true)
    }

    private func currentLevel(at date: Date) -> CGFloat {
        if reduceMotion { return 0 }
        if session.phase.isLive {
            return CGFloat(min(1, max(0, session.remoteAudioLevel())))
        }
        let t = date.timeIntervalSinceReferenceDate
        return CGFloat(0.10 + 0.10 * sin(t * 2 * .pi / 2.4))
    }
}

// MARK: - Status pill

/// Hidden while the call is healthy. When something is wrong: a quiet pill ("Lola can't hear you ·
/// Fix") that opens in place into a card with one sentence, the fix, and the audio details.
struct CallStatusPill: View {
    let problem: CallProblem
    let session: CallSession
    let actions: CallActions
    @Binding var expanded: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if expanded {
                card
                    .transition(.opacity)
            } else {
                pill
                    .transition(.opacity)
            }
        }
        .animation(Theme.Motion.animation(Theme.Motion.statusPill, reduceMotion: reduceMotion), value: expanded)
    }

    private var tint: Color { problem.isWarning ? Theme.Signal.warn : Theme.Signal.bad }

    private var pill: some View {
        Button { expanded = true } label: {
            HStack(spacing: 8) {
                Image(systemName: problem.isWarning ? "exclamationmark.triangle.fill" : "mic.slash.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(tint)
                Text(problem.fix == nil ? problem.short : "\(problem.short) \u{00B7} Fix")
                    .font(Theme.Font.secondary.weight(.semibold))
                    .foregroundStyle(Theme.Ink.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 40)
            .miiSurface(.callControl, in: Capsule(style: .continuous))
            .overlay(Capsule(style: .continuous).strokeBorder(tint.opacity(0.6), lineWidth: 1))
        }
        .buttonStyle(PressScaleStyle(scale: 0.97))
        .accessibilityLabel(problem.fix == nil ? problem.short : "\(problem.short). Fix")
        .accessibilityHint("Shows what is wrong and how to fix it.")
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: problem.isWarning ? "exclamationmark.triangle.fill" : "ear.trianglebadge.exclamationmark")
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(problem.sentence)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { expanded = false } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Theme.Ink.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, -12)
                .padding(.trailing, -12)
                .accessibilityLabel("Close")
            }
            if let fix = problem.fix {
                Button(CallActions.fixTitle(fix)) { actions.perform(fix) }
                    .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
            }
            DisclosureGroup {
                CallDetails(session: session)
                    .padding(.top, 10)
            } label: {
                Text("Audio details")
                    .font(Theme.Font.secondary.weight(.semibold))
                    .foregroundStyle(Theme.Ink.primary)
            }
            .tint(Theme.Ink.secondary)
        }
        .padding(16)
        .frame(maxWidth: 340)
        .miiSurface(.callControl, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// The microphone, the camera, where the sound goes, the connection and every figure: what used to
/// fill the call screen, now behind "Audio details" and in the Audio sheet.
struct CallDetails: View {
    let session: CallSession
    @Environment(AudioRouteManager.self) private var audio
    @State private var figuresShown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            row(icon: micIcon, color: micColor, text: session.micState.sentence)
            if session.video || session.cameraOn {
                row(icon: session.cameraOn ? "video.fill" : "video.slash", color: Theme.Ink.secondary,
                    text: session.cameraOn ? "Your camera is on." : "Your camera is off.")
            }
            routeRows(audio.snapshot.session.route)
            HStack(spacing: 10) {
                ConnectionDots(health: ConnectionHealth(rawValue: session.figures.quality.rawValue) ?? .good)
                    .frame(width: 30, alignment: .leading)
                Text(VoiceProtection.sentence(level: session.protectionLevel, localCameraPaused: session.localCameraPausedByProtection)
                     ?? StatsDeriver.sentence(level: session.figures.quality, videoReduced: session.figures.videoReduced,
                                              videoOn: session.cameraOn || session.participants.contains { $0.videoTrack != nil }))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let verification = audio.call.verification, !verification.isGranted {
                row(icon: "exclamationmark.triangle", color: Theme.Signal.warn, text: verification.sentence)
            }
            ForEach(session.notices) { notice in
                Text(notice.text)
                    .font(Theme.Font.caption)
                    .foregroundStyle(notice.isProblem ? Theme.Signal.bad : Theme.Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup(isExpanded: $figuresShown) {
                HealthPanel(session: session).padding(.top, 8)
            } label: {
                Text("Connection details")
                    .font(Theme.Font.caption.weight(.semibold))
                    .foregroundStyle(Theme.Ink.primary)
            }
            .tint(Theme.Ink.secondary)
        }
    }

    @ViewBuilder
    private func routeRows(_ route: RouteSnapshot) -> some View {
        let output = route.primaryOutput.map(RouteWords.output)
        let input = route.primaryInput.map(RouteWords.input)
        if let output, let input, output == input {
            row(icon: "headphones", color: Theme.Ink.secondary, text: output)
        } else {
            row(icon: "speaker.wave.2", color: Theme.Ink.secondary, text: output ?? "No sound output yet.")
            row(icon: "mic", color: Theme.Ink.secondary, text: input ?? "No microphone yet.")
        }
    }

    private func row(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 30, alignment: .leading)
                .accessibilityHidden(true)
            Text(text)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var micIcon: String {
        switch session.micState {
        case .on: return "mic.fill"
        case .mutedByYou: return "mic.slash.fill"
        case .silent: return "mic.badge.xmark"
        default: return "mic.slash"
        }
    }

    private var micColor: Color {
        switch session.micState {
        case .on: return Theme.Signal.good
        case .mutedByYou: return Theme.Ink.secondary
        default: return Theme.Signal.bad
        }
    }
}

// MARK: - Audio sheet

/// Where the sound goes and which microphone listens, screen sharing, and the call's details.
struct CallAudioSheet: View {
    let session: CallSession
    @Environment(AudioRouteManager.self) private var audio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MiiForm {
                Section {
                    Toggle(isOn: Binding(get: { isSpeaker }, set: { audio.setSpeakerOverride($0) })) {
                        Label("Speaker", systemImage: "speaker.wave.2.fill")
                    }
                    .tint(Theme.Signal.good)
                    HStack {
                        Label("Bluetooth, AirPlay and other outputs", systemImage: "airplayaudio")
                            .foregroundStyle(Theme.Ink.primary)
                        Spacer()
                        RoutePickerButton()
                            .frame(width: 44, height: 44)
                    }
                } header: {
                    Text("Sound")
                } footer: {
                    Text(routeSentence)
                }

                let inputs = audio.snapshot.session.availableInputs
                if !inputs.isEmpty {
                    Section("Microphone") {
                        ForEach(inputs) { port in
                            Button {
                                audio.selectInput(uid: port.uid)
                            } label: {
                                HStack {
                                    Text(RouteWords.describe(port))
                                        .foregroundStyle(Theme.Ink.primary)
                                    Spacer()
                                    if audio.snapshot.session.route.primaryInput?.uid == port.uid {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Theme.Ink.primary)
                                            .accessibilityLabel("In use")
                                    }
                                }
                            }
                        }
                        if #available(iOS 26.0, *) {
                            HStack {
                                Text("More microphones")
                                    .foregroundStyle(Theme.Ink.primary)
                                Spacer()
                                SystemInputPickerButton { audio.noteSystemInputPickerClosed() }
                                    .frame(width: 44, height: 44)
                            }
                        }
                    }
                }

                Section {
                    Toggle(isOn: Binding(get: { session.screenSharing },
                                         set: { on in Task { await session.setScreenShare(on) } })) {
                        Label(session.screenSharing ? "Stop sharing the screen" : "Share Miisiij's screen",
                              systemImage: "rectangle.on.rectangle")
                    }
                    .tint(Theme.Signal.good)
                } footer: {
                    Text("Shares what Miisiij shows, not the rest of the iPhone.")
                }

                Section {
                    CallDetails(session: session)
                        .padding(.vertical, 6)
                } header: {
                    Text("This call")
                }
            }
            .navigationTitle("Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var isSpeaker: Bool { audio.snapshot.session.route.primaryOutput?.kind == .builtInSpeaker }

    private var routeSentence: String {
        let route = audio.snapshot.session.route
        let output = route.primaryOutput.map(RouteWords.output)
        let input = route.primaryInput.map(RouteWords.input)
        switch (output, input) {
        case let (out?, inp?) where out == inp: return "Sound and microphone: \(out)."
        case let (out?, inp?): return "Sound plays on \(out). The microphone is \(inp)."
        case let (out?, nil): return "Sound plays on \(out)."
        default: return "No sound output yet."
        }
    }
}

// MARK: - Voice call

private struct VoiceCallView: View {
    @Bindable var session: CallSession
    @Environment(CallManager.self) private var calls
    @Environment(AudioRouteManager.self) private var audio
    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .title) private var nameSize: CGFloat = 28
    @State private var statusExpanded = false
    @State private var audioSheet = false
    @State private var heroHeight: CGFloat = 0

    private var peer: CallPeer { CallPeer(session: session, conversation: model.conversation(session.convID)) }
    private var actions: CallActions {
        CallActions(session: session, calls: calls, audio: audio, model: model, router: router, openURL: openURL)
    }

    var body: some View {
        let problem = CallProblems.current(session, audio: audio)
        ZStack {
            Theme.Call.page.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                ScrollView {
                    VStack(spacing: 0) {
                        Spacer(minLength: 24)
                        LevelRings(session: session, diameter: 112) {
                            peer.avatar(112)
                        }
                        Text(session.title)
                            .font(.system(size: nameSize, weight: .bold))
                            .tracking(-0.4)
                            .foregroundStyle(Color.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .padding(.top, 14)
                            .accessibilityAddTraits(.isHeader)
                        CallTimeLine(session: session)
                            .padding(.top, 6)
                        EncryptionLine(session: session)
                            .padding(.top, 10)
                        if session.isGroup, session.participants.count > 1 {
                            GroupVoiceStrip(session: session)
                                .padding(.top, 22)
                        }
                        if let problem {
                            CallStatusPill(problem: problem, session: session, actions: actions, expanded: $statusExpanded)
                                .padding(.top, 18)
                                .padding(.horizontal, 4)
                        }
                        Spacer(minLength: 24)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    // At least as tall as the space, so the person sits in the middle of it; taller at
                    // the largest text sizes, and then it scrolls.
                    .frame(minHeight: heroHeight)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heroHeight = $0 }
                controls
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
            }
        }
        .sheet(isPresented: $audioSheet) { CallAudioSheet(session: session) }
        .onChange(of: problem == nil) { _, healthy in if healthy { statusExpanded = false } }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            CallSquareButton(systemImage: "chevron.down", label: "Hide the call screen", overMedia: false) { actions.minimise() }
            Spacer()
            CallSquareButton(systemImage: "ellipsis", label: "Audio and call options", overMedia: false) { audioSheet = true }
            CallSquareButton(systemImage: "video", label: "Turn camera on", overMedia: false) {
                Task { await session.setCamera(true) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .disabled(session.phase.isEnded)
    }

    private var controls: some View {
        HStack(alignment: .top, spacing: 0) {
            if actions.hasOtherAudioDevices {
                CallControlButton(systemImage: outputIcon, title: "Audio",
                                  accessibilityLabel: "Choose where the sound plays") { audioSheet = true }
                    .frame(maxWidth: .infinity)
            } else {
                CallControlButton(systemImage: "speaker.wave.2.fill", title: "Speaker",
                                  accessibilityLabel: actions.isSpeaker ? "Turn speaker off" : "Turn speaker on",
                                  kind: actions.isSpeaker ? .primary : .neutral) {
                    audio.setSpeakerOverride(!actions.isSpeaker)
                }
                .frame(maxWidth: .infinity)
            }
            CallControlButton(systemImage: session.micMutedByYou ? "mic.slash.fill" : "mic.fill",
                              title: session.micMutedByYou ? "Unmute" : "Mute",
                              kind: session.micMutedByYou ? .primary : .neutral) {
                calls.setMuted(!session.micMutedByYou)
            }
            .frame(maxWidth: .infinity)
            CallControlButton(systemImage: "bubble.left.fill", title: "Chat",
                              accessibilityLabel: "Open the chat") { actions.openChat() }
                .frame(maxWidth: .infinity)
            CallControlButton(systemImage: "phone.down.fill", title: "End", accessibilityLabel: "Hang up",
                              kind: .end) { calls.hangUp() }
                .frame(maxWidth: .infinity)
        }
        .disabled(session.phase.isEnded)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var outputIcon: String {
        switch audio.snapshot.session.route.primaryOutput?.kind {
        case .bluetoothHFP?, .bluetoothA2DP?, .bluetoothLE?, .headphones?, .headsetMic?: return "headphones"
        case .carAudio?: return "car.fill"
        case .airPlay?: return "airplayaudio"
        default: return "speaker.wave.2.fill"
        }
    }
}

/// In a group voice call: who is here, the speaker ringed.
private struct GroupVoiceStrip: View {
    let session: CallSession

    var body: some View {
        HStack(spacing: 14) {
            ForEach(session.participants.prefix(6)) { participant in
                VStack(spacing: 6) {
                    Avatar(seed: participant.userID, name: participant.name, size: 44)
                        .overlay(Circle().strokeBorder(Color.white, lineWidth: participant.identity == session.activeSpeaker ? 2 : 0).padding(-3))
                        .overlay(alignment: .bottomTrailing) {
                            if participant.audioMuted {
                                Image(systemName: "mic.slash.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 18, height: 18)
                                    .background(Circle().fill(Theme.Signal.danger))
                            }
                        }
                    Text(participant.name)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                        .lineLimit(1)
                }
                .frame(width: 64)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(participant.name)\(participant.audioMuted ? ", microphone off" : "")\(participant.identity == session.activeSpeaker ? ", speaking" : "")")
            }
        }
    }
}

// MARK: - Video call

private struct VideoCallView: View {
    @Bindable var session: CallSession
    @Environment(CallManager.self) private var calls
    @Environment(AudioRouteManager.self) private var audio
    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The row with the rest of the controls; a tap on the video shows or hides it.
    @State private var moreControls = false
    @State private var audioSheet = false
    @State private var statusExpanded = false
    @State private var selfCorner: TileCorner = .bottomTrailing
    @State private var selfDrag: CGSize = .zero

    private var peer: CallPeer { CallPeer(session: session, conversation: model.conversation(session.convID)) }
    private var actions: CallActions {
        CallActions(session: session, calls: calls, audio: audio, model: model, router: router, openURL: openURL)
    }

    var body: some View {
        let problem = CallProblems.current(session, audio: audio)
        GeometryReader { geometry in
            ZStack {
                remote
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { moreControls.toggle() }
                    }
                    .accessibilityAction(named: moreControls ? "Hide the call controls" : "Show the call controls") { moreControls.toggle() }
                VStack(spacing: 12) {
                    topBar
                    if let problem {
                        CallStatusPill(problem: problem, session: session, actions: actions, expanded: $statusExpanded)
                    }
                    Spacer()
                    if moreControls {
                        controls
                            .transition(.opacity)
                    }
                    timerPill
                        .padding(.bottom, 12)
                }
                .padding(.horizontal, 16)
                selfView(in: geometry.size)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .sheet(isPresented: $audioSheet) { CallAudioSheet(session: session) }
    }

    // MARK: Remote

    @ViewBuilder
    private var remote: some View {
        let shown = session.participants.filter { $0.videoTrack != nil && $0.videoDecrypts }
        #if DEBUG
        if session.debugSampleVideo, shown.isEmpty {
            SampleVideoBackdrop()
        } else {
            remoteVideo(shown)
        }
        #else
        remoteVideo(shown)
        #endif
    }

    @ViewBuilder
    private func remoteVideo(_ shown: [CallParticipant]) -> some View {
        if session.isGroup, session.participants.count > 1 {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(session.participants) { participant in
                        ParticipantTile(participant: participant, isActive: participant.identity == session.activeSpeaker)
                            .aspectRatio(0.75, contentMode: .fit)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 130)
            }
            .background(Theme.Call.page)
        } else if let participant = shown.first, let track = participant.videoTrack {
            SwiftUIVideoView(track, layoutMode: .fill)
                .accessibilityLabel("\(participant.name)'s video")
        } else {
            ZStack {
                Theme.Call.page
                VStack(spacing: 12) {
                    peer.avatar(112)
                    if let participant = session.participants.first, participant.videoTrack != nil, !participant.videoDecrypts {
                        Text(participant.decryptFailures > 0 ? "The video cannot be decrypted." : "Waiting for encrypted video.")
                            .font(Theme.Font.caption)
                            .foregroundStyle(participant.decryptFailures > 0 ? Theme.Signal.bad : Theme.Call.secondaryText)
                    }
                }
            }
        }
    }

    // MARK: Chrome

    /// Minimise at the left, the name in the middle, the red hang-up square at the right.
    private var topBar: some View {
        HStack(alignment: .center, spacing: 8) {
            CallSquareButton(systemImage: "chevron.left", label: "Hide the call screen") { actions.minimise() }
            Spacer(minLength: 8)
            Text(session.title)
                .font(Theme.Font.headline)
                .foregroundStyle(.white)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            CallSquareButton(systemImage: "phone.down.fill", label: "Hang up", width: 52, danger: true) { calls.hangUp() }
                .disabled(session.phase.isEnded)
        }
        .padding(.top, 8)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    /// The call time, or the phase in words, on a 34 pt flat pill; it also says when the call is
    /// end-to-end encrypted, for VoiceOver.
    private var timerPill: some View {
        HStack(spacing: 6) {
            if session.e2eeVerified {
                Image(systemName: "lock.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .accessibilityLabel("End-to-end encrypted")
            }
            CallTimeLine(session: session, font: .system(.body, design: .default).weight(.medium).monospacedDigit(),
                         color: .white)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 34)
        .miiSurface(.overMedia, in: Capsule(style: .continuous))
        .accessibilityElement(children: .combine)
    }

    /// Mute, camera, flip, audio, chat and screen share, one row of flat squares.
    private var controls: some View {
        HStack(spacing: 10) {
            CallSquareButton(systemImage: session.micMutedByYou ? "mic.slash.fill" : "mic",
                             label: session.micMutedByYou ? "Unmute" : "Mute") {
                calls.setMuted(!session.micMutedByYou)
            }
            CallSquareButton(systemImage: session.cameraOn ? "video" : "video.slash",
                             label: session.cameraOn ? "Turn camera off" : "Turn camera on") {
                Task { await session.setCamera(!session.cameraOn) }
            }
            CallSquareButton(systemImage: "arrow.triangle.2.circlepath.camera", label: "Switch camera") {
                Task { await session.flipCamera() }
            }
            .disabled(!session.cameraOn)
            CallSquareButton(systemImage: "speaker.wave.2", label: "Audio and call options") { audioSheet = true }
            CallSquareButton(systemImage: "bubble.left", label: "Open the chat") { actions.openChat() }
            CallSquareButton(systemImage: session.screenSharing ? "rectangle.on.rectangle.slash" : "rectangle.on.rectangle",
                             label: session.screenSharing ? "Stop sharing the screen" : "Share Miisiij's screen") {
                Task { await session.setScreenShare(!session.screenSharing) }
            }
        }
        .disabled(session.phase.isEnded)
    }

    // MARK: Self view

    @ViewBuilder
    private func selfView(in size: CGSize) -> some View {
        if session.cameraOn, let track = session.localVideoTrack {
            selfTile(SwiftUIVideoView(track, layoutMode: .fill, mirrorMode: session.cameraFront ? .mirror : .off), in: size)
        } else if session.cameraOn, session.debugSampleVideo {
            // Debug builds' sample call only: a still where the camera would be.
            #if DEBUG
            selfTile(SampleSelfView(), in: size)
            #endif
        }
    }

    private func selfTile(_ content: some View, in size: CGSize) -> some View {
        let tile = CGSize(width: 96, height: 132)
        let centers = TileCorner.centers(in: size, tile: tile, top: 72, bottom: moreControls ? 130 : 70, side: 16)
        let center = centers[selfCorner] ?? .zero
        return content
                .frame(width: tile.width, height: tile.height)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.Call.selfViewOutline, lineWidth: 1))
                .position(x: center.x + selfDrag.width, y: center.y + selfDrag.height)
                .gesture(
                    DragGesture()
                        .onChanged { selfDrag = $0.translation }
                        .onEnded { value in
                            let landing = CGPoint(x: center.x + value.predictedEndTranslation.width,
                                                  y: center.y + value.predictedEndTranslation.height)
                            withAnimation(Theme.Motion.animation(Theme.Motion.tileSnap, reduceMotion: reduceMotion)) {
                                selfCorner = TileCorner.nearest(to: landing, in: centers)
                                selfDrag = .zero
                            }
                        }
                )
                .accessibilityLabel("Your camera")
    }
}

/// One person in a group video call.
private struct ParticipantTile: View {
    let participant: CallParticipant
    let isActive: Bool

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(Theme.Call.control)
            if let track = participant.videoTrack, participant.videoDecrypts {
                SwiftUIVideoView(track, layoutMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            } else {
                Avatar(seed: participant.userID, name: participant.name, size: 72)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 6) {
                if participant.audioMuted { Image(systemName: "mic.slash.fill").foregroundStyle(.white) }
                Text(participant.name)
                    .font(Theme.Font.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if participant.videoTrack != nil, !participant.videoDecrypts {
                    Text(participant.decryptFailures > 0 ? "Video cannot be decrypted" : "Waiting for encrypted video")
                        .font(Theme.Font.caption)
                        .foregroundStyle(participant.decryptFailures > 0 ? Theme.Signal.bad : .white.opacity(0.8))
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .miiSurface(.overMedia, in: Capsule())
            .padding(8)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .strokeBorder(isActive ? Color.white : Theme.Call.selfViewOutline, lineWidth: isActive ? 2 : 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(participant.name)\(participant.audioMuted ? ", microphone off" : "")\(isActive ? ", speaking" : "")")
    }
}

// MARK: - Incoming call

private struct IncomingCallView: View {
    let session: CallSession
    @Environment(CallManager.self) private var calls
    @Environment(AppModel.self) private var model
    @ScaledMetric(relativeTo: .title) private var nameSize: CGFloat = 28

    private var peer: CallPeer { CallPeer(session: session, conversation: model.conversation(session.convID)) }

    var body: some View {
        ZStack {
            Theme.Call.page.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.caption.weight(.semibold))
                    Text(session.video ? "End-to-end encrypted video" : "End-to-end encrypted audio")
                        .font(Theme.Font.caption.weight(.medium))
                }
                .foregroundStyle(Theme.Call.secondaryText)
                .padding(.top, 32)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 24)
                LevelRings(session: session, diameter: 112) {
                    peer.avatar(112)
                }
                Text(session.title)
                    .font(.system(size: nameSize, weight: .bold))
                    .tracking(-0.4)
                    .foregroundStyle(Color.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.top, 14)
                    .padding(.horizontal, 24)
                Text(session.video ? "Miisiij video call" : "Miisiij voice call")
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Call.secondaryText)
                    .padding(.top, 6)
                Text("Nothing from this iPhone is sent until you answer.")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Call.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
                    .padding(.horizontal, 32)
                Spacer(minLength: 24)
                HStack(alignment: .top, spacing: 84) {
                    CallControlButton(systemImage: "phone.down.fill", title: "Decline", kind: .end, size: 72) {
                        calls.decline()
                    }
                    CallControlButton(systemImage: session.video ? "video.fill" : "phone.fill", title: "Accept",
                                      accessibilityLabel: "Answer", kind: .accept, size: 72) {
                        calls.answer(session.uuid)
                    }
                }
                .padding(.bottom, 36)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
        }
    }
}

// MARK: - Words and figures

/// Words for where the call's sound goes, as two lines: "Beoplay Grace Case, USB-C" and
/// "iPhone microphone".
enum RouteWords {
    static func output(_ port: PortSnapshot) -> String {
        describe(port)
    }

    static func input(_ port: PortSnapshot) -> String {
        describe(port)
    }

    static func describe(_ port: PortSnapshot) -> String {
        guard !port.kind.isBuiltIn else { return port.kind.plainName }
        let connection: String?
        switch port.kind {
        case .usbAudio: connection = "USB-C"
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: connection = "Bluetooth"
        case .headphones, .headsetMic: connection = "wired"
        case .carAudio: connection = "car"
        case .airPlay: connection = "AirPlay"
        default: connection = nil
        }
        return connection.map { "\(port.name), \($0)" } ?? port.name
    }
}

/// Every number the SDK and WebRTC statistics give, with one line of meaning each.
private struct HealthPanel: View {
    let session: CallSession

    var body: some View {
        let f = session.figures
        VStack(alignment: .leading, spacing: 10) {
            row("Round trip", f.roundTripMs.map { "\($0) ms" }, "Time for a packet to reach the server and come back.")
            row("Jitter", f.jitterMs.map { "\($0) ms" }, "How unevenly audio packets arrive. Under 30 ms is smooth.")
            row("Loss in", f.lossInPercent.map { String(format: "%.1f%%", $0) }, "Packets from the others that never arrived.")
            row("Loss out", f.lossOutPercent.map { String(format: "%.1f%%", $0) }, "Your packets the server reports as lost.")
            row("Bitrate in", f.bitrateInKbps.map { "\($0) kbit/s" }, "Everything you receive, audio and video.")
            row("Bitrate out", f.bitrateOutKbps.map { "\($0) kbit/s" }, "Everything you send.")
            row("Audio codec", f.audioCodec, "The voice codec in use.")
            row("Video codec", f.videoCodec, "The video codec in use.")
            row("Video", [f.resolution, f.fps.map { "\($0) fps" }].compactMap { $0 }.joined(separator: ", ").nilIfEmpty,
                "The size and frame rate of the video you receive.")
            row("Freezes", "\(f.freezes)", "Times the received video stopped for a moment.")
            row("Concealed audio", f.concealedPercent.map { String(format: "%.1f%%", $0) },
                "Audio WebRTC had to invent to cover gaps. Under 2% is not noticeable.")
            row("Path", f.path, "Whether media goes straight between devices or through the server.")
            row("Reconnects", "\(session.reconnectCount)", "Times the call had to reconnect.")
            row("To first audio", ms(session.acceptedAt, session.firstAudioAt), "From answering until the first sound arrived.")
            row("To first video", ms(session.acceptedAt, session.firstVideoAt), "From answering until the first video frame was decoded.")
        }
        .accessibilityElement(children: .contain)
    }

    private func ms(_ start: Date?, _ end: Date?) -> String? {
        guard let start, let end else { return nil }
        return "\(Int(end.timeIntervalSince(start) * 1000)) ms"
    }

    private func row(_ title: String, _ value: String?, _ meaning: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(Theme.Font.caption).foregroundStyle(Theme.Ink.primary)
                Spacer()
                Text(value ?? "not yet").font(Theme.Font.diagnostics).foregroundStyle(Theme.Ink.primary)
            }
            Text(meaning).font(Theme.Font.caption).foregroundStyle(Theme.Ink.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
