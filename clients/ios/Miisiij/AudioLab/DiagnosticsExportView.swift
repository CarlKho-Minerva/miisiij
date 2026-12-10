import SwiftUI

/// A diagnostics document ready to preview and share.
struct ExportPreview: Identifiable {
    let id = UUID()
    let json: String
    let fileURL: URL?
    let error: String?

    /// Encodes the (already sanitised) report and writes it to a temporary file for the share sheet.
    static func make(_ report: DiagnosticsReport) -> ExportPreview {
        do {
            let data = try report.jsonData()
            let stamp = report.generatedAt.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
                .dateSeparator(.omitted).timeSeparator(.omitted))
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("miisiij-audio-diagnostics-\(stamp).json")
            try data.write(to: url, options: .atomic)
            return ExportPreview(json: String(decoding: data, as: UTF8.self), fileURL: url, error: nil)
        } catch {
            return ExportPreview(json: "", fileURL: nil,
                                 error: "The export could not be prepared: \(error.localizedDescription).")
        }
    }
}

/// Shows the full document before anything is shared.
struct DiagnosticsExportView: View {
    let preview: ExportPreview
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let error = preview.error {
                        Text(error).font(Theme.Font.secondary).foregroundStyle(Theme.Signal.bad)
                    } else {
                        Text("This is the whole document. Nothing is sent until you choose Share.")
                            .font(Theme.Font.secondary)
                            .foregroundStyle(Theme.Ink.secondary)
                        Text(preview.json)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.Ink.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(20)
            }
            .miiPage()
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if let url = preview.fileURL {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: url) { Text("Share") }
                    }
                }
            }
        }
    }
}
