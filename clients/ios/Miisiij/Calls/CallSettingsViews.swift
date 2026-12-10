import SwiftUI
import UIKit

/// Settings, Audio and video: which setup calls use, and the Audio Lab.
struct AudioVideoSettingsView: View {
    @Environment(AppRouter.self) private var router
    @Environment(AudioRouteManager.self) private var audio
    @State private var profile = CallAudioPreference.profile

    var body: some View {
        MiiList {
            Section {
                ForEach(AudioProfile.all) { item in
                    Button {
                        profile = item.id
                        CallAudioPreference.profile = item.id
                        audio.setCallProfile(item.id)
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: profile == item.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(profile == item.id ? Theme.Ink.primary : Theme.Fill.cardRim)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(Theme.Font.body).foregroundStyle(Theme.Ink.primary)
                                Text(item.summary).font(Theme.Font.caption).foregroundStyle(Theme.Ink.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .accessibilityAddTraits(profile == item.id ? .isSelected : [])
                }
            } header: {
                Text("Sound during calls")
            } footer: {
                Text("Automatic picks the best setup for what is connected when the call starts, and again when you plug in or connect something. The call screen always shows where the sound really goes.")
            }
            Section {
                Button {
                    router.open(.audioLab)
                } label: {
                    Label("Audio Lab", systemImage: "waveform")
                }
            } footer: {
                Text("Test your microphone and headphones, and see exactly where the sound goes. The lab is paused during a call.")
            }
        }
        .navigationTitle("Audio and video")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .miiPage()
    }
}

/// Settings, Diagnostics: recent calls with a one-line verdict.
struct DiagnosticsListView: View {
    @Environment(CallManager.self) private var calls
    @Environment(AppRouter.self) private var router
    @State private var confirmDelete = false

    var body: some View {
        let records = calls.diagnostics.records
        MiiList {
            Section {
                if records.isEmpty {
                    Text("No calls yet. After a call, its technical record appears here.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                } else {
                    ForEach(records) { record in
                        Button {
                            router.open(.callReport(record.id))
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(record.verdict.isEmpty ? CallDiagnosticsRecord.verdict(for: record) : record.verdict)
                                    .font(Theme.Font.body)
                                    .foregroundStyle(Theme.Ink.primary)
                                Text(subtitle(record))
                                    .font(Theme.Font.caption)
                                    .foregroundStyle(Theme.Ink.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets { calls.diagnostics.delete(records[index].id) }
                    }
                }
            } footer: {
                Text("These records stay on this iPhone. They hold timings, connection figures, which kind of audio device was used and what went wrong. They never hold messages, names, audio or video. A record leaves this iPhone only if you share it or send it to your server yourself.")
            }
            if !records.isEmpty {
                Section {
                    Button("Delete all call records", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .miiPage()
        .confirmationDialog("Delete all call records from this iPhone?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) { calls.diagnostics.deleteAll() }
        }
    }

    private func subtitle(_ record: CallDiagnosticsRecord) -> String {
        let when = record.startedAt.formatted(date: .abbreviated, time: .shortened)
        let kind = (record.video ? "Video" : "Audio") + (record.group ? " group" : "") + " call"
        let direction = record.direction == "incoming" ? "incoming" : "outgoing"
        let length = record.endedAt.map { CallDuration.clock(seconds: Int($0.timeIntervalSince(record.startedAt))) }
        return [when, "\(kind), \(direction)", length].compactMap { $0 }.joined(separator: " · ")
    }
}

/// One call's record: the exact JSON, the share sheet, and "Send this report to the server".
struct CallReportView: View {
    let recordID: UUID
    @Environment(CallManager.self) private var calls
    @Environment(AppModel.self) private var model
    @State private var sending = false
    @State private var sendResult: String?

    var body: some View {
        ScrollView {
            if let record = calls.diagnostics.record(recordID), let data = try? record.jsonData() {
                let json = String(decoding: data, as: UTF8.self)
                VStack(alignment: .leading, spacing: 16) {
                    MiiCard {
                        Text(record.verdict.isEmpty ? CallDiagnosticsRecord.verdict(for: record) : record.verdict)
                            .font(Theme.Font.bodyEmphasis)
                            .foregroundStyle(Theme.Ink.primary)
                        Text(CallDiagnosticsRecord.audioOrderIsValid(record.audioOrder)
                             ? "Call audio started only after iOS handed the call its audio session."
                             : "Call audio started before iOS handed over the audio session. This record shows the order.")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                    HStack(spacing: 12) {
                        ShareLink(item: DiagnosticsFile(data: data, name: "miisiij-call-\(record.id.uuidString.prefix(8)).json"),
                                  preview: SharePreview("Miisiij call record")) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.pill)
                        Button {
                            send(data)
                        } label: {
                            if sending { ProgressView() } else { Text("Send this report to the server") }
                        }
                        .buttonStyle(.primaryPill)
                        .disabled(sending || model.account == nil)
                    }
                    if let sendResult {
                        Text(sendResult)
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.primary)
                    }
                    Text("This is exactly what Share and Send contain.")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                    Text(json)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Theme.Ink.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.Fill.card))
                }
                .padding(16)
            } else {
                Text("This record is no longer on this iPhone.")
                    .font(Theme.Font.body)
                    .padding(24)
            }
        }
        .miiPage()
        .navigationTitle("Call record")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func send(_ data: Data) {
        guard let host = model.host, let server = model.account?.server else { return }
        sending = true
        sendResult = nil
        Task {
            do {
                _ = try await DiagnosticsUploader.upload(data, host: host, server: server)
                sendResult = "Sent. Your server keeps it for 14 days. Only someone with access to the server can read it."
            } catch {
                sendResult = "Not sent. \((error as? EngineError)?.sentence ?? error.localizedDescription)"
            }
            sending = false
        }
    }
}

/// A JSON file for the share sheet.
struct DiagnosticsFile: Transferable {
    let data: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName { $0.name }
    }
}
