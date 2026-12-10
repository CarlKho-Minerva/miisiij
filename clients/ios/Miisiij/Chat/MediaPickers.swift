import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What the camera returned.
enum CameraResult {
    case photo(UIImage)
    case video(URL)
}

/// The system camera for a photo or a video. Only offered when the camera is available.
struct CameraPicker: UIViewControllerRepresentable {
    let onFinish: (CameraResult?) -> Void

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeHigh
        picker.videoMaximumDuration = 10 * 60
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (CameraResult?) -> Void

        init(onFinish: @escaping (CameraResult?) -> Void) { self.onFinish = onFinish }

        nonisolated func imagePickerController(_ picker: UIImagePickerController,
                                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = info[.originalImage] as? UIImage
            let url = info[.mediaURL] as? URL
            // Copy the movie out of the picker's temporary folder before the picker cleans it up.
            var copied: URL?
            if let url {
                let target = FileManager.default.temporaryDirectory.appendingPathComponent("camera-\(UUID().uuidString).\(url.pathExtension)")
                if (try? FileManager.default.copyItem(at: url, to: target)) != nil { copied = target }
            }
            let sendableImage = UncheckedImage(image: image)
            MainActor.assumeIsolated {
                if let copied { onFinish(.video(copied)) }
                else if let image = sendableImage.image { onFinish(.photo(image)) }
                else { onFinish(nil) }
            }
        }

        nonisolated func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            MainActor.assumeIsolated { onFinish(nil) }
        }
    }

    private struct UncheckedImage: @unchecked Sendable { let image: UIImage? }
}

/// A movie from the photo library, copied to a temporary file the app owns.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("picked-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: target)
            return PickedMovie(url: target)
        }
    }
}
