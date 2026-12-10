import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

// Small pieces shared by onboarding, the conversation list and settings.

// MARK: - QR codes

enum QRCode {
    /// A crisp QR code: Core Image draws one pixel per module, which is scaled up without smoothing.
    /// Black modules on white, with the standard four-module quiet zone.
    static func image(for text: String, dark: UIColor, light: UIColor, scale: CGFloat = 12) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let colored = output.applyingFilter("CIFalseColor", parameters: [
            "inputColor0": CIColor(color: dark),
            "inputColor1": CIColor(color: light),
        ])
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cg = context.createCGImage(colored, from: colored.extent) else { return nil }
        let modules = Int(colored.extent.width)
        let quiet = 4
        let side = CGFloat(modules + quiet * 2) * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        return renderer.image { ctx in
            light.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            ctx.cgContext.interpolationQuality = .none
            // Core Graphics draws images upside down relative to UIKit; flip so the code reads.
            ctx.cgContext.translateBy(x: 0, y: side)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            let inset = CGFloat(quiet) * scale
            ctx.cgContext.draw(cg, in: CGRect(x: inset, y: inset, width: CGFloat(modules) * scale,
                                              height: CGFloat(modules) * scale))
        }
    }
}

/// Shows `text` as a QR code: black modules on a pure white plate in both appearances, so every
/// camera reads it.
struct QRCodeView: View {
    let text: String
    var accessibilityText = "QR code"
    var maxSide: CGFloat = 280

    var body: some View {
        Group {
            if let image = QRCode.image(for: text, dark: .black, light: .white) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Text("The code could not be drawn. Use the text below instead.")
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Color.black.opacity(0.7))
                    .padding()
            }
        }
        .frame(maxWidth: maxSide)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityAddTraits(.isImage)
    }
}

/// Copies text to the clipboard and says so for a moment.
struct CopyButton: View {
    let text: String
    var title = "Copy"
    var fillsWidth = false
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
            UIAccessibility.post(notification: .announcement, argument: "Copied.")
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        } label: {
            Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(PillButtonStyle(kind: .secondary, fillsWidth: fillsWidth))
    }
}

// MARK: - Errors

/// A red sentence under a form, when something went wrong.
struct FormError: View {
    let message: String?

    var body: some View {
        if let message {
            Text(message)
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Signal.bad)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text("Problem: \(message)"))
        }
    }
}

extension Error {
    /// The sentence to show a person for any error the app can meet.
    var plainSentence: String {
        (self as? EngineError)?.sentence ?? localizedDescription
    }
}

/// A row with an icon, a title and an optional one-line subtitle, for settings lists.
struct SettingsRowLabel: View {
    let title: String
    var subtitle: String?
    let systemImage: String
    var tint: Color = Theme.Ink.primary

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.Ink.primary.opacity(0.09)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Ink.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// A paragraph of explanation under a list section or a form.
struct Explainer: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Theme.Font.secondary)
            .foregroundStyle(Theme.Ink.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The device name sent with registration, linking and recovery.
enum ThisDevice {
    @MainActor static var name: String {
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
    }
}

/// Where a person is in a short series of steps: one bar per step, the done ones solid.
struct StepProgress: View {
    let step: Int
    let of: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(1...max(1, of), id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(index <= step ? Theme.Fill.selected : Theme.Line.separator)
                    .frame(height: 4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step) of \(of)")
    }
}
