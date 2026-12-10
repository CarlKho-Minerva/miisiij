import SwiftUI
import UIKit

// How every surface is drawn, in one place, so no view decides for itself.
//
// App screens are flat: the page colour, the surface grey, or the page with a 1 pt outline. Layers
// are told apart by contrast or a hairline; never blur, material, glass, gradient, glow or shadow.
// Call screens use the two call kinds: flat black at 45 percent over video, and the #1C1C1E round
// controls on the voice screen.

enum SurfaceKind {
    /// The page itself, white or black.
    case page
    /// The grouped-block grey (#F4F4F5 / #141416).
    case raised
    /// The message field grey.
    case field
    /// The page colour with a 1 pt outline: chips, round buttons, the header's call capsule.
    case outlined
    /// The primary solid: black in light appearance, white in dark.
    case selected
    /// Call screens: flat black at 45 percent over video or the dark page. No blur.
    case overMedia
    /// Call screens: the #1C1C1E round controls.
    case callControl
}

struct MiiSurfaceModifier<S: InsettableShape>: ViewModifier {
    let kind: SurfaceKind
    let shape: S

    func body(content: Content) -> some View {
        switch kind {
        case .page:
            content.background(shape.fill(Theme.Page.background))
        case .raised:
            content.background(shape.fill(Theme.Page.surface))
        case .field:
            content.background(shape.fill(Theme.Page.field))
        case .outlined:
            content
                .background(shape.fill(Theme.Page.background))
                .overlay(shape.strokeBorder(Theme.Line.outline, lineWidth: 1))
        case .selected:
            content.background(shape.fill(Theme.Fill.selected))
        case .overMedia:
            content.background(shape.fill(Theme.Call.overMedia))
        case .callControl:
            content.background(shape.fill(Theme.Call.control))
        }
    }
}

extension View {
    /// Draws this view's surface in `shape`. The one surface modifier.
    func miiSurface<S: InsettableShape>(_ kind: SurfaceKind = .outlined, in shape: S) -> some View {
        modifier(MiiSurfaceModifier(kind: kind, shape: shape))
    }

    /// The page colour behind this view, full bleed.
    func miiPage() -> some View {
        background(Theme.Page.background.ignoresSafeArea())
    }
}

// MARK: - Lists and forms

/// A grouped form on the flat page: surface-grey blocks, hairline separators.
struct MiiForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            Group { content }
                .listRowBackground(Theme.Page.surface)
                .listRowSeparatorTint(Theme.Line.separator)
        }
        .miiListChrome()
    }
}

/// The same for an inset-grouped list.
struct MiiList<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        List {
            Group { content }
                .listRowBackground(Theme.Page.surface)
                .listRowSeparatorTint(Theme.Line.separator)
        }
        .listStyle(.insetGrouped)
        .miiListChrome()
    }
}

extension View {
    /// The page behind a list or form, the list's own background hidden, the navigation bar on the
    /// page colour.
    func miiListChrome() -> some View {
        self
            .scrollContentBackground(.hidden)
            .listSectionSpacing(.compact)
            .miiPage()
    }
}

// MARK: - Bars

extension View {
    /// A bar at the top or bottom edge. Content above or below it is laid out around it; the bar
    /// draws its own background (none, for the floating tab bar).
    func miiBar<C: View>(edge: VerticalEdge, @ViewBuilder content: () -> C) -> some View {
        safeAreaInset(edge: edge, spacing: 0, content: content)
    }
}

// MARK: - System navigation bars

/// The system navigation bar, flat: the page colour, no shadow line, the 40 pt medium, tightly
/// tracked large title and a 17 pt semibold inline title, both scaled with Dynamic Type.
enum MiiChrome {
    @MainActor
    static func applyNavigationBar() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = Theme.Page.uiBackground
        appearance.shadowColor = .clear
        let ink = Theme.Page.uiInk
        let large = UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: .systemFont(ofSize: 40, weight: .medium))
        appearance.largeTitleTextAttributes = [.font: large, .foregroundColor: ink, .kern: -1.2]
        let inline = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        appearance.titleTextAttributes = [.font: inline, .foregroundColor: ink, .kern: -0.3]
        let bar = UINavigationBar.appearance()
        bar.standardAppearance = appearance
        bar.scrollEdgeAppearance = appearance
        bar.compactAppearance = appearance
        bar.tintColor = ink
    }
}
