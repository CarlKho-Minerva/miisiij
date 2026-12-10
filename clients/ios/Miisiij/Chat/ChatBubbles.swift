import SwiftUI
import UIKit

/// What a bubble needs to know about its surroundings.
struct BubbleContext {
    var myUserID: String?
    var isGroup: Bool
    var otherMemberCount: Int
    var replyLookup: (String) -> MessageView?
}

/// Actions a bubble can ask the chat to take.
struct BubbleActions {
    var reply: (MessageView) -> Void
    var react: (MessageView, String) -> Void
    var edit: (MessageView) -> Void
    var delete: (MessageView) -> Void
    var retry: (MessageView) -> Void
    var open: (Attachment) -> Void
    var transcribe: ((MessageView, Attachment) -> Void)?
}

/// Which messages show their time underneath: the last one, and any one followed by a pause of
/// more than five minutes. A run of messages sent together shares one time, as in the design.
enum MessageTimes {
    static let pause: Int64 = 5 * 60 * 1000

    static func shown(_ messages: [MessageView]) -> Set<String> {
        var ids = Set<String>()
        for (index, message) in messages.enumerated() {
            if index == messages.count - 1 || messages[index + 1].ts - message.ts > pause {
                ids.insert(message.id)
            }
        }
        return ids
    }
}

extension VerticalAlignment {
    /// The bottom of a message's bubble, so the avatar beside it lines up with the bubble and not
    /// with the time underneath.
    private enum BubbleBottom: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.bottom] }
    }
    static let bubbleBottom = VerticalAlignment(BubbleBottom.self)
}

/// One message: the sender's name above a group run, a 32 pt avatar beside its last bubble, the
/// flat bubble with the read mark inside, reactions, and the time outside under the run.
struct MessageRow: View {
    let message: MessageView
    let position: BubblePosition
    let showSender: Bool
    let context: BubbleContext
    let actions: BubbleActions
    var openingBlobID: String?
    var transcript: String?
    /// Whether the time shows under this bubble (see `MessageTimes`).
    var showsTime = true
    @Environment(VoicePlayer.self) private var player
    @Environment(\.dynamicTypeSize) private var typeSize

    private var mine: Bool { message.mine }
    private var endsRun: Bool { position == .last || position == .single }
    private var startsRun: Bool { position == .first || position == .single }
    /// Group chats show a 32 pt avatar beside the last bubble of each person's run.
    private var showsAvatarColumn: Bool { context.isGroup && !mine }
    private static let avatarSize: CGFloat = 32

    var body: some View {
        HStack(alignment: .bubbleBottom, spacing: 8) {
            if showsAvatarColumn {
                if endsRun {
                    Avatar(seed: message.sender, name: message.senderName, size: Self.avatarSize)
                        .alignmentGuide(.bubbleBottom) { $0[.bottom] }
                } else {
                    Color.clear.frame(width: Self.avatarSize, height: 1)
                }
            }
            column
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        // 16 between senders, 4 within a run.
        .padding(.top, startsRun ? 16 : 4)
    }

    private var column: some View {
        VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
            if showSender, !mine {
                Text(message.senderName.isEmpty ? "Someone" : message.senderName)
                    .miiType(.sender)
                    .foregroundStyle(Theme.Ink.secondary)
                    .padding(.leading, 14)
                    .padding(.bottom, 2)
                    .accessibilityHidden(true)
            }
            bubble
                .contextMenu { menu }
                .alignmentGuide(.bubbleBottom) { $0[.bottom] }
            if !message.reactions.isEmpty, !message.deleted {
                ReactionChips(reactions: message.reactions, myUserID: context.myUserID) { emoji in
                    actions.react(message, emoji)
                }
            }
            if let transcript {
                Text(transcript)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.secondary)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: 280, alignment: mine ? .trailing : .leading)
                    .accessibilityLabel("Transcript: \(transcript)")
            }
            if message.state == "failed", mine {
                Label("Not sent. Tap to try again.", systemImage: "exclamationmark.circle.fill")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Signal.bad)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                    .onTapGesture { actions.retry(message) }
                    .accessibilityAddTraits(.isButton)
            }
            meta
        }
        // At most 75 percent of the width, capped at 290; wider at the accessibility sizes.
        .containerRelativeFrame(.horizontal, alignment: mine ? .trailing : .leading) { width, _ in
            let room = width - (showsAvatarColumn ? Self.avatarSize + 8 : 0)
            return typeSize.isAccessibilitySize ? room * 0.92 : min(room * 0.75, 290)
        }
    }

    // MARK: Bubble

    private var mediaOnly: Bool {
        !message.deleted && message.text.isEmpty && message.replyTo == nil && !message.attachments.isEmpty
            && message.attachments.allSatisfy { $0.isImage || $0.isVideo }
    }

    private var textColor: Color { mine ? Theme.Accent.outgoingText : Theme.Accent.incomingText }
    private var metaColor: Color { textColor.opacity(0.6) }

    @ViewBuilder
    private var bubble: some View {
        if mediaOnly {
            mediaBubble
        } else {
            textBubble
        }
    }

    private var textBubble: some View {
        VStack(alignment: .leading, spacing: 6) {
            if message.deleted {
                Text(mine ? "You deleted this message." : "This message was deleted.")
                    .font(Theme.Font.body.italic())
                    .foregroundStyle(metaColor)
            } else {
                if let replyTo = message.replyTo {
                    ReplyQuote(quoted: context.replyLookup(replyTo), mine: mine, myUserID: context.myUserID)
                }
                ForEach(message.attachments, id: \.blobID) { attachment in
                    AttachmentView(attachment: attachment, messageID: message.id, mine: mine,
                                   isOpening: openingBlobID == attachment.blobID) {
                        actions.open(attachment)
                    }
                }
            }
            if !message.deleted, !message.text.isEmpty {
                HStack(alignment: .lastTextBaseline, spacing: 10) {
                    Text(Self.linked(message.text, mine: mine))
                        .font(Theme.Font.body)
                        .tracking(-0.1)
                        .foregroundStyle(textColor)
                        .tint(textColor)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let glyph = readMarkGlyph {
                        Image(systemName: glyph)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(metaColor)
                            .accessibilityHidden(true)
                    }
                }
            } else if let glyph = readMarkGlyph {
                Image(systemName: glyph)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(metaColor)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(shape.fill(mine ? Theme.Accent.outgoing : Theme.Accent.incoming))
        .overlay {
            if mine, let outline = Theme.Accent.outgoingOutline { shape.strokeBorder(outline, lineWidth: 1) }
        }
        .contentShape(.contextMenuPreview, shape)
        .opacity(message.state == "sending" ? 0.7 : 1)
        .onTapGesture {
            if message.state == "failed" { actions.retry(message) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint(message.state == "failed" ? "Double tap to send it again." : "")
    }

    /// A photo or video on its own: no bubble around it.
    private var mediaBubble: some View {
        VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
            ForEach(message.attachments, id: \.blobID) { attachment in
                AttachmentView(attachment: attachment, messageID: message.id, mine: mine,
                               isOpening: openingBlobID == attachment.blobID) {
                    actions.open(attachment)
                }
            }
        }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Theme.Radius.bubble, style: .continuous))
        .opacity(message.state == "sending" ? 0.7 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    /// The delivery mark inside my last bubble of a run (or any bubble still sending).
    private var readMarkGlyph: String? {
        guard mine, endsRun || message.state == "sending" else { return nil }
        return deliveryGlyph
    }

    /// The time outside, under the last bubble of a run, with "Edited" and the disappearing timer.
    @ViewBuilder
    private var meta: some View {
        if (endsRun && showsTime) || message.edited {
            HStack(spacing: 4) {
                if message.edited, !message.deleted { Text("Edited") }
                if endsRun, showsTime { Text(message.date, style: .time) }
                if message.expireSecs > 0 { Image(systemName: "timer") }
                if mediaOnly, let glyph = readMarkGlyph { Image(systemName: glyph) }
            }
            .font(Theme.Font.timestamp)
            .foregroundStyle(Theme.Ink.tertiary)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .accessibilityHidden(true)
        }
    }

    private var deliveryGlyph: String? {
        switch DeliveryState.of(message, otherMemberCount: context.otherMemberCount) {
        case .sending: return "clock"
        case .sent: return "checkmark"
        case .delivered: return "checkmark.circle"
        case .read: return "checkmark.circle.fill"
        case .failed: return nil
        }
    }

    /// Radius 20 everywhere, 6 on the sender-side bottom corner of the last bubble in a run.
    private var shape: UnevenRoundedRectangle {
        let big = Theme.Radius.bubble
        let tail = endsRun ? Theme.Radius.bubbleTight : big
        if mine {
            return UnevenRoundedRectangle(topLeadingRadius: big, bottomLeadingRadius: big,
                                          bottomTrailingRadius: tail, topTrailingRadius: big, style: .continuous)
        }
        return UnevenRoundedRectangle(topLeadingRadius: big, bottomLeadingRadius: tail,
                                      bottomTrailingRadius: big, topTrailingRadius: big, style: .continuous)
    }

    // MARK: Menu

    @ViewBuilder
    private var menu: some View {
        if !message.deleted, message.state != "sending" {
            ControlGroup {
                ForEach(Reactions.quick.prefix(3), id: \.self) { emoji in
                    Button(emoji) { actions.react(message, emoji) }
                        .accessibilityLabel("React with \(emoji)")
                }
            }
            ControlGroup {
                ForEach(Reactions.quick.suffix(3), id: \.self) { emoji in
                    Button(emoji) { actions.react(message, emoji) }
                        .accessibilityLabel("React with \(emoji)")
                }
            }
            Button { actions.reply(message) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
            if !message.text.isEmpty {
                Button {
                    UIPasteboard.general.string = message.text
                } label: { Label("Copy", systemImage: "doc.on.doc") }
            }
            if mine, !message.text.isEmpty, message.state != "failed" {
                Button { actions.edit(message) } label: { Label("Edit", systemImage: "pencil") }
            }
            #if MIISIIJ_ASSISTANTS
            if let transcribe = actions.transcribe, let voice = message.attachments.first(where: \.isVoice) {
                Button { transcribe(message, voice) } label: {
                    Label("Transcribe on this iPhone", systemImage: "text.bubble")
                }
            }
            #endif
        }
        if message.state == "failed" {
            Button { actions.retry(message) } label: { Label("Send again", systemImage: "arrow.clockwise") }
        }
        if !message.deleted || mine {
            Button(role: .destructive) { actions.delete(message) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    // MARK: Words

    private var accessibilityText: String {
        var parts: [String] = []
        parts.append(mine ? "You" : (message.senderName.isEmpty ? "Someone" : message.senderName))
        if message.deleted {
            parts.append("This message was deleted.")
        } else {
            if message.replyTo != nil { parts.append("Reply.") }
            for attachment in message.attachments {
                if attachment.isVoice {
                    parts.append("Voice message, \(MediaMath.durationLabel(milliseconds: attachment.durationMS ?? 0)).")
                } else if attachment.isImage { parts.append("Photo.") }
                else if attachment.isVideo { parts.append("Video.") }
                else { parts.append("File \(attachment.name ?? "").") }
            }
            if !message.text.isEmpty { parts.append(message.text) }
        }
        parts.append(message.date.formatted(date: .omitted, time: .shortened) + ".")
        if message.edited, !message.deleted { parts.append("Edited.") }
        if mine {
            parts.append(DeliveryState.of(message, otherMemberCount: context.otherMemberCount).words + ".")
        } else if message.state == "failed" {
            parts.append("Not sent.")
        }
        return parts.joined(separator: " ")
    }

    /// Makes web addresses tappable.
    static func linked(_ text: String, mine: Bool) -> AttributedString {
        var attributed = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return attributed }
        let ns = text as NSString
        for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower..<upper].link = url
            attributed[lower..<upper].underlineStyle = .single
        }
        return attributed
    }
}

/// The quoted message inside a reply bubble and above the composer.
struct ReplyQuote: View {
    let quoted: MessageView?
    let mine: Bool
    let myUserID: String?

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(mine ? Theme.Accent.outgoingText.opacity(0.5) : Theme.Ink.primary.opacity(0.5))
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(author)
                    .font(Theme.Font.caption.weight(.semibold))
                Text(line)
                    .font(Theme.Font.caption)
                    .lineLimit(2)
            }
            .foregroundStyle(mine ? Theme.Accent.outgoingText.opacity(0.75) : Theme.Ink.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("In reply to \(author): \(line)")
    }

    private var author: String {
        guard let quoted else { return "An earlier message" }
        return quoted.mine ? "You" : (quoted.senderName.isEmpty ? "Someone" : quoted.senderName)
    }

    private var line: String {
        guard let quoted else { return "That message is not on this phone." }
        let preview = MessagePreview.line(for: quoted, myUserID: myUserID)
        return preview.hasPrefix("You: ") ? String(preview.dropFirst(5)) : preview
    }
}

/// Reaction counts under a bubble. Tapping one adds or removes my reaction.
struct ReactionChips: View {
    let reactions: [String: [String]]
    let myUserID: String?
    let toggle: (String) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Reactions.summary(reactions, myUserID: myUserID), id: \.emoji) { item in
                Button { toggle(item.emoji) } label: {
                    HStack(spacing: 3) {
                        Text(item.emoji)
                        if item.count > 1 {
                            Text("\(item.count)").font(Theme.Font.micro.monospacedDigit())
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
                    .miiSurface(item.mine ? .selected : .outlined, in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(item.mine ? Theme.Ink.onSolid : Theme.Ink.primary)
                .accessibilityLabel("\(item.emoji), \(item.count)\(item.mine ? ", including you" : "")")
                .accessibilityHint(item.mine ? "Double tap to remove your reaction." : "Double tap to react with this.")
            }
        }
        .padding(.horizontal, 6)
    }
}

/// A centred sentence for a system message: plain text, no box.
struct NoticeRow: View {
    let sentence: String

    var body: some View {
        Text(sentence)
            .font(Theme.Font.caption.weight(.medium))
            .foregroundStyle(Theme.Ink.tertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 40)
            .padding(.vertical, 10)
    }
}

/// "Today", "Yesterday", "Monday 7 December": a centred 13 pt label with a hairline either side.
struct DaySeparator: View {
    let label: String

    var body: some View {
        HStack(spacing: 12) {
            Hairline()
            Text(label)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.tertiary)
                .fixedSize()
            Hairline()
        }
        .padding(.top, 20)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
