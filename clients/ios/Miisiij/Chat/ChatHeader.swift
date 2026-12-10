import SwiftUI

/// The chat's header bar, left aligned: the round back button, the 40 pt avatar (a group shows its
/// three-circle cluster), the name over its subtitle, and at the right one outlined capsule holding
/// the video and voice call buttons. A hairline underneath.
struct ChatHeader: View {
    let conversation: ConversationView?
    let subtitle: String?
    let canCall: Bool
    let onBack: () -> Void
    let onInfo: () -> Void
    let onCall: (_ video: Bool) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    private var title: String { conversation.map(ConversationNames.title) ?? "Conversation" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                CircleButton(systemImage: "chevron.left", label: "Back", action: onBack)
                Button(action: onInfo) {
                    HStack(spacing: 10) {
                        if let conversation, !typeSize.isAccessibilitySize {
                            ConversationAvatar(conversation: conversation, size: 40)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title)
                                .miiType(.headerName)
                                .foregroundStyle(Theme.Ink.primary)
                                .lineLimit(1)
                            if let subtitle {
                                Text(subtitle)
                                    .font(Theme.Font.caption)
                                    .foregroundStyle(Theme.Ink.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel(subtitle.map { "\(title). \($0)" } ?? title)
                .accessibilityHint("Opens the conversation settings.")
                callCapsule
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 10)
            Hairline()
        }
        .background(Theme.Page.background.ignoresSafeArea(edges: .top))
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    /// One outlined capsule, 88 by 44, with video and voice.
    private var callCapsule: some View {
        HStack(spacing: 0) {
            Button { onCall(true) } label: {
                Image(systemName: "video")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Start a video call")
            Button { onCall(false) } label: {
                Image(systemName: "phone")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Start a voice call")
        }
        .buttonStyle(PressScaleStyle())
        .foregroundStyle(Theme.Ink.primary)
        .padding(.horizontal, 2)
        .miiSurface(.outlined, in: Capsule(style: .continuous))
        .disabled(!canCall)
        .opacity(canCall ? 1 : 0.4)
    }
}
