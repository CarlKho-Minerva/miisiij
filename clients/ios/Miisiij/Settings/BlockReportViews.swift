import MessageUI
import SwiftUI
import UIKit

/// Someone the person may block, unblock or report, and what they chose to do.
struct SafetyRequest: Identifiable, Equatable {
    enum Kind: Equatable { case block, unblock, report, reportAndBlock }

    var userID: String
    var username: String
    var name: String
    var kind: Kind

    var id: String { userID + "-\(kind)" }
}

/// The Block, Unblock, Report and Report-and-block menu items for one person.
struct SafetyMenuItems: View {
    let userID: String
    let username: String
    let name: String
    let isBlocked: Bool
    let request: (SafetyRequest) -> Void

    var body: some View {
        Button { request(.init(userID: userID, username: username, name: name, kind: .report)) } label: {
            Label(BlockRules.reportTitle(name), systemImage: "exclamationmark.bubble")
        }
        if isBlocked {
            Button { request(.init(userID: userID, username: username, name: name, kind: .unblock)) } label: {
                Label(BlockRules.unblockTitle(name), systemImage: "hand.raised.slash")
            }
        } else {
            Button(role: .destructive) { request(.init(userID: userID, username: username, name: name, kind: .block)) } label: {
                Label(BlockRules.blockTitle(name), systemImage: "hand.raised")
            }
            Button(role: .destructive) { request(.init(userID: userID, username: username, name: name, kind: .reportAndBlock)) } label: {
                Label(BlockRules.reportAndBlockTitle(name), systemImage: "exclamationmark.bubble.fill")
            }
        }
    }
}

extension View {
    /// Confirms and carries out a block, unblock or report. `afterBlock` runs once someone is blocked.
    func safetyActions(_ request: Binding<SafetyRequest?>, afterBlock: @escaping () -> Void = {}) -> some View {
        modifier(SafetyActionsModifier(request: request, afterBlock: afterBlock))
    }
}

private struct SafetyActionsModifier: ViewModifier {
    @Binding var request: SafetyRequest?
    let afterBlock: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var mail: ReportMail?
    @State private var noMail: ReportMail?
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            // An alert, not a confirmation dialog: on iPad a dialog becomes a popover with no Cancel
            // button, and these choices must always offer one.
            .alert(title, isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
                   presenting: request) { request in
                switch request.kind {
                case .block:
                    Button(BlockRules.blockTitle(request.name), role: .destructive) { perform(request) }
                case .unblock:
                    Button(BlockRules.unblockTitle(request.name)) { perform(request) }
                case .report:
                    Button("Write the report") { perform(request) }
                case .reportAndBlock:
                    Button(BlockRules.reportAndBlockTitle(request.name), role: .destructive) { perform(request) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                switch request.kind {
                case .block: Text(BlockRules.blockConfirmation(request.name))
                case .unblock: Text("\(request.name) can send you messages and call you again.")
                case .report: Text(ReportMail.explanation(name: request.name))
                case .reportAndBlock:
                    Text(BlockRules.blockConfirmation(request.name) + " " + ReportMail.explanation(name: request.name))
                }
            }
            .sheet(item: $mail) { mail in
                MailComposer(mail: mail).ignoresSafeArea()
            }
            .alert("Send the report by email", isPresented: Binding(get: { noMail != nil }, set: { if !$0 { noMail = nil } }),
                   presenting: noMail) { mail in
                Button("Copy the address") { UIPasteboard.general.string = mail.recipient }
                Button("OK", role: .cancel) {}
            } message: { mail in
                Text("This iPhone has no email app set up. Send your report to \(mail.recipient) with the subject \"\(mail.subject)\", and include the username \(mail.username).")
            }
            .alert("That did not work", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
    }

    private var title: String {
        guard let request else { return "" }
        switch request.kind {
        case .block: return BlockRules.blockTitle(request.name) + "?"
        case .unblock: return BlockRules.unblockTitle(request.name) + "?"
        case .report: return BlockRules.reportTitle(request.name)
        case .reportAndBlock: return BlockRules.reportAndBlockTitle(request.name) + "?"
        }
    }

    private func perform(_ request: SafetyRequest) {
        Task {
            if request.kind == .block || request.kind == .reportAndBlock || request.kind == .unblock {
                do {
                    try await model.setBlocked(request.userID, request.kind != .unblock)
                } catch {
                    self.error = error.plainSentence
                    return
                }
            }
            if request.kind == .report || request.kind == .reportAndBlock {
                openMail(ReportMail(username: request.username, userID: request.userID))
            }
            if request.kind == .block || request.kind == .reportAndBlock { afterBlock() }
        }
    }

    private func openMail(_ report: ReportMail) {
        if MFMailComposeViewController.canSendMail() {
            mail = report
        } else if let url = report.mailtoURL {
            // Another mail app may take mailto: links; if none does, say where to write instead.
            openURL(url) { accepted in if !accepted { noMail = report } }
        } else {
            noMail = report
        }
    }
}

extension ReportMail: Identifiable {
    var id: String { userID }
}

/// The system mail composer with the report filled in.
private struct MailComposer: UIViewControllerRepresentable {
    let mail: ReportMail
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: { dismiss() }) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let composer = MFMailComposeViewController()
        composer.mailComposeDelegate = context.coordinator
        composer.setToRecipients([mail.recipient])
        composer.setSubject(mail.subject)
        composer.setMessageBody(mail.body, isHTML: false)
        return composer
    }

    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let dismiss: () -> Void
        init(dismiss: @escaping () -> Void) { self.dismiss = dismiss }

        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult,
                                   error: Error?) {
            MainActor.assumeIsolated { dismiss() }
        }
    }
}

// MARK: - Blocked people

struct BlockedPeopleView: View {
    @Environment(AppModel.self) private var model
    @State private var request: SafetyRequest?

    var body: some View {
        let blocked = BlockRules.blockedPeople(model.contacts)
        MiiList {
            Section {
                if blocked.isEmpty {
                    Text("You have not blocked anyone.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                }
                ForEach(blocked) { contact in
                    HStack(spacing: 12) {
                        Avatar(seed: contact.userID, name: contact.name, size: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(contact.name)
                                .font(Theme.Font.body)
                                .foregroundStyle(Theme.Ink.primary)
                            Text(contact.username)
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.Ink.secondary)
                        }
                        Spacer()
                        Button("Unblock") {
                            request = SafetyRequest(userID: contact.userID, username: contact.username,
                                                    name: contact.name, kind: .unblock)
                        }
                        .buttonStyle(.pill)
                    }
                    .accessibilityElement(children: .combine)
                }
            } footer: {
                Text("Blocked people cannot send you messages or call you. They are not told. In a group you share, you still see what they write there.")
            }
            .listRowBackground(Theme.Fill.card)
        }
        .navigationTitle("Blocked people")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refreshContacts() }
        .safetyActions($request)
    }
}
