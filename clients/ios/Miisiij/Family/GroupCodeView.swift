import SwiftUI

/// A group's family code: a large QR code that people scan to join, with how many people it is
/// good for, when it stops working, and the share sheet.
struct GroupCodeView: View {
    let conversationID: String
    /// Right after the group was started: a Done button goes on to the group's chat underneath.
    var showsDone = false

    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @State private var code: GroupCode?
    @State private var busy = false
    @State private var error: String?

    private var conversation: ConversationView? { model.conversation(conversationID) }
    private var title: String { conversation?.title ?? "" }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                if let code {
                    showing(code)
                } else if busy {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Making the code.")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 300)
                    .accessibilityElement(children: .combine)
                } else if let error {
                    VStack(alignment: .leading, spacing: 14) {
                        FormError(message: error)
                        Button("Try again") { Task { await load(fresh: true) } }
                            .buttonStyle(.primaryPill)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .miiPage()
        .navigationTitle(FamilyWording.isFamily(title) ? "Family code" : "Group code")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { router.openConversation(conversationID) }
                }
            }
        }
        .task { if code == nil { await load(fresh: false) } }
    }

    private func showing(_ code: GroupCode) -> some View {
        let phrase = FamilyWording.groupPhrase(title)
        return VStack(alignment: .leading, spacing: 16) {
            Text(FamilyWording.codeTitle(title))
                .miiType(.screenTitle)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            // The code always sits on white, in either appearance, so every camera reads it.
            QRCodeView(text: code.url, accessibilityText: "QR code to join \(phrase)", maxSide: 300)
                .padding(18)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Color.white))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Theme.Line.separator, lineWidth: 1))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            Text(FamilyWording.codeValidity(groupTitle: title, uses: code.uses, expires: code.expires))
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text("They point their iPhone camera at it and tap the link. Your phone lets them in when it is online, and they see the messages sent after they join.")
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 10) {
                if let url = URL(string: code.url) {
                    ShareLink(item: url, message: Text(FamilyWording.isFamily(title)
                                                       ? "Join our family on Miisiij."
                                                       : "Join \(title) on Miisiij.")) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
                }
                CopyButton(text: code.url, title: "Copy link", fillsWidth: true)
            }
            .padding(.top, 4)
            Label("Show this code only to people you want in \(phrase).", systemImage: "lock.fill")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func load(fresh: Bool) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            code = try await model.groupCode(for: conversationID, fresh: fresh)
            #if DEBUG
            // Debug builds only: -MiisiijWriteFamilyCode YES writes the code's link to
            // Documents/family-code.txt, so a second simulator can open it.
            if UserDefaults.standard.bool(forKey: "MiisiijWriteFamilyCode"), let url = code?.url {
                let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("family-code.txt")
                try? url.write(to: file, atomically: true, encoding: .utf8)
            }
            #endif
        } catch {
            self.error = error.plainSentence
        }
    }
}
