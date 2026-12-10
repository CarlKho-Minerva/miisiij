import SwiftUI
import UIKit

/// Chooses the view for one attachment.
struct AttachmentView: View {
    let attachment: Attachment
    let messageID: String
    let mine: Bool
    let isOpening: Bool
    let open: () -> Void

    var body: some View {
        if attachment.isVoice {
            VoiceMessageView(attachment: attachment, id: "\(messageID)-\(attachment.blobID)", mine: mine)
        } else if attachment.isImage {
            ImageAttachmentView(attachment: attachment, isOpening: isOpening, open: open)
        } else if attachment.isVideo {
            VideoAttachmentView(attachment: attachment, isOpening: isOpening, open: open)
        } else {
            FileAttachmentView(attachment: attachment, mine: mine, isOpening: isOpening, open: open)
        }
    }
}

/// A photo: the thumbnail at once, then the full image once it is downloaded and decrypted.
struct ImageAttachmentView: View {
    let attachment: Attachment
    let isOpening: Bool
    let open: () -> Void
    @Environment(AppModel.self) private var model
    @State private var full: UIImage?
    @State private var failed = false

    var body: some View {
        let size = MediaMath.bubbleSize(width: attachment.width, height: attachment.height)
        Button(action: open) {
            ZStack {
                if let full {
                    Image(uiImage: full).resizable().scaledToFill()
                } else if let thumb = attachment.thumbData.flatMap(UIImage.init(data:)) {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Theme.Fill.placeholder
                    Image(systemName: "photo").foregroundStyle(Theme.Ink.secondary)
                }
                if isOpening { ProgressView() }
                if failed {
                    Label("Could not download", systemImage: "exclamationmark.triangle")
                        .font(Theme.Font.micro)
                        .padding(6)
                        .background(Capsule().fill(Theme.Fill.card.opacity(0.9)))
                        .foregroundStyle(Theme.Signal.bad)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Photo")
        .accessibilityHint("Double tap to open it full screen.")
        .task(id: attachment.blobID) { await loadFull(width: size.width) }
    }

    private func loadFull(width: Double) async {
        guard full == nil else { return }
        do {
            let data = try await model.attachmentData(attachment)
            let scale = UITraitCollection.current.displayScale
            let target = CGSize(width: width * scale * 1.2, height: width * scale * 1.2 * 2)
            let image = UIImage(data: data)
            full = await image?.byPreparingThumbnail(ofSize: target) ?? image
            failed = image == nil
        } catch {
            failed = attachment.thumbData == nil
        }
    }
}

/// A video: its thumbnail, a play mark and the duration. Opens in Quick Look.
struct VideoAttachmentView: View {
    let attachment: Attachment
    let isOpening: Bool
    let open: () -> Void

    var body: some View {
        let size = MediaMath.bubbleSize(width: attachment.width, height: attachment.height)
        Button(action: open) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    if let thumb = attachment.thumbData.flatMap(UIImage.init(data:)) {
                        Image(uiImage: thumb).resizable().scaledToFill()
                    } else {
                        Theme.Fill.placeholder
                    }
                    if isOpening {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(Circle().fill(Color.black.opacity(0.45)))
                    }
                }
                .frame(width: size.width, height: size.height)
                if let ms = attachment.durationMS, ms > 0 {
                    Text(MediaMath.durationLabel(milliseconds: ms))
                        .font(Theme.Font.micro.monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.5)))
                        .padding(8)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Video, \(MediaMath.durationLabel(milliseconds: attachment.durationMS ?? 0))")
        .accessibilityHint("Double tap to play it.")
    }
}

/// Any other file: its name and size. Opens in Quick Look.
struct FileAttachmentView: View {
    let attachment: Attachment
    let mine: Bool
    let isOpening: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill((mine ? Theme.Accent.outgoingText : Theme.Ink.primary).opacity(0.08))
                    if isOpening {
                        ProgressView()
                    } else {
                        Image(systemName: "doc.text")
                            .font(.system(size: 20))
                    }
                }
                .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.name ?? "File")
                        .font(Theme.Font.secondary.weight(.semibold))
                        .lineLimit(2)
                    Text(MediaMath.byteCount(attachment.size))
                        .font(Theme.Font.caption)
                        .opacity(0.75)
                }
            }
            .foregroundStyle(mine ? Theme.Accent.outgoingText : Theme.Ink.primary)
            .frame(maxWidth: 260, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("File \(attachment.name ?? ""), \(MediaMath.byteCount(attachment.size))")
        .accessibilityHint("Double tap to open it.")
    }
}

/// A voice message: play and pause, the waveform as a scrubber, and the duration.
struct VoiceMessageView: View {
    let attachment: Attachment
    let id: String
    let mine: Bool
    @Environment(AppModel.self) private var model
    @Environment(AudioRouteManager.self) private var audio
    @Environment(CallManager.self) private var calls
    @Environment(VoicePlayer.self) private var player

    private var current: Bool { player.isCurrent(id) }
    private var playing: Bool { current && player.isPlaying }
    private var loading: Bool { player.loadingID == id }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                toggle(from: nil)
            } label: {
                ZStack {
                    Circle().fill(mine ? Theme.Accent.outgoingText : Theme.Ink.primary)
                    if loading {
                        ProgressView().tint(mine ? Theme.Accent.outgoing : Theme.Accent.incoming)
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(mine ? Theme.Accent.outgoing : Theme.Accent.incoming)
                    }
                }
                .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playing ? "Pause voice message" : "Play voice message")

            WaveformScrubber(levels: attachment.waveformBytes, progress: current ? player.progress : 0,
                             tint: mine ? Theme.Accent.outgoingText : Theme.Ink.primary) { position, done in
                if current {
                    player.seek(id: id, to: position)
                } else if done {
                    toggle(from: position)
                }
            }
            .frame(width: 150, height: 30)
            .accessibilityElement()
            .accessibilityLabel("Position")
            .accessibilityValue("\(Int((current ? player.progress : 0) * 100)) percent")
            .accessibilityAdjustableAction { direction in
                let step = 0.1
                let now = current ? player.progress : 0
                player.seek(id: id, to: direction == .increment ? now + step : now - step)
            }

            Text(MediaMath.durationLabel(milliseconds: timeShown))
                .font(Theme.Font.caption.monospacedDigit())
                .foregroundStyle(mine ? Theme.Accent.outgoingText.opacity(0.7) : Theme.Ink.secondary)
        }
        .padding(.vertical, 2)
    }

    private var timeShown: Int {
        let total = attachment.durationMS ?? 0
        guard current else { return total }
        return Int(Double(total) * player.progress)
    }

    private func toggle(from position: Double?) {
        if playing, position == nil {
            player.pause()
            return
        }
        if calls.session != nil {
            player.error = "Voice messages are paused during a call."
            return
        }
        let attachment = attachment
        Task {
            await player.play(id: id, from: position, audio: audio) {
                try await model.attachmentData(attachment)
            }
        }
    }
}

/// Bars of a waveform that fill as it plays; dragging across them moves the position.
struct WaveformScrubber: View {
    let levels: [UInt8]
    let progress: Double
    let tint: Color
    /// Position 0...1, and whether the drag ended.
    let onScrub: (Double, Bool) -> Void

    var body: some View {
        GeometryReader { geometry in
            let count = max(8, Int(geometry.size.width / 4.5))
            let bars = MediaMath.bars(from: levels, count: count)
            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(bars.enumerated()), id: \.offset) { index, level in
                    Capsule()
                        .fill(Double(index) / Double(count) < progress ? tint : tint.opacity(0.35))
                        .frame(height: max(3, geometry.size.height * CGFloat(level) / 255))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        onScrub(min(max(0, value.location.x / geometry.size.width), 1), false)
                    }
                    .onEnded { value in
                        onScrub(min(max(0, value.location.x / geometry.size.width), 1), true)
                    }
            )
        }
    }
}
