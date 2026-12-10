import SwiftUI

/// Four dots, lit from the left. All four lit is excellent, none lit and pulsing is reconnecting.
/// Nothing else in the app uses signal bars.
struct ConnectionDots: View {
    let health: ConnectionHealth
    var dotSize: CGFloat = 7
    var spacing: CGFloat = 4

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(0..<4, id: \.self) { index in
                Circle()
                    .fill(index < health.litDots ? litColor : Theme.Line.separator)
                    .frame(width: dotSize, height: dotSize)
            }
        }
        .opacity(health == .reconnecting && pulse ? 0.35 : 1)
        .onAppear { startPulseIfNeeded() }
        .onChange(of: health) { startPulseIfNeeded() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(health.accessibilityLabel))
    }

    private var litColor: Color {
        switch health {
        case .excellent, .good: return Theme.Signal.good
        case .weak: return Theme.Signal.warn
        case .poor: return Theme.Signal.bad
        case .reconnecting: return Theme.Line.separator
        }
    }

    private func startPulseIfNeeded() {
        guard health == .reconnecting else {
            pulse = false
            return
        }
        if reduceMotion {
            // Reduce Motion: hold a steady dimmed state instead of pulsing.
            pulse = true
            return
        }
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}

#Preview("Connection dots") {
    VStack(alignment: .leading, spacing: 12) {
        ForEach(ConnectionHealth.allCases.reversed(), id: \.self) { health in
            HStack {
                ConnectionDots(health: health)
                Text(health.accessibilityLabel).font(Theme.Font.secondary)
            }
        }
    }
    .padding()
    .miiPage()
}
