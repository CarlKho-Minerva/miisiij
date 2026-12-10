import SwiftUI

/// "I run my own server": the server's address, then its `server.info`. An open door starts a new
/// family there; a shut one needs an invitation; no answer can be tried again.
struct OwnServerOnboardingView: View {
    let startFamily: (String) -> Void
    let useInvitation: () -> Void

    @Environment(AppModel.self) private var model

    @State private var address = ""
    @State private var busy = false
    @State private var error: String?
    @State private var outcome: OwnServerCheck?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(Theme.Ink.primary)
                        .frame(width: 56, height: 56)
                        .miiSurface(.outlined, in: Circle())
                        .accessibilityHidden(true)
                    Spacer()
                }
                Text("Your own server")
                    .miiType(.screenTitle)
                    .foregroundStyle(Theme.Ink.primary)
                Explainer("Type the address of the Miisiij server you run. If it takes new families, you can start yours there.")
                TextField("Server address", text: $address)
                    .font(Theme.Font.body)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .onSubmit { Task { await check() } }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 54)
                    .miiCardBackground()
                    .disabled(busy)
                    .onChange(of: address) { outcome = nil; error = nil }
                Button {
                    Task { await check() }
                } label: {
                    HStack(spacing: 8) {
                        if busy { ProgressView().tint(Theme.Ink.onSolid) }
                        Text(busy ? "Please wait" : (outcome == .unreachable ? "Try again" : "Continue"))
                    }
                }
                .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                .disabled(busy || address.trimmingCharacters(in: .whitespaces).isEmpty)
                FormError(message: error)
                if let sentence = outcome?.sentence {
                    Text(sentence)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if outcome == .needsInvitation {
                    Button("Paste an invitation link") { useInvitation() }
                        .buttonStyle(PillButtonStyle(kind: .secondary, fillsWidth: true))
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .miiPage()
        .navigationTitle("Your own server")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func check() async {
        guard !busy else { return }
        error = nil
        outcome = nil
        let server: String
        switch ServerAddress.normalize(address, allowInsecure: ServerAddress.allowsInsecure) {
        case .failure(let failure): error = failure.sentence; return
        case .success(let value): server = value
        }
        guard let host = model.host else { error = "Miisiij is still starting. Try again in a moment."; return }
        busy = true
        let answer: Result<ServerInfo, Error>
        do {
            answer = .success(try await host.call("server.info", ["server": server], as: ServerInfo.self))
        } catch {
            answer = .failure(error)
        }
        busy = false
        let next = OwnServerCheck.from(answer)
        if next == .open {
            startFamily(server)
        } else {
            outcome = next
        }
    }
}
