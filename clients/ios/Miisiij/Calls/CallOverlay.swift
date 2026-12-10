import SwiftUI
import UIKit

// The call lives in its own window above the app: the full call screen while it is shown, and the
// floating tile while it is hidden. A window of its own lets the tile float over everything, sheets
// and the photo picker included, and lets the screen and the tile share one view tree so the change
// between them is one animation. The window lets touches through everywhere except the tile, unless
// the full screen (or a sheet presented from it) is up.

/// What the window needs to know to pass touches through, and where the keyboard is.
@MainActor
@Observable
final class CallOverlayState {
    /// The full call screen is up: the window takes every touch.
    var fullScreen = false
    /// The tile's frame in window coordinates; only touches inside it are taken.
    var tileFrame: CGRect = .zero
    /// How far the keyboard reaches up from the bottom of the window.
    var keyboardHeight: CGFloat = 0
}

/// A window that takes only the touches the overlay wants.
final class PassthroughWindow: UIWindow {
    weak var state: CallOverlayState?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event), let state else { return nil }
        if state.fullScreen || rootViewController?.presentedViewController != nil { return hit }
        return state.tileFrame.insetBy(dx: -6, dy: -6).contains(point) ? hit : nil
    }
}

/// The overlay's hosting controller: while the full call screen is up the status bar is light,
/// because the call screens are always dark.
final class CallHostingController: UIHostingController<AnyView> {
    var lightStatusBar = false {
        didSet { if oldValue != lightStatusBar { setNeedsStatusBarAppearanceUpdate() } }
    }
    override var preferredStatusBarStyle: UIStatusBarStyle { lightStatusBar ? .lightContent : .default }
}

/// Owns the overlay window for one scene.
@MainActor
final class CallOverlayController {
    let state = CallOverlayState()
    private var window: PassthroughWindow?
    private weak var host: CallHostingController?
    private weak var mainWindow: UIWindow?
    private var observers: [NSObjectProtocol] = []

    func install(in scene: UIWindowScene, mainWindow: UIWindow?, root: AnyView) {
        self.mainWindow = mainWindow
        guard window == nil else { return }
        let window = PassthroughWindow(windowScene: scene)
        window.state = state
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear
        let host = CallHostingController(rootView: AnyView(root.environment(state)))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        self.host = host
        window.isHidden = false
        self.window = window
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            MainActor.assumeIsolated { self?.keyboardMoved(to: end) }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keyboardMoved(to: .zero) }
        })
    }

    func remove() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        window?.isHidden = true
        window = nil
        mainWindow?.accessibilityElementsHidden = false
    }

    /// While the full call screen is up, VoiceOver reads only the call.
    func setFullScreen(_ on: Bool) {
        mainWindow?.accessibilityElementsHidden = on
        host?.lightStatusBar = on
        if on { UIAccessibility.post(notification: .screenChanged, argument: nil) }
    }

    private func keyboardMoved(to frame: CGRect) {
        guard let window else { return }
        let local = window.convert(frame, from: nil)
        let height = frame == .zero ? 0 : max(0, window.bounds.maxY - local.minY)
        withAnimation(.easeOut(duration: 0.25)) { state.keyboardHeight = height }
    }
}

/// Finds the window scene a SwiftUI view is in.
struct WindowSceneReader: UIViewRepresentable {
    let found: (UIWindowScene, UIWindow) -> Void

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.found = found
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: ReaderView, context: Context) {}

    final class ReaderView: UIView {
        var found: ((UIWindowScene, UIWindow) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window, let scene = window.windowScene { found?(scene, window) }
        }
    }
}

/// The overlay's content: the call screen or the tile.
struct CallLayer: View {
    let controller: CallOverlayController
    @Environment(CallManager.self) private var calls
    @Environment(CallOverlayState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.clear
            if calls.isCallScreenPresented {
                CallScreen()
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
                    .zIndex(1)
            } else if let session = calls.session, session.phase != .ringing {
                FloatingCallTile(session: session)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.4)))
            }
        }
        .animation(Theme.Motion.animation(Theme.Motion.callMorph, reduceMotion: reduceMotion), value: calls.isCallScreenPresented)
        .animation(Theme.Motion.animation(Theme.Motion.callMorph, reduceMotion: reduceMotion), value: calls.session == nil)
        .onChange(of: calls.isCallScreenPresented, initial: true) { _, on in
            state.fullScreen = on
            controller.setFullScreen(on)
        }
        .onChange(of: calls.session == nil) { _, gone in
            if gone { state.tileFrame = .zero }
        }
    }
}
