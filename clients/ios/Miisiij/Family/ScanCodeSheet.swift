@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// The camera QR scanner for any Miisiij code: a family code, an invitation, or a device code.
/// `onCode` gets the classified code and returns a sentence to show when the code cannot be used
/// here (the scanner keeps running), or nil when it was taken and the sheet should close.
struct ScanCodeSheet: View {
    let onCode: (ScannedCode) -> String?

    @Environment(\.dismiss) private var dismiss

    private enum Camera: Equatable {
        case checking, ready, denied, unavailable
        #if DEBUG
        /// Debug builds only (-MiisiijScanPreview YES): the camera layout with a dark stand-in for
        /// the picture, for screenshots on a simulator, which has no camera.
        case preview
        #endif
    }

    @State private var camera: Camera = .checking
    @State private var pasted = ""
    @State private var message: String?
    @State private var pasting = false
    @State private var torch = false

    private var showsCamera: Bool {
        #if DEBUG
        if camera == .preview { return true }
        #endif
        return camera == .ready
    }

    var body: some View {
        Group {
            if showsCamera, !pasting {
                cameraLayout
            } else {
                pasteLayout
            }
        }
        .task { await checkCamera() }
        .onDisappear { setTorch(false) }
    }

    // MARK: Camera

    private var cameraLayout: some View {
        ZStack {
            Group {
                #if DEBUG
                if camera == .preview {
                    Color(white: 0.08)
                } else {
                    QRScannerView { code in take(code) }
                }
                #else
                QRScannerView { code in take(code) }
                #endif
            }
            .ignoresSafeArea()
            .accessibilityLabel("Camera viewfinder")
            Viewfinder()
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack(spacing: 12) {
                HStack {
                    CallSquareButton(systemImage: "xmark", label: "Cancel") { dismiss() }
                    Spacer()
                    CallSquareButton(systemImage: torch ? "flashlight.on.fill" : "flashlight.off.fill",
                                     label: torch ? "Turn the light off" : "Turn the light on") { setTorch(!torch) }
                }
                Spacer()
                if let message {
                    messageCard(message)
                        .environment(\.colorScheme, .dark)
                }
                Text("Point at a family member's QR code")
                    .font(Theme.Font.secondary.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 40)
                    .miiSurface(.overMedia, in: Capsule(style: .continuous))
                Button {
                    pasting = true
                } label: {
                    Text("Paste a link instead")
                        .font(Theme.Font.secondary.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(minHeight: 44)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 20)
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
    }

    // MARK: Paste

    private var pasteLayout: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch camera {
                    case .checking:
                        ProgressView().frame(maxWidth: .infinity)
                    case .denied:
                        MiiCard {
                            Text("Miisiij is not allowed to use the camera, so it cannot scan the code. You can allow it in Settings, or paste the link below.")
                                .font(Theme.Font.secondary)
                                .foregroundStyle(Theme.Ink.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            }
                            .buttonStyle(.pill)
                        }
                    case .unavailable:
                        MiiCard {
                            Label("This device has no camera available right now. Paste the link below instead.",
                                  systemImage: "camera.metering.unknown")
                                .font(Theme.Font.secondary)
                                .foregroundStyle(Theme.Ink.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    default:
                        EmptyView()
                    }
                    if let message { messageCard(message) }
                    Text("Paste a link you were sent")
                        .font(Theme.Font.headline)
                        .foregroundStyle(Theme.Ink.primary)
                    TextField("Link or code", text: $pasted, axis: .vertical)
                        .font(.footnote.monospaced())
                        .lineLimit(1...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                        .miiCardBackground()
                    HStack(spacing: 12) {
                        Button {
                            if let text = UIPasteboard.general.string { pasted = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(.pill)
                        Button("Use this") { take(pasted) }
                            .buttonStyle(.primaryPill)
                            .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(20)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .miiPage()
            .navigationTitle("Scan a code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if showsCamera {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Camera") { pasting = false }
                    }
                }
            }
        }
    }

    private func messageCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(Theme.Signal.warn)
                .accessibilityHidden(true)
            Text(text)
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .miiSurface(.outlined, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func take(_ raw: String) {
        if let sentence = onCode(ScannedCode.classify(raw)) {
            message = sentence
        } else {
            dismiss()
        }
    }

    private func setTorch(_ on: Bool) {
        torch = on
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        } catch {
            torch = false
        }
    }

    private func checkCamera() async {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "MiisiijScanPreview") {
            camera = .preview
            return
        }
        #endif
        guard AVCaptureDevice.default(for: .video) != nil else {
            camera = .unavailable
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: camera = .ready
        case .notDetermined:
            // The system prompt comes straight away; there is no screen of our own before it.
            camera = await AVCaptureDevice.requestAccess(for: .video) ? .ready : .denied
        default: camera = .denied
        }
    }
}

/// The dark veil around a clear rounded square, with white corner marks.
private struct Viewfinder: View {
    var body: some View {
        GeometryReader { geometry in
            let side: CGFloat = min(248, geometry.size.width - 64)
            let rect = CGRect(x: (geometry.size.width - side) / 2, y: (geometry.size.height - side) / 2 - 30,
                              width: side, height: side)
            ZStack {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geometry.size))
                    path.addRoundedRect(in: rect, cornerSize: CGSize(width: 28, height: 28), style: .continuous)
                }
                .fill(Color(red: 0.055, green: 0.067, blue: 0.078).opacity(0.55), style: FillStyle(eoFill: true))
                Corners(rect: rect)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
    }

    private struct Corners: Shape {
        let rect: CGRect
        func path(in _: CGRect) -> Path {
            var path = Path()
            let arm: CGFloat = 46
            let r: CGFloat = 28
            let inset: CGFloat = -6
            let box = rect.insetBy(dx: inset, dy: inset)
            // Top leading
            path.move(to: CGPoint(x: box.minX, y: box.minY + arm))
            path.addArc(tangent1End: CGPoint(x: box.minX, y: box.minY), tangent2End: CGPoint(x: box.minX + r, y: box.minY), radius: r)
            path.addLine(to: CGPoint(x: box.minX + arm, y: box.minY))
            // Top trailing
            path.move(to: CGPoint(x: box.maxX - arm, y: box.minY))
            path.addArc(tangent1End: CGPoint(x: box.maxX, y: box.minY), tangent2End: CGPoint(x: box.maxX, y: box.minY + r), radius: r)
            path.addLine(to: CGPoint(x: box.maxX, y: box.minY + arm))
            // Bottom trailing
            path.move(to: CGPoint(x: box.maxX, y: box.maxY - arm))
            path.addArc(tangent1End: CGPoint(x: box.maxX, y: box.maxY), tangent2End: CGPoint(x: box.maxX - r, y: box.maxY), radius: r)
            path.addLine(to: CGPoint(x: box.maxX - arm, y: box.maxY))
            // Bottom leading
            path.move(to: CGPoint(x: box.minX + arm, y: box.maxY))
            path.addArc(tangent1End: CGPoint(x: box.minX, y: box.maxY), tangent2End: CGPoint(x: box.minX, y: box.maxY - r), radius: r)
            path.addLine(to: CGPoint(x: box.minX, y: box.maxY - arm))
            return path
        }
    }
}

// MARK: - Start a family group

/// Asks only for a name (Family by default), creates a group with just this person in it, and
/// hands back its id so the app can go straight to its code.
struct StartFamilySheet: View {
    let onCreated: (String) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Family"
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            MiiForm {
                Section {
                    TextField("Group name", text: $name)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .onSubmit { Task { await create() } }
                } footer: {
                    Text("You start the group on your own. Next you see its code: each person who scans it joins the group.")
                }
                Section {
                    Button {
                        Task { await create() }
                    } label: {
                        HStack {
                            if busy { ProgressView() }
                            Text(busy ? "Starting the group" : "Start the group")
                        }
                    }
                    .disabled(busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    FormError(message: error)
                }
            }
            .navigationTitle("Start a family group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(busy)
                }
            }
        }
    }

    private func create() async {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let id = try await model.createGroup(title: title, userIDs: [])
            onCreated(id)
        } catch {
            self.error = error.plainSentence
        }
    }
}
