import SwiftUI
import UIKit

/// The Miisiij design tokens. Every value comes from design/tokens.md, which wins over this file.
///
/// Two looks: every app screen is flat (white page, pure black in dark appearance, black type,
/// hairlines, solid colour only where tokens.md puts it); the call screens are dark and minimal
/// whatever the appearance (`Theme.Call`).
///
/// Two palettes live behind `Theme.palette`. Nothing outside this file may branch on it.
enum Theme {

    // MARK: Palette switch

    enum Palette: String {
        /// Palette 1: green chips and composer, violet tab bar, lavender bubbles.
        case colour
        /// Palette 2: black and white.
        case mono
        /// The clay room: warm plaster, clay, linen, sage, all muted. The default.
        case clay
    }

    /// The one switch. Clay unless a Debug build is launched with `-MiisiijPalette colour|mono`
    /// (the screenshot test shoots every palette).
    static let palette: Palette = {
        #if DEBUG
        if let value = UserDefaults.standard.string(forKey: "MiisiijPalette"), let chosen = Palette(rawValue: value) {
            return chosen
        }
        #endif
        return .clay
    }()

    /// Clay's page is one token so it can be pure white instead of warm plaster; a Debug build
    /// launched with `-MiisiijPage white` shows that variant.
    private static let clayWhitePage: Bool = {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "MiisiijPage") == "white"
        #else
        return false
        #endif
    }()

    /// Picks the value for the palette in use. Private to the design layer.
    fileprivate static func pick<T>(_ colour: T, _ mono: T, _ clay: T) -> T {
        switch palette {
        case .colour: return colour
        case .mono: return mono
        case .clay: return clay
        }
    }

    /// The value palettes 1 and 2 share, or clay's.
    fileprivate static func flat<T>(_ shared: T, clay: T) -> T { pick(shared, shared, clay) }

    // MARK: Page and surfaces

    enum Page {
        /// The page: pure white or black in palettes 1 and 2; warm plaster in clay.
        static let background = clayWhitePage
            ? dynamic(light: 0xFFFFFF, dark: 0x171411)
            : flat(dynamic(light: 0xFFFFFF, dark: 0x000000), clay: dynamic(light: 0xFBF8F3, dark: 0x171411))
        /// Grouped rows, fields, quiet blocks.
        static let surface = clayWhitePage
            ? dynamic(light: 0xF4F1EC, dark: 0x221D19)
            : flat(dynamic(light: 0xF4F4F5, dark: 0x141416), clay: dynamic(light: 0xF1EBE2, dark: 0x221D19))
        /// The message field.
        static let field = clayWhitePage
            ? dynamic(light: 0xF4F1EC, dark: 0x221D19)
            : flat(dynamic(light: 0xF2F2F4, dark: 0x1C1C1E), clay: dynamic(light: 0xF1EBE2, dark: 0x221D19))
        /// The same page as a UIKit colour, for the system navigation bar.
        static var uiBackground: UIColor {
            clayWhitePage ? UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: 0x171411) : .white }
                : flat(UIColor { $0.userInterfaceStyle == .dark ? .black : .white },
                       clay: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: 0x171411) : UIColor(hex: 0xFBF8F3) })
        }
        static var uiInk: UIColor {
            flat(UIColor { $0.userInterfaceStyle == .dark ? .white : .black },
                 clay: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: 0xF5EFE7) : UIColor(hex: 0x26201C) })
        }
    }

    // MARK: Text

    enum Ink {
        static let primary = flat(dynamic(light: 0x000000, dark: 0xFFFFFF), clay: dynamic(light: 0x26201C, dark: 0xF5EFE7))
        static let secondary = flat(dynamic(light: 0x52525B, dark: 0xA1A1AA), clay: dynamic(light: 0x6B6058, dark: 0xB3A89C))
        /// Timestamps, placeholders. Clay's light value is darkened from #857A70 to pass 4.5:1 on the page.
        static let tertiary = flat(dynamic(light: 0x71717A, dark: 0x8A8A93), clay: dynamic(light: 0x766C63, dark: 0x8F857A))
        /// Text and icons on the primary solid (a dark pill in light, a light one in dark).
        static let onSolid = flat(dynamic(light: 0xFFFFFF, dark: 0x000000), clay: dynamic(light: 0xFBF8F3, dark: 0x1B1512))
        /// Text on video and on the red and green call buttons.
        static let onMedia = Color.white
    }

    // MARK: Fills

    enum Fill {
        /// The primary solid: primary buttons, selected states.
        static let selected = flat(dynamic(light: 0x000000, dark: 0xFFFFFF), clay: dynamic(light: 0x26201C, dark: 0xF5EFE7))
        static let unselected = Page.background
        static let card = Page.surface
        static let cardRim = Line.outline
        static let placeholder = Page.surface
        static let solidSurface = Page.surface
    }

    // MARK: Lines

    enum Line {
        /// List dividers and the hairline under the chat header.
        static let separator = flat(dynamic(light: 0xE5E5E7, dark: 0x27272A), clay: dynamic(light: 0xE7DFD3, dark: 0x2E2823))
        /// Outlines of chips, round buttons, the header's call capsule.
        static let outline = flat(dynamic(light: 0xD4D4D8, dark: 0x2C2C2E), clay: dynamic(light: 0xD8CEC0, dark: 0x3A322C))
    }

    // MARK: Accents (the only places colour appears)

    enum Accent {
        /// The selected filter chip.
        static let chipFill = pick(dynamic(light: 0x1E9653, dark: 0x22B55E), dynamic(light: 0x0A0A0A, dark: 0xFFFFFF),
                                   dynamic(light: 0xA85A40, dark: 0xC9785C))
        static let chipLabel = flat(dynamic(light: 0xFFFFFF, dark: 0x000000), clay: dynamic(light: 0xFFFFFF, dark: 0x1B1512))

        /// The floating tab bar.
        static let tabBar = pick(dynamic(light: 0x7A4EE0, dark: 0x7A4EE0), dynamic(light: 0x0A0A0A, dark: 0x1C1C1E),
                                 dynamic(light: 0xA85A40, dark: 0x8C4A35))
        static let tabBarOutline: Color? = pick(nil, dynamic(light: 0x0A0A0A, dark: 0x2C2C2E), nil)
        static let tabSelectedPill = pick(Color.white, Color.white, dynamic(light: 0xFBF8F3, dark: 0xF5EFE7))
        static let tabSelectedLabel = pick(Color(uiColor: UIColor(hex: 0x7A4EE0)), Color.black,
                                           dynamic(light: 0xA85A40, dark: 0x8C4A35))
        static let tabOther = pick(Color.white, Color.white.opacity(0.65), dynamic(light: 0xFBF8F3, dark: 0xF5EFE7))

        /// Message bubbles.
        static let incoming = pick(dynamic(light: 0xEBE8FD, dark: 0x241F3D), dynamic(light: 0xF2F2F4, dark: 0x1C1C1E),
                                   dynamic(light: 0xEFE6DA, dark: 0x2B241E))
        static let incomingText = Ink.primary
        static let outgoing = pick(dynamic(light: 0xFFFFFF, dark: 0x1C1C1E), dynamic(light: 0x0A0A0A, dark: 0xFFFFFF),
                                   dynamic(light: 0xFFFFFF, dark: 0x221D19))
        static let outgoingOutline: Color? = pick(dynamic(light: 0xE5E5E7, dark: 0x2C2C2E), nil,
                                                  dynamic(light: 0xE7DFD3, dark: 0x3A322C))
        static let outgoingText = pick(Ink.primary, dynamic(light: 0xFFFFFF, dark: 0x000000), Ink.primary)

        /// The unread count.
        static let badge = pick(dynamic(light: 0xDC2626, dark: 0xEF4444), dynamic(light: 0x158542, dark: 0x22B55E),
                                dynamic(light: 0xA85A40, dark: 0xC9785C))
        static let badgeText = pick(Color.white, dynamic(light: 0xFFFFFF, dark: 0x000000),
                                    dynamic(light: 0xFFFFFF, dark: 0x1B1512))

        /// The composer's round plus.
        static let plus = pick(dynamic(light: 0x1E9653, dark: 0x22B55E), dynamic(light: 0x0A0A0A, dark: 0xFFFFFF),
                               dynamic(light: 0x66775A, dark: 0x8FA07F))
        /// The composer's camera and microphone capsule, and Send.
        static let send = pick(dynamic(light: 0x1E9653, dark: 0x22B55E), dynamic(light: 0x158542, dark: 0x22B55E),
                               dynamic(light: 0x66775A, dark: 0x8FA07F))
        /// Symbols on `plus` and `send`.
        static let onAccent = flat(dynamic(light: 0xFFFFFF, dark: 0x000000), clay: dynamic(light: 0xFFFFFF, dark: 0x1B1512))
    }

    // MARK: Signals

    enum Signal {
        /// End, Decline, destructive actions.
        static let danger = flat(dynamic(light: 0xDC2626, dark: 0xEF4444), clay: dynamic(light: 0xB3392F, dark: 0xD9604F))
        /// Accept on the incoming call screen.
        static let accept = Color(uiColor: UIColor(hex: flat(UInt32(0x1E9653), clay: 0x5E7F4F)))
        /// A switch that is on, "connected", the encryption lock.
        static let good = pick(dynamic(light: 0x1E9653, dark: 0x22B55E), dynamic(light: 0x158542, dark: 0x22B55E),
                               dynamic(light: 0x66775A, dark: 0x8FA07F))
        /// Weak network, degraded.
        static let warn = dynamic(light: 0x9A5B00, dark: 0xFFB84D)
        /// Failed, identity changed, destructive text.
        static let bad = danger
    }

    // MARK: Call screens (always dark)

    enum Call {
        /// The voice call page and the voice tile.
        static let page = Color(uiColor: UIColor(hex: flat(UInt32(0x0A0A0A), clay: 0x171411)))
        /// The round buttons on the voice screen.
        static let control = Color(uiColor: UIColor(hex: flat(UInt32(0x1C1C1E), clay: 0x2B241E)))
        /// Flat black at 45 percent: controls over video. No blur.
        static let overMedia = Color.black.opacity(0.45)
        static let secondaryText = Color(uiColor: UIColor(hex: flat(UInt32(0xA1A1AA), clay: 0xB3A89C)))
        static let end = Color(uiColor: UIColor(hex: flat(UInt32(0xEF4444), clay: 0xC2473A)))
        static let selfViewOutline = Color.white.opacity(0.15)
    }

    // MARK: Avatars

    /// The twelve avatar colours, in the order newcomers receive them (neighbours look different).
    /// Every one keeps white initials at 3:1 or better.
    static let avatarColours: [UInt32] = flat(
        [0xD95F2B, 0x2F66D0, 0x1E9653, 0xD63F7A, 0xB87A14, 0x7A4EE0,
         0x167E8A, 0xC93B3B, 0x5B7A32, 0x5755B8, 0x8C5A3C, 0x8E3A59],
        // terracotta, dusty blue, sage, clay rose, ochre, mulberry, verdigris, brick, olive,
        // slate, sienna, moss
        clay: [0xB5654A, 0x6C8296, 0x7D8B6A, 0xB87A78, 0xB0823A, 0x7D5A66,
               0x5F8A85, 0x9A4F3F, 0x7A7A45, 0x6E7480, 0x8C5A3C, 0x5E7352])

    // MARK: Type

    enum Font {
        // Roles that match a system text style use it, so they follow Dynamic Type directly. The
        // sized roles from tokens.md (title, list name, chip, tab, button) go through `miiType`.
        static let largeTitle = SwiftUI.Font.largeTitle.weight(.medium)
        static let title = SwiftUI.Font.title.weight(.semibold)
        /// A name in a header, a section title: 17 pt semibold.
        static let headline = SwiftUI.Font.headline
        /// Message text and body copy: 17 pt.
        static let body = SwiftUI.Font.body
        static let bodyEmphasis = SwiftUI.Font.body.weight(.semibold)
        /// Previews, explanations: 15 pt.
        static let secondary = SwiftUI.Font.subheadline
        /// Subtitles, sender labels: 13 pt.
        static let caption = SwiftUI.Font.footnote
        static let micro = SwiftUI.Font.footnote
        static let controlLabel = SwiftUI.Font.footnote.weight(.medium)
        /// Timestamps: 12 pt medium, tabular.
        static let timestamp = SwiftUI.Font.caption.weight(.medium).monospacedDigit()
        static func wordmark(size: CGFloat) -> SwiftUI.Font {
            .system(size: size, weight: .semibold)
        }
        static let diagnostics = SwiftUI.Font.footnote.monospacedDigit()
        static let callTimer = SwiftUI.Font.subheadline.monospacedDigit()
    }

    /// The sized type roles from tokens.md. Each scales with Dynamic Type from its own size.
    enum TypeRole {
        case screenTitle, headerName, listName, chip, tabLabel, button, sender

        var size: CGFloat {
            switch self {
            case .screenTitle: return 40
            case .headerName, .listName: return 17
            case .chip: return 15
            case .tabLabel: return 14
            case .button: return 16
            case .sender: return 13
            }
        }
        var weight: SwiftUI.Font.Weight {
            switch self {
            case .screenTitle, .sender: return .medium
            case .headerName, .listName, .tabLabel, .button: return .semibold
            case .chip: return .medium
            }
        }
        var tracking: CGFloat {
            switch self {
            case .screenTitle: return -1.2
            case .headerName: return -0.3
            case .listName, .button: return -0.2
            case .chip, .tabLabel: return -0.1
            case .sender: return 0
            }
        }
        var textStyle: SwiftUI.Font.TextStyle {
            switch self {
            case .screenTitle: return .largeTitle
            case .headerName, .listName: return .headline
            case .chip: return .subheadline
            case .tabLabel: return .subheadline
            case .button: return .callout
            case .sender: return .footnote
            }
        }
    }

    // MARK: Shape

    enum Radius {
        /// Message bubbles; the sender-side bottom corner of the last bubble in a run is `bubbleTight`.
        static let bubble: CGFloat = 20
        static let bubbleJoined: CGFloat = 20
        static let bubbleTight: CGFloat = 6
        /// Grouped blocks and cards.
        static let card: CGFloat = 16
        /// The rounded squares on the call screens.
        static let square: CGFloat = 14
        /// The floating call tile.
        static let tile: CGFloat = 20
        /// The message field.
        static let field: CGFloat = 22
    }

    /// 1 px hairline: 0.5 pt on a 2x screen, a third of a point on 3x.
    @MainActor static var hairlineWidth: CGFloat {
        1 / max(UITraitCollection.current.displayScale, 1)
    }

    /// The round labelled buttons on the voice call screen.
    static let callControlSize: CGFloat = 64
    /// Round outlined buttons, the composer's plus, the call squares.
    static let squareSize: CGFloat = 44

    // MARK: Motion

    /// Plain and quick, nothing bounces. Every animated change goes through `Motion.animation`,
    /// which returns nil under Reduce Motion.
    enum Motion {
        /// Call screen to floating tile and back.
        static let callMorph = Animation.spring(response: 0.34, dampingFraction: 0.86)
        /// The tile settling into a corner.
        static let tileSnap = Animation.spring(response: 0.34, dampingFraction: 0.86)
        /// The tab pill, the status pill opening, chips.
        static let statusPill = Animation.spring(response: 0.28, dampingFraction: 0.88)
        /// A new message arriving.
        static let bubble = Animation.spring(response: 0.26, dampingFraction: 0.90)
        /// The composer's microphone turning into Send.
        static let composer = Animation.spring(response: 0.26, dampingFraction: 0.90)

        static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : animation
        }
    }

    static func spring(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : Motion.statusPill
    }

    // MARK: Colour helpers

    /// A colour that follows the appearance, each side with its own opacity.
    static func dynamic(light: UInt32, _ lightAlpha: CGFloat = 1, dark: UInt32, _ darkAlpha: CGFloat = 1) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(hex: dark, alpha: darkAlpha)
                : UIColor(hex: light, alpha: lightAlpha)
        })
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        let red = CGFloat((hex >> 16) & 0xFF) / 255
        let green = CGFloat((hex >> 8) & 0xFF) / 255
        let blue = CGFloat(hex & 0xFF) / 255
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }
}

// MARK: Type modifier

/// Applies one of the sized type roles: its size scaled with Dynamic Type, its weight and tracking.
private struct MiiTypeModifier: ViewModifier {
    let role: Theme.TypeRole
    @ScaledMetric private var size: CGFloat

    init(role: Theme.TypeRole) {
        self.role = role
        _size = ScaledMetric(wrappedValue: role.size, relativeTo: role.textStyle)
    }

    func body(content: Content) -> some View {
        content
            .font(.system(size: size, weight: role.weight))
            .tracking(role.tracking)
    }
}

extension View {
    func miiType(_ role: Theme.TypeRole) -> some View {
        modifier(MiiTypeModifier(role: role))
    }
}

// MARK: Card

/// A flat grouped block: the surface grey at radius 16, no outline.
struct MiiCard<Content: View>: View {
    var padding: CGFloat = 16
    var spacing: CGFloat = 10
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .miiCardBackground()
    }
}

extension View {
    /// The grouped-block fill behind any view.
    func miiCardBackground(radius: CGFloat = Theme.Radius.card) -> some View {
        miiSurface(.raised, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// A 1 px divider.
struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(Theme.Line.separator)
            .frame(height: Theme.hairlineWidth)
    }
}
