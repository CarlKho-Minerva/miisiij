import SwiftUI

/// The `miisiij` wordmark: always lowercase, set like the screen title (medium, tightly tracked),
/// scaled with Dynamic Type.
struct Wordmark: View {
    var size: CGFloat = 40
    @ScaledMetric(relativeTo: .largeTitle) private var scale: CGFloat = 1

    var body: some View {
        Text(verbatim: "miisiij")
            .font(.system(size: size * scale, weight: .medium))
            .tracking(-size * 0.03)
            .foregroundStyle(Theme.Ink.primary)
            .accessibilityLabel(Text("Miisiij"))
            .accessibilityAddTraits(.isHeader)
    }
}
