@preconcurrency import AVFoundation
import SwiftUI
import UIKit

struct LinkedDevicesView: View {
    @Environment(AppModel.self) private var model

    @State private var devices: [DeviceInfo] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var linking = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var revoking: DeviceInfo?
    @State private var busy = false

    var body: some View {
        MiiList {
            Section {
                if !loaded, error == nil {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Asking the server for your devices.")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                }
                ForEach(devices) { device in
                    deviceRow(device)
                        .swipeActions(edge: .trailing) {
                            if !device.current {
                                Button("Remove", role: .destructive) { revoking = device }
                            } else {
                                Button("Rename") { startRename() }.tint(Theme.Ink.secondary)
                            }
                        }
                        .contextMenu {
                            if device.current {
                                Button { startRename() } label: { Label("Rename this iPhone", systemImage: "pencil") }
                            } else {
                                Button(role: .destructive) { revoking = device } label: {
                                    Label("Remove \(device.name)", systemImage: "iphone.slash")
                                }
                            }
                        }
                }
                FormError(message: error)
            } header: {
                Text("Your devices")
            } footer: {
                Text("Every device here can read your messages. Remove any you do not recognise.")
            }
            .listRowBackground(Theme.Fill.card)

            Section {
                Button {
                    linking = true
                } label: {
                    SettingsRowLabel(title: "Link a new device",
                                     subtitle: "Scan the code the new device shows, or paste it.",
                                     systemImage: "qrcode.viewfinder", tint: Theme.Ink.primary)
                }
                .disabled(busy)
            }
            .listRowBackground(Theme.Fill.card)
        }
        .navigationTitle("Linked devices")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .sheet(isPresented: $linking) {
            LinkNewDeviceSheet { await load() }
        }
        .alert("Rename this iPhone", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { Task { await rename() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your other devices show this name.")
        }
        .confirmationDialog("Remove \(revoking?.name ?? "this device")?",
                            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            titleVisibility: .visible, presenting: revoking) { device in
            Button("Remove \(device.name)", role: .destructive) { Task { await revoke(device) } }
            Button("Cancel", role: .cancel) {}
        } message: { device in
            Text("\(device.name) will be signed out and erased the next time it connects. Its messages stay on your other devices.")
        }
    }

    private func deviceRow(_ device: DeviceInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: device.current ? "iphone" : "laptopcomputer.and.iphone")
                .foregroundStyle(Theme.Ink.primary)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name.isEmpty ? "Unnamed device" : device.name)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Ink.primary)
                Text(subtitle(device))
                    .font(Theme.Font.caption)
                    .foregroundStyle(device.current ? Theme.Signal.good : Theme.Ink.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func subtitle(_ device: DeviceInfo) -> String {
        var parts: [String] = []
        if device.current { parts.append("This iPhone") }
        if let created = device.createdAt, created > 0 {
            // The server reports seconds or milliseconds depending on its version.
            let seconds = created > 100_000_000_000 ? Double(created) / 1000 : Double(created)
            let date = Date(timeIntervalSince1970: seconds)
            parts.append("Added " + date.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.isEmpty ? "Linked device" : parts.joined(separator: ". ")
    }

    private func load() async {
        guard let host = model.host else { return }
        do {
            let list = try await host.call("devices.list", as: [DeviceInfo].self)
            devices = list.sorted { lhs, rhs in
                if lhs.current != rhs.current { return lhs.current }
                return (lhs.createdAt ?? 0) < (rhs.createdAt ?? 0)
            }
            error = nil
        } catch {
            self.error = error.plainSentence
        }
        loaded = true
    }

    private func startRename() {
        newName = model.account?.deviceName ?? devices.first(where: \.current)?.name ?? ""
        renaming = true
    }

    private func rename() async {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try await model.renameDevice(name)
            await load()
        } catch {
            self.error = error.plainSentence
        }
    }

    private func revoke(_ device: DeviceInfo) async {
        guard let host = model.host else { return }
        busy = true
        defer { busy = false }
        do {
            try await host.run("devices.revoke", ["device_id": device.deviceID])
            await load()
        } catch {
            self.error = error.plainSentence
        }
    }
}

// MARK: - Link a new device

struct LinkNewDeviceSheet: View {
    /// A code already scanned elsewhere (the conversations screen): confirmation is asked at once.
    var initialPayload: String? = nil
    let onLinked: () async -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum Camera: Equatable {
        case checking, ready, denied, unavailable
    }

    @State private var camera: Camera = .checking
    @State private var pasted = ""
    @State private var payload: String?
    @State private var busy = false
    @State private var linked = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.shield")
                            .foregroundStyle(Theme.Signal.warn)
                            .accessibilityHidden(true)
                        Text("Only scan a code shown on your own device. Anyone whose code you approve can read your messages.")
                            .font(Theme.Font.body)
                            .foregroundStyle(Theme.Ink.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .miiCardBackground()

                    if linked {
                        Label("The new device is linked. It receives your conversations over the next few seconds.",
                              systemImage: "checkmark.circle")
                            .font(Theme.Font.body)
                            .foregroundStyle(Theme.Signal.good)
                        Button("Done") { dismiss() }
                            .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                    } else if busy {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Linking the new device.")
                                .font(Theme.Font.secondary)
                                .foregroundStyle(Theme.Ink.secondary)
                        }
                    } else {
                        scanner
                        Text("Or paste the code")
                            .font(Theme.Font.bodyEmphasis)
                            .foregroundStyle(Theme.Ink.primary)
                        TextField("The code from the new device", text: $pasted, axis: .vertical)
                            .font(.footnote.monospaced())
                            .lineLimit(2...5)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(12)
                            .miiCardBackground()
                        HStack(spacing: 12) {
                            Button {
                                if let text = UIPasteboard.general.string { pasted = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                            }
                            .buttonStyle(.pill)
                            Button("Use this code") { payload = pasted.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .buttonStyle(.primaryPill)
                                .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    FormError(message: error)
                }
                .padding(20)
            }
            .miiPage()
            .navigationTitle("Link a new device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(linked ? "Close" : "Cancel") { dismiss() }
                        .disabled(busy)
                }
            }
            .task {
                if let initialPayload, payload == nil, !linked { payload = initialPayload }
                await checkCamera()
            }
            .confirmationDialog("Link this device to your account?",
                                isPresented: Binding(get: { payload != nil }, set: { if !$0 { payload = nil } }),
                                titleVisibility: .visible) {
                Button("Link it") {
                    let code = payload
                    payload = nil
                    if let code { Task { await approve(code) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only link a device that is yours and in your hands right now. It will be able to read your messages.")
            }
        }
    }

    @ViewBuilder
    private var scanner: some View {
        switch camera {
        case .checking:
            ProgressView()
        case .ready:
            QRScannerView { code in
                if payload == nil, !busy { payload = code }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .accessibilityLabel("Camera viewfinder for the new device's code")
            Text("Point the camera at the code on the new device.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
        case .denied:
            VStack(alignment: .leading, spacing: 10) {
                Text("Miisiij is not allowed to use the camera, so it cannot scan the code. You can allow it in Settings, or paste the code below.")
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(.pill)
            }
        case .unavailable:
            Text("This iPhone has no camera available right now. Paste the code below instead.")
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func checkCamera() async {
        guard AVCaptureDevice.default(for: .video) != nil else {
            camera = .unavailable
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: camera = .ready
        case .notDetermined:
            camera = await AVCaptureDevice.requestAccess(for: .video) ? .ready : .denied
        default: camera = .denied
        }
    }

    private func approve(_ code: String) async {
        guard let host = model.host else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            _ = try await host.call("link.approve", ["payload": code], as: LinkApproved.self)
        } catch {
            self.error = error.plainSentence
            return
        }
        // The engine adds the new device to every conversation and sends it history over the next
        // few seconds.
        for _ in 0..<3 {
            _ = try? await host.call("sync.run", as: SyncRun.self)
            try? await Task.sleep(for: .seconds(2))
        }
        linked = true
        await onLinked()
    }
}

// MARK: - Camera QR scanner

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let controller = QRScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: QRScannerController, context: Context) {
        controller.onCode = onCode
    }
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private let sessionQueue = DispatchQueue(label: "com.themildlyusefulcompany.miisiij.qr-scanner")
    private var lastCode: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.beginConfiguration()
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
        }
        session.commitConfiguration()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let session = self.session
        sessionQueue.async { if !session.isRunning { session.startRunning() } }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let session = self.session
        sessionQueue.async { if session.isRunning { session.stopRunning() } }
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                                    from connection: AVCaptureConnection) {
        let code = metadataObjects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }.first
        MainActor.assumeIsolated {
            guard let code, code != lastCode else { return }
            lastCode = code
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(code)
        }
    }
}
