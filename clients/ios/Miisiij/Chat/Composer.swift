import SwiftUI

/// The message field with its attach menu, send button and hold-to-record microphone.
struct Composer: View {
    @Binding var text: String
    let replyingTo: MessageView?
    let editing: MessageView?
    let myUserID: String?
    let recorder: VoiceRecorder
    let canUseCamera: Bool
    let onSend: () -> Void
    let onCancelReplyOrEdit: () -> Void
    let onPickPhotos: () -> Void
    let onCamera: () -> Void
    let onFile: () -> Void
    let onStartRecording: () -> Void
    let onFinishRecording: (_ cancelled: Bool) -> Void
    @FocusState.Binding var focused: Bool

    @State private var dragOffset: CGFloat = 0
    @State private var isHolding = false
    private let cancelDistance: CGFloat = 90

    private var trimmedEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isRecording: Bool { recorder.state == .recording || recorder.state == .preparing }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            VStack(spacing: 8) {
                if let editing {
                    header(title: "Editing your message", line: editing.text, icon: "pencil")
                } else if let replyingTo {
                    header(title: replyingTo.mine ? "Replying to yourself" : "Replying to \(replyingTo.senderName.isEmpty ? "someone" : replyingTo.senderName)",
                           line: MessagePreview.line(for: replyingTo, myUserID: myUserID), icon: "arrowshape.turn.up.left")
                }
                if case .failed(let reason) = recorder.state {
                    HStack(alignment: .top, spacing: 8) {
                        Text(reason)
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Signal.bad)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Dismiss") { recorder.clearFailure() }
                            .font(Theme.Font.caption.weight(.semibold))
                            .foregroundStyle(Theme.Ink.primary)
                    }
                    .padding(12)
                    .miiSurface(.raised, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                }
                HStack(alignment: .bottom, spacing: 8) {
                    if !isRecording {
                        attachMenu
                    }
                    Group {
                        if isRecording {
                            recordingStrip
                        } else {
                            TextField("Message", text: $text,
                                      prompt: Text("Message").foregroundStyle(Theme.Ink.tertiary),
                                      axis: .vertical)
                                .font(Theme.Font.body)
                                .foregroundStyle(Theme.Ink.primary)
                                .lineLimit(1...5)
                                .focused($focused)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .frame(minHeight: 44)
                                .accessibilityLabel(editing != nil ? "Edit message" : "Message")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .miiSurface(.field, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
                    trailingButton
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
        .background(Theme.Page.background.ignoresSafeArea(edges: .bottom))
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }

    /// The camera and microphone capsule while the field is empty; one round Send (or Save) once
    /// there is something to send.
    @ViewBuilder
    private var trailingButton: some View {
        ZStack {
            if trimmedEmpty, editing == nil {
                mediaCapsule
                    .transition(.opacity)
            } else {
                Button(action: onSend) {
                    Image(systemName: editing != nil ? "checkmark" : "arrow.up")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Theme.Accent.onAccent)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Theme.Accent.send))
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel(editing != nil ? "Save the edit" : "Send")
                .transition(.opacity)
            }
        }
        .animation(Theme.Motion.animation(Theme.Motion.composer, reduceMotion: reduceMotion), value: trimmedEmpty)
        .sensoryFeedback(.impact(weight: .light), trigger: trimmedEmpty)
    }

    /// 84 by 44: the camera (or the photo library where there is no camera) and the hold-to-record
    /// microphone.
    private var mediaCapsule: some View {
        HStack(spacing: 0) {
            Button(action: canUseCamera ? onCamera : onPickPhotos) {
                Image(systemName: "camera")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 42, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .disabled(isRecording)
            .accessibilityLabel(canUseCamera ? "Take a photo or video" : "Choose a photo or video")
            micButton
        }
        .foregroundStyle(Theme.Accent.onAccent)
        .background(Capsule(style: .continuous).fill(Theme.Accent.send))
    }

    private func header(title: String, line: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(Theme.Ink.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Theme.Font.caption.weight(.semibold)).foregroundStyle(Theme.Ink.primary)
                Text(line).font(Theme.Font.caption).foregroundStyle(Theme.Ink.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: onCancelReplyOrEdit) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Theme.Ink.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -8)
            .accessibilityLabel(editing != nil ? "Stop editing" : "Stop replying")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .miiSurface(.raised, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private var attachMenu: some View {
        Menu {
            Button(action: onPickPhotos) { Label("Photo or video", systemImage: "photo.on.rectangle") }
            if canUseCamera {
                Button(action: onCamera) { Label("Camera", systemImage: "camera") }
            }
            Button(action: onFile) { Label("File", systemImage: "doc") }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Theme.Accent.onAccent)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Theme.Accent.plus))
                .contentShape(Circle())
        }
        .disabled(editing != nil)
        .opacity(editing != nil ? 0.45 : 1)
        .accessibilityLabel("Attach a photo, video or file")
    }

    private var recordingStrip: some View {
        HStack(spacing: 10) {
            Circle().fill(Theme.Signal.bad).frame(width: 10, height: 10)
                .accessibilityHidden(true)
            Text(MediaMath.durationLabel(milliseconds: Int(recorder.elapsed * 1000)))
                .font(Theme.Font.body.monospacedDigit())
                .foregroundStyle(Theme.Ink.primary)
            HStack(spacing: 2) {
                ForEach(Array(recorder.recentLevels.enumerated()), id: \.offset) { _, level in
                    Capsule().fill(Theme.Ink.primary.opacity(0.6))
                        .frame(width: 2.5, height: max(3, 24 * CGFloat(level) / 255))
                }
            }
            .frame(height: 24)
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            Text(dragOffset < -cancelDistance ? "Release to cancel" : "Slide left to cancel")
                .font(Theme.Font.caption)
                .foregroundStyle(dragOffset < -cancelDistance ? Theme.Signal.bad : Theme.Ink.secondary)
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Recording a voice message, \(Int(recorder.elapsed)) seconds. Lift your finger to send, or slide left to cancel.")
    }

    private var micButton: some View {
        Image(systemName: isHolding ? "mic.fill" : "mic")
            .font(.system(size: 17, weight: .medium))
            .frame(width: 42, height: 44)
            .contentShape(Rectangle())
            .offset(x: min(0, dragOffset))
            .animation(Theme.Motion.animation(Theme.Motion.composer, reduceMotion: reduceMotion), value: isHolding)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isHolding {
                            isHolding = true
                            onStartRecording()
                        }
                        dragOffset = value.translation.width
                    }
                    .onEnded { _ in
                        let cancelled = dragOffset < -cancelDistance
                        isHolding = false
                        dragOffset = 0
                        onFinishRecording(cancelled)
                    }
            )
            .accessibilityLabel("Record a voice message")
            .accessibilityHint("Touch and hold to record, lift to send.")
            .accessibilityAction(named: "Start recording") { onStartRecording() }
            .accessibilityAction(named: "Send recording") { onFinishRecording(false) }
            .accessibilityAction(named: "Cancel recording") { onFinishRecording(true) }
    }
}
