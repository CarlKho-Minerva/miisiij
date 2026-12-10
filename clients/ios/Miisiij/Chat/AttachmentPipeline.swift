import AVFoundation
import Foundation
import UIKit
import UniformTypeIdentifiers

/// A file ready to upload: the bytes and everything the attachment's metadata carries.
struct PreparedAttachment: Sendable {
    var data: Data
    var mime: String
    var name: String?
    var width: Int?
    var height: Int?
    var durationMS: Int?
    var thumb: Data?
    var voice = false
    var waveform: [UInt8]?

    /// What the chat says while this uploads.
    var uploadingLabel: String {
        if voice { return "Sending a voice message." }
        if mime.hasPrefix("image/") { return "Sending a photo." }
        if mime.hasPrefix("video/") { return "Sending a video." }
        return "Sending \(name ?? "a file")."
    }

    var meta: Args {
        var meta: Args = ["mime": mime]
        if let name { meta["name"] = name }
        if let width { meta["width"] = width }
        if let height { meta["height"] = height }
        if let durationMS { meta["duration_ms"] = durationMS }
        // The engine reads bytes as base64url without padding; standard base64 is dropped.
        if let thumb { meta["thumb"] = Base64URL.encode(thumb) }
        if voice { meta["voice"] = true }
        if let waveform, !waveform.isEmpty { meta["waveform"] = Base64URL.encode(Data(waveform)) }
        return meta
    }
}

enum AttachmentError: LocalizedError {
    case unreadable
    case tooLarge(limit: Int)
    case notAnImage

    var errorDescription: String? {
        switch self {
        case .unreadable: return "That file could not be read."
        case .tooLarge(let limit): return "That file is too large to send. This server accepts files up to \(MediaMath.byteCount(limit))."
        case .notAnImage: return "That photo could not be read."
        }
    }
}

/// Turns photos, videos and files into `PreparedAttachment`s on this phone. Thumbnails are made
/// here; nothing leaves the phone until the engine encrypts and uploads it.
enum AttachmentPreparer {
    /// A photo, re-encoded as JPEG with its orientation applied. Re-encoding also drops the
    /// original's metadata, such as where the photo was taken.
    static func photo(data: Data, name: String?) throws -> PreparedAttachment {
        guard let image = UIImage(data: data) else { throw AttachmentError.notAnImage }
        return try photo(image: image, name: name)
    }

    static func photo(image: UIImage, name: String?) throws -> PreparedAttachment {
        let pixelWidth = Int(image.size.width * image.scale)
        let pixelHeight = Int(image.size.height * image.scale)
        let full = MediaMath.fit(width: pixelWidth, height: pixelHeight, longest: MediaMath.photoLongestSide)
        let rendered = render(image, width: full.width, height: full.height)
        guard let jpeg = rendered.jpegData(compressionQuality: 0.82) else { throw AttachmentError.notAnImage }
        let stem = name.map { ($0 as NSString).deletingPathExtension } ?? "Photo"
        return PreparedAttachment(data: jpeg, mime: "image/jpeg", name: stem + ".jpg",
                                  width: full.width, height: full.height, thumb: thumbnail(for: rendered))
    }

    /// A video from a file: its bytes, duration, size and a thumbnail of the first frame.
    static func video(url: URL, name: String?) async throws -> PreparedAttachment {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        var width: Int?
        var height: Int?
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let rect = CGRect(origin: .zero, size: size).applying(transform)
            width = Int(abs(rect.width).rounded())
            height = Int(abs(rect.height).rounded())
        }
        var thumb: Data?
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: MediaMath.thumbLongestSide, height: MediaMath.thumbLongestSide)
        if let frame = try? await generator.image(at: CMTime(seconds: min(0.5, duration / 2), preferredTimescale: 600)).image {
            thumb = thumbnail(for: UIImage(cgImage: frame))
        }
        let type = UTType(filenameExtension: url.pathExtension)
        let mime = type?.preferredMIMEType ?? "video/quicktime"
        let fileName = name ?? ("Video." + (type?.preferredFilenameExtension ?? "mov"))
        return PreparedAttachment(data: data, mime: mime.hasPrefix("video/") ? mime : "video/quicktime", name: fileName,
                                  width: width, height: height,
                                  durationMS: duration.isFinite ? Int((duration * 1000).rounded()) : nil,
                                  thumb: thumb)
    }

    /// Any other file, sent as it is.
    static func file(url: URL) throws -> PreparedAttachment {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let name = url.lastPathComponent
        return PreparedAttachment(data: data, mime: MediaMath.mimeType(forFileName: name), name: name)
    }

    /// A JPEG thumbnail, longest side 320 px, under 24 KiB: lower quality first, then smaller.
    static func thumbnail(for image: UIImage) -> Data? {
        let pixelWidth = Int(image.size.width * image.scale)
        let pixelHeight = Int(image.size.height * image.scale)
        var longest = MediaMath.thumbLongestSide
        while longest >= 80 {
            let size = MediaMath.fit(width: pixelWidth, height: pixelHeight, longest: longest)
            let small = render(image, width: size.width, height: size.height)
            for quality in stride(from: 0.7, through: 0.2, by: -0.1) {
                if let data = small.jpegData(compressionQuality: quality), data.count < MediaMath.thumbMaxBytes {
                    return data
                }
            }
            longest = longest * 3 / 4
        }
        return nil
    }

    /// Draws `image` at an exact pixel size with its orientation applied.
    static func render(_ image: UIImage, width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }
}

/// Decrypted attachments, kept in memory and in Caches (excluded from backup, protected until the
/// phone is first unlocked). Downloads of the same attachment are shared.
actor AttachmentStore {
    static let shared = AttachmentStore()

    private var memory: [String: Data] = [:]
    private var memoryOrder: [String] = []
    private var memoryBytes = 0
    private let memoryLimit = 40 * 1024 * 1024
    private var inFlight: [String: Task<Data, Error>] = [:]

    private static func key(_ attachment: Attachment) -> String {
        var safe = String.UnicodeScalarView()
        safe.append(contentsOf: attachment.blobID.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        let key = String(safe)
        return key.isEmpty ? "blob" : String(key.prefix(96))
    }

    private static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Attachments", isDirectory: true)
    }

    private static var openDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Open", isDirectory: true)
    }

    /// The decrypted bytes of `attachment`, downloading them once if needed.
    func data(for attachment: Attachment, host: EngineHost) async throws -> Data {
        let key = Self.key(attachment)
        if let cached = memory[key] { return cached }
        if let task = inFlight[key] { return try await task.value }
        let task = Task<Data, Error> {
            let file = Self.directory.appendingPathComponent(key)
            if let onDisk = try? Data(contentsOf: file), onDisk.count == attachment.size || attachment.size == 0 {
                return onDisk
            }
            let data = try await host.download(attachment)
            Self.writeProtected(data, to: file)
            return data
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        let data = try await task.value
        remember(data, key: key)
        return data
    }

    /// Keeps bytes this phone just sent, so they open without a download.
    func store(_ data: Data, for attachment: Attachment) {
        let key = Self.key(attachment)
        remember(data, key: key)
        Self.writeProtected(data, to: Self.directory.appendingPathComponent(key))
    }

    /// A file URL for Quick Look, with a name and extension that match the attachment.
    func fileURL(for attachment: Attachment, host: EngineHost) async throws -> URL {
        let data = try await data(for: attachment, host: host)
        let folder = Self.openDirectory.appendingPathComponent(Self.key(attachment), isDirectory: true)
        let name = MediaMath.fileName(for: attachment.name, mime: attachment.mime,
                                      fallbackStem: attachment.isVoice ? "Voice message" : "Attachment")
        let url = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return url
    }

    private func remember(_ data: Data, key: String) {
        guard memory[key] == nil, data.count < memoryLimit / 2 else { return }
        memory[key] = data
        memoryOrder.append(key)
        memoryBytes += data.count
        while memoryBytes > memoryLimit, let oldest = memoryOrder.first {
            memoryOrder.removeFirst()
            memoryBytes -= memory[oldest]?.count ?? 0
            memory[oldest] = nil
        }
    }

    private static func writeProtected(_ data: Data, to file: URL) {
        let folder = file.deletingLastPathComponent()
        do {
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                var dir = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try dir.setResourceValues(values)
            }
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // The cache is an optimisation; the bytes stay in memory and can be downloaded again.
        }
    }
}

extension AppModel {
    /// Encrypts and uploads `prepared`, then sends it as a message.
    func sendAttachment(_ prepared: PreparedAttachment, text: String = "", to conv: String, replyTo: String? = nil) async throws {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        if let limit = serverInfo?.maxBlobBytes, limit > 0, prepared.data.count > limit {
            throw AttachmentError.tooLarge(limit: limit)
        }
        let attachment = try await host.upload(prepared.data, meta: prepared.meta)
        await AttachmentStore.shared.store(prepared.data, for: attachment)
        try await send(text: text, to: conv, replyTo: replyTo, attachments: [attachment])
    }

    /// Leaves a conversation on every one of my devices.
    func leaveConversation(_ conv: String) async throws {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        do {
            try await host.run("conv.leave", ["conv_id": conv])
        } catch let error as EngineError where error.code == "network" {
            // The engine keeps the conversation when the server cannot be reached.
            throw EngineError.host("Could not leave right now. Try again when you are connected.")
        }
    }

    /// The decrypted bytes of an attachment.
    func attachmentData(_ attachment: Attachment) async throws -> Data {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        return try await AttachmentStore.shared.data(for: attachment, host: host)
    }

    /// A local file for Quick Look.
    func attachmentFile(_ attachment: Attachment) async throws -> URL {
        guard let host else { throw EngineError.host("Miisiij is not ready yet.") }
        return try await AttachmentStore.shared.fileURL(for: attachment, host: host)
    }
}
