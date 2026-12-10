import SwiftUI

/// A full pill button. `.primary` is the black pill with a white label (white with black in dark
/// appearance); `.secondary` is the page with an outline; `.destructive` is the outlined pill with
/// red words.
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }
    var kind: Kind = .secondary
    var fillsWidth = false

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .miiType(.button)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .foregroundStyle(foreground)
            .padding(.horizontal, fillsWidth ? 16 : 22)
            .padding(.vertical, 12)
            .frame(minHeight: fillsWidth ? 54 : 44)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .miiSurface(kind == .primary ? .selected : .outlined, in: Capsule(style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Capsule(style: .continuous))
    }

    private var foreground: Color {
        switch kind {
        case .primary: return Theme.Ink.onSolid
        case .secondary: return Theme.Ink.primary
        case .destructive: return Theme.Signal.bad
        }
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
    static var primaryPill: PillButtonStyle { PillButtonStyle(kind: .primary) }
}

/// Presses dim a little; nothing moves.
struct PressScaleStyle: ButtonStyle {
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Round outlined buttons (app screens)

/// The 44 pt round outlined button: back, search, settings. Page fill, 1 pt outline, 18 pt symbol.
struct CircleButtonLabel: View {
    let systemImage: String
    var size: CGFloat = Theme.squareSize

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(Theme.Ink.primary)
            .frame(width: size, height: size)
            .miiSurface(.outlined, in: Circle())
            .contentShape(Circle())
    }
}

struct CircleButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            CircleButtonLabel(systemImage: systemImage)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }
}

// MARK: - Call screens

/// The round labelled call buttons (voice and incoming screens).
struct RoundButtonStyle: ButtonStyle {
    enum Kind {
        /// #1C1C1E.
        case neutral
        /// A control that is on: white with a black symbol.
        case primary
        /// End and Decline: red.
        case end
        /// Accept: green.
        case accept
        /// Over video: flat black at 45 percent.
        case overVideo
    }
    var kind: Kind = .neutral
    var size: CGFloat = Theme.callControlSize

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        styled(configuration.label
            .font(.system(size: size * 0.34, weight: .semibold))
            .foregroundStyle(kind == .primary ? Color.black : Color.white)
            .frame(width: size, height: size))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Circle())
    }

    @ViewBuilder
    private func styled(_ label: some View) -> some View {
        switch kind {
        case .neutral: label.miiSurface(.callControl, in: Circle())
        case .overVideo: label.miiSurface(.overMedia, in: Circle())
        case .primary: label.background(Circle().fill(Color.white))
        case .end: label.background(Circle().fill(Theme.Call.end))
        case .accept: label.background(Circle().fill(Theme.Signal.accept))
        }
    }
}

/// A round call button with its label underneath (Speaker, Mute, Chat, End).
struct CallControlButton: View {
    let systemImage: String
    let title: String
    var accessibilityLabel: String?
    var kind: RoundButtonStyle.Kind = .neutral
    var size: CGFloat = Theme.callControlSize
    let action: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Button(action: action) {
                Image(systemName: systemImage)
            }
            .buttonStyle(RoundButtonStyle(kind: kind, size: size))
            .accessibilityLabel(accessibilityLabel ?? title)
            Text(title)
                .font(Theme.Font.controlLabel)
                .foregroundStyle(Theme.Call.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityHidden(true)
        }
        .frame(minWidth: size + 8)
    }
}

/// The 44 pt rounded square used on the call screens (and over the camera when scanning): an icon
/// on flat black at 45 percent, or red for hang up.
struct CallSquareLabel: View {
    let systemImage: String
    var width: CGFloat = Theme.squareSize
    var danger = false
    /// Over video or the camera: flat black at 45 percent. On the dark voice page: #1C1C1E.
    var overMedia = true

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(Color.white)
            .frame(width: width, height: Theme.squareSize)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.square, style: .continuous)
                .fill(danger ? Theme.Call.end : (overMedia ? Theme.Call.overMedia : Theme.Call.control)))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.square, style: .continuous))
    }
}

struct CallSquareButton: View {
    let systemImage: String
    let label: String
    var width: CGFloat = Theme.squareSize
    var danger = false
    var overMedia = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            CallSquareLabel(systemImage: systemImage, width: width, danger: danger, overMedia: overMedia)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }
}

// MARK: - Chips and badges

/// A filter chip: All, Unread, Groups. 36 high, capsule; selected is the palette's chip fill.
struct FilterPill: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .miiType(.chip)
                .foregroundStyle(selected ? Theme.Accent.chipLabel : Theme.Ink.primary)
                .padding(.horizontal, 16)
                .frame(minHeight: 36)
                .background(Capsule(style: .continuous).fill(selected ? Theme.Accent.chipFill : Theme.Page.background))
                .overlay(Capsule(style: .continuous).strokeBorder(selected ? Color.clear : Theme.Line.outline, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The unread count: a solid circle, at least 20 pt.
struct UnreadBadge: View {
    let count: Int
    @ScaledMetric(relativeTo: .caption) private var side: CGFloat = 20

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(Theme.Accent.badgeText)
            .padding(.horizontal, 6)
            .frame(minWidth: side, minHeight: side)
            .background(Capsule(style: .continuous).fill(Theme.Accent.badge))
            .accessibilityHidden(true)
    }
}

#Preview("Controls") {
    VStack(spacing: 16) {
        Button("Continue") {}.buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
        Button("Paste") {}.buttonStyle(.pill)
        HStack { CircleButton(systemImage: "magnifyingglass", label: "Search") {}
            CircleButton(systemImage: "gearshape", label: "Settings") {} }
        HStack { FilterPill(title: "All", selected: true) {}; FilterPill(title: "Unread", selected: false) {} }
    }
    .padding()
    .miiPage()
}

/// Switches turn the palette's green when on. Applied once at the root of the app.
struct MiiSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(Theme.Signal.good)
    }
}
