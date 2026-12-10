import SwiftUI

/// The Miisiij mark from the app icon: two "i" figures side by side (the double i in the name, read
/// as two people), each a circle over a rounded bar, the second a little shorter. Drawn flat in the
/// primary ink: black on white, white on black. Geometry from the app icon.
struct AppMark: View {
    var height: CGFloat = 72

    /// The icon's shapes, in its own 1024-point square: (frame, is a circle).
    private static let parts: [(CGRect, Bool)] = [
        (CGRect(x: 308, y: 204.8, width: 163.2, height: 163.2), true),
        (CGRect(x: 308, y: 416, width: 163.2, height: 403.2), false),
        (CGRect(x: 552.8, y: 266, width: 163.2, height: 163.2), true),
        (CGRect(x: 552.8, y: 477.2, width: 163.2, height: 342), false),
    ]
    private static let box = CGRect(x: 308, y: 204.8, width: 408, height: 614.4)

    var body: some View {
        let scale = height / Self.box.height
        ZStack(alignment: .topLeading) {
            ForEach(Self.parts.indices, id: \.self) { index in
                let (rect, _) = Self.parts[index]
                Capsule(style: .circular)
                    .fill(Theme.Ink.primary)
                    .frame(width: rect.width * scale, height: rect.height * scale)
                    .offset(x: (rect.minX - Self.box.minX) * scale, y: (rect.minY - Self.box.minY) * scale)
            }
        }
        .frame(width: Self.box.width * scale, height: height, alignment: .topLeading)
        .accessibilityHidden(true)
    }
}

#Preview { AppMark().padding().miiPage() }
