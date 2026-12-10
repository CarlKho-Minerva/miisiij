import Foundation
import UniformTypeIdentifiers

// Pure helpers for the chat's media: sizes, waveforms, labels. Unit-tested in
// MiisiijTests/ChatViewLogicTests.swift.

enum MediaMath {
    /// Longest side of a thumbnail, from docs/ENGINE_API.md.
    static let thumbLongestSide = 320
    /// Thumbnails must stay under this many bytes.
    static let thumbMaxBytes = 24 * 1024
    /// Longest side of a photo as it is sent. Big enough for a full-screen view, small enough to
    /// send quickly on a weak network.
    static let photoLongestSide = 2560
    /// A voice message waveform has at most this many bars.
    static let waveformBars = 64

    /// Scales `width` by `height` down so the longest side is at most `longest`, keeping the
    /// aspect ratio. Never scales up. Each side is at least 1.
    static func fit(width: Int, height: Int, longest: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (max(1, width), max(1, height)) }
        let largest = max(width, height)
        guard largest > longest else { return (width, height) }
        let scale = Double(longest) / Double(largest)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    /// Maps an AVAudioRecorder average power (dBFS, -160...0) to one waveform byte. -55 dBFS and
    /// below is silence; 0 dBFS is 255.
    static func waveformByte(dB: Float) -> UInt8 {
        guard dB.isFinite else { return 0 }
        let floor: Float = -55
        let clamped = min(0, max(floor, dB))
        let fraction = (clamped - floor) / -floor
        return UInt8((fraction * 255).rounded())
    }

    /// Reduces a list of loudness samples to at most `bars` values. Each bar is the loudest sample
    /// in its slice, so short syllables stay visible.
    static func downsample(_ levels: [UInt8], to bars: Int = waveformBars) -> [UInt8] {
        guard bars > 0, !levels.isEmpty else { return [] }
        guard levels.count > bars else { return levels }
        var result: [UInt8] = []
        result.reserveCapacity(bars)
        for bar in 0..<bars {
            let start = bar * levels.count / bars
            let end = max(start + 1, (bar + 1) * levels.count / bars)
            result.append(levels[start..<min(end, levels.count)].max() ?? 0)
        }
        return result
    }

    /// Stretches or shrinks a stored waveform to `bars` values for drawing. Empty input gives a
    /// flat, quiet line so the player still has something to scrub over.
    static func bars(from waveform: [UInt8], count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        guard !waveform.isEmpty else { return Array(repeating: 24, count: count) }
        if waveform.count == count { return waveform }
        if waveform.count > count { return downsample(waveform, to: count) }
        return (0..<count).map { waveform[$0 * waveform.count / count] }
    }

    /// "0:07", "1:05", "12:30".
    static func durationLabel(milliseconds: Int) -> String {
        let total = max(0, Int((Double(milliseconds) / 1000).rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// "12 KB", "3.4 MB", in the person's locale.
    static func byteCount(_ size: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    /// The MIME type for a file name, or a generic one.
    static func mimeType(forFileName name: String) -> String {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return "application/octet-stream" }
        return type.preferredMIMEType ?? "application/octet-stream"
    }

    /// A safe local file name for an attachment, with an extension that matches its MIME type so
    /// Quick Look knows how to open it.
    static func fileName(for name: String?, mime: String, fallbackStem: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-()"))
        var base = (name ?? "").unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if base.isEmpty { base = fallbackStem }
        if base.count > 80 { base = String(base.suffix(80)) }
        let hasExtension = !(base as NSString).pathExtension.isEmpty
        if !hasExtension, let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            base += "." + ext
        }
        return base
    }

    /// Display size of an image bubble: at most `maxWidth` wide and `maxHeight` tall, keeping the
    /// aspect ratio. Unknown sizes are shown square.
    static func bubbleSize(width: Int?, height: Int?, maxWidth: Double = 240, maxHeight: Double = 320) -> (width: Double, height: Double) {
        guard let width, let height, width > 0, height > 0 else { return (maxWidth * 0.8, maxWidth * 0.8) }
        let aspect = Double(width) / Double(height)
        var w = maxWidth
        var h = w / aspect
        if h > maxHeight {
            h = maxHeight
            w = h * aspect
        }
        return (max(80, w), max(60, h))
    }
}

/// Words for the typing indicator.
enum TypingWords {
    static func sentence(_ names: [String]) -> String? {
        switch names.count {
        case 0: return nil
        case 1: return "\(names[0]) is typing."
        case 2: return "\(names[0]) and \(names[1]) are typing."
        default: return "\(names[0]) and \(names.count - 1) others are typing."
        }
    }
}
