import SwiftUI

struct AboutView: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        return "Version \(short) (\(build)). Engine \(EngineHost.engineVersionString)."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 20) {
                    AppMark(height: 40)
                    Wordmark(size: 40)
                }
                .padding(.top, 8)
                .padding(.bottom, 8)
                AboutSection(title: "What Miisiij is") {
                    "Miisiij is a private messenger for a family or a small group, running on a server you or someone you trust controls. Its main promise is that calls work, and that when they do not, the app says why in plain words."
                }
                AboutSection(title: "Messages") {
                    "Messages, photos, videos, files, voice messages and reactions are end-to-end encrypted on your devices with MLS, the open standard for group encryption. The server stores and forwards them without being able to read them."
                    "Every device you link gets its own keys. You can compare safety numbers with the people you talk to, and make a recovery kit in case you lose every device."
                }
                AboutSection(title: "Calls") {
                    "Each call has its own key, made on the devices in the call. Audio and video pass through the call server still encrypted. The call screen shows End-to-end encrypted only after the encryption has been confirmed, and a call that cannot be encrypted does not connect."
                    "The Audio Lab, in Settings under Audio and video, shows exactly where your sound is going and helps fix calls with no sound, the wrong microphone, or headphones that will not connect."
                }
                AboutSection(title: "What stays on your phone") {
                    "Miisiij has no analytics and no advertising. Notifications are built on this iPhone after decryption, so nothing about your messages goes to Apple."
                    "Each call keeps a technical record on this iPhone, such as network figures and which microphone was used, never what was said, never names and never video. A record leaves the phone only when you tap Send in Diagnostics."
                    "The Audio Lab's microphone test records three seconds into memory, plays it back, and throws it away."
                }
                MiiCard {
                    Text("Contact and reports")
                        .font(Theme.Font.bodyEmphasis)
                        .foregroundStyle(Theme.Ink.primary)
                    Text("Questions, problems, or someone who is bothering you: write to \(Support.email). To report a person, open the conversation's details and choose Report. You can also block them there.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let url = URL(string: "mailto:\(Support.email)") {
                        Link(Support.email, destination: url)
                            .font(Theme.Font.secondary.weight(.semibold))
                            .underline()
                            .foregroundStyle(Theme.Ink.primary)
                            .frame(minHeight: 44)
                    }
                }
                Text(version)
                    .font(Theme.Font.caption.monospacedDigit())
                    .foregroundStyle(Theme.Ink.secondary)
                    .padding(.top, 8)
            }
            .padding(20)
        }
        .miiPage()
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AboutSection: View {
    let title: String
    let paragraphs: [String]

    init(title: String, @ParagraphBuilder paragraphs: () -> [String]) {
        self.title = title
        self.paragraphs = paragraphs()
    }

    var body: some View {
        MiiCard {
            Text(title)
                .font(Theme.Font.bodyEmphasis)
                .foregroundStyle(Theme.Ink.primary)
            ForEach(paragraphs, id: \.self) { paragraph in
                Text(paragraph)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

@resultBuilder
private enum ParagraphBuilder {
    static func buildBlock(_ components: String...) -> [String] { components }
}
