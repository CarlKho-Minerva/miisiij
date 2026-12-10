import AVKit
import SwiftUI
import UIKit

// MARK: - Level meter

struct LevelMeterView: View {
    let reading: MeterReading
    let isLive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                let width = proxy.size.width
                let fill = LevelMath.meterFraction(db: reading.rmsDB)
                let hold = LevelMath.meterFraction(db: reading.peakHoldDB)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Theme.Fill.cardRim)
                    Capsule(style: .continuous)
                        .fill(barColor)
                        .frame(width: max(0, width * fill))
                    if hold > 0 {
                        Rectangle()
                            .fill(Theme.Ink.primary)
                            .frame(width: 2)
                            .offset(x: min(width - 2, width * hold))
                    }
                }
            }
            .frame(height: 14)
            .accessibilityElement()
            .accessibilityLabel(Text("Microphone level"))
            .accessibilityValue(Text(accessibilityValue))

            HStack {
                Text(isLive ? "Average \(format(reading.rmsDB)), peak \(format(reading.peakDB))" : "The microphone is not running.")
                    .font(Theme.Font.diagnostics)
                    .foregroundStyle(Theme.Ink.secondary)
                Spacer()
                if reading.clippedRecently {
                    Text("Too loud, the sound clipped")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Signal.bad)
                }
            }
        }
    }

    private var barColor: Color {
        if reading.clippedRecently { return Theme.Signal.bad }
        if reading.peakDB > -3 { return Theme.Signal.warn }
        return Theme.Signal.good
    }

    private var accessibilityValue: String {
        isLive ? "Average \(format(reading.rmsDB)), peak \(format(reading.peakDB))" : "Not running"
    }

    private func format(_ db: Float) -> String {
        db <= LevelMath.floorDB ? "silent" : String(format: "%.0f dB", db)
    }
}

// MARK: - System pickers

/// The system route picker for AirPlay and Bluetooth outputs.
struct RoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.activeTintColor = UIColor(Theme.Ink.primary)
        view.tintColor = UIColor(Theme.Ink.primary)
        view.prioritizesVideoDevices = false
        view.accessibilityLabel = "Choose a Bluetooth or AirPlay output"
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// iOS 26's system microphone picker (`AVInputPickerInteraction` in AVKit), attached to a button.
@available(iOS 26.0, *)
struct SystemInputPickerButton: UIViewRepresentable {
    let onPresented: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPresented: onPresented) }

    func makeUIView(context: Context) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "mic.badge.plus")
        configuration.baseForegroundColor = UIColor(Theme.Ink.primary)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = "Choose a microphone with the iOS picker"
        let interaction = AVInputPickerInteraction(audioSession: AVAudioSession.sharedInstance())
        interaction.delegate = context.coordinator
        button.addInteraction(interaction)
        context.coordinator.interaction = interaction
        button.addAction(UIAction { [weak interaction] _ in interaction?.present() }, for: .primaryActionTriggered)
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, AVInputPickerInteraction.Delegate {
        var interaction: AVInputPickerInteraction?
        let onPresented: () -> Void

        init(onPresented: @escaping () -> Void) {
            self.onPresented = onPresented
        }

        nonisolated func inputPickerInteractionDidEndDismissing(_ inputPickerInteraction: AVInputPickerInteraction) {
            MainActor.assumeIsolated { onPresented() }
        }
    }
}

// MARK: - Explanation card

struct ExplanationCard: View {
    let explanation: RouteExplanation
    let actionTitle: String?
    let action: () -> Void

    var body: some View {
        MiiCard {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                    .accessibilityHidden(true)
                Text(explanation.title)
                    .font(Theme.Font.bodyEmphasis)
                    .foregroundStyle(Theme.Ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(explanation.body)
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.pill)
                    .padding(.top, 2)
            }
        }
    }

    private var color: Color {
        switch explanation.severity {
        case .problem: return Theme.Signal.bad
        case .warning: return Theme.Signal.warn
        case .info: return Theme.Ink.secondary
        }
    }
}

// MARK: - Small helpers

struct SectionHeading: View {
    let text: String
    var body: some View {
        Text(text)
            .font(Theme.Font.bodyEmphasis)
            .foregroundStyle(Theme.Ink.primary)
            .accessibilityAddTraits(.isHeader)
    }
}

struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(Theme.Font.diagnostics)
                .foregroundStyle(Theme.Ink.primary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
