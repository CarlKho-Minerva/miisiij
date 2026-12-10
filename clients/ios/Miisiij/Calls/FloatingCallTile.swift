import LiveKit
import SwiftUI

/// The four places a floating tile rests.
enum TileCorner: CaseIterable, Hashable {
    case topLeading, topTrailing, bottomLeading, bottomTrailing

    /// The centre of a tile of `tile` size in each corner of `size`, `top` and `bottom` points in from
    /// those edges and `side` points in from the sides.
    static func centers(in size: CGSize, tile: CGSize, top: CGFloat, bottom: CGFloat, side: CGFloat) -> [TileCorner: CGPoint] {
        let left = side + tile.width / 2
        let right = max(left, size.width - side - tile.width / 2)
        let upper = top + tile.height / 2
        let lower = max(upper, size.height - bottom - tile.height / 2)
        return [.topLeading: CGPoint(x: left, y: upper), .topTrailing: CGPoint(x: right, y: upper),
                .bottomLeading: CGPoint(x: left, y: lower), .bottomTrailing: CGPoint(x: right, y: lower)]
    }

    static func nearest(to point: CGPoint, in centers: [TileCorner: CGPoint]) -> TileCorner {
        centers.min { lhs, rhs in
            hypot(lhs.value.x - point.x, lhs.value.y - point.y) < hypot(rhs.value.x - point.x, rhs.value.y - point.y)
        }?.key ?? .topTrailing
    }
}

/// While a call runs and its screen is hidden, this tile floats over the whole app: the other
/// person's video, or a small flat dark card with their avatar and the timer. Drag it
/// anywhere; it settles in the nearest corner. Tap it to go back to the call.
struct FloatingCallTile: View {
    let session: CallSession

    @Environment(CallManager.self) private var calls
    @Environment(AppModel.self) private var model
    @Environment(CallOverlayState.self) private var overlay
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var corner: TileCorner = .topTrailing
    @State private var drag: CGSize = .zero
    @State private var held = false

    /// Room under the chat's floating header for the top corners, and above the composer (or the
    /// floating bar) for the bottom ones.
    private let topInset: CGFloat = 76
    private let bottomInset: CGFloat = 84

    private var remoteVideo: VideoTrack? {
        session.participants.first { $0.videoTrack != nil && $0.videoDecrypts }?.videoTrack
    }

    private var isVideo: Bool {
        #if DEBUG
        if session.debugSampleVideo { return true }
        #endif
        return remoteVideo != nil
    }

    private var tileSize: CGSize { isVideo ? CGSize(width: 108, height: 152) : CGSize(width: 100, height: 120) }

    var body: some View {
        GeometryReader { geometry in
            let size = tileSize
            let keyboard = max(0, overlay.keyboardHeight - geometry.safeAreaInsets.bottom)
            let centers = TileCorner.centers(in: geometry.size, tile: size, top: topInset,
                                             bottom: bottomInset + keyboard, side: 12)
            let center = centers[corner] ?? .zero
            let position = CGPoint(x: center.x + drag.width, y: center.y + drag.height)
            content
                .frame(width: size.width, height: size.height)
                .scaleEffect(held && !reduceMotion ? 1.04 : 1)
                .position(position)
                .gesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            if !held {
                                withAnimation(Theme.Motion.animation(Theme.Motion.tileSnap, reduceMotion: reduceMotion)) { held = true }
                            }
                            drag = value.translation
                        }
                        .onEnded { value in
                            let landing = CGPoint(x: center.x + value.predictedEndTranslation.width,
                                                  y: center.y + value.predictedEndTranslation.height)
                            withAnimation(Theme.Motion.animation(Theme.Motion.tileSnap, reduceMotion: reduceMotion)) {
                                corner = TileCorner.nearest(to: landing, in: centers)
                                drag = .zero
                                held = false
                            }
                        }
                )
                .onTapGesture { calls.isCallScreenPresented = true }
                .sensoryFeedback(.impact(weight: .light), trigger: corner)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Return to the call with \(session.title)")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { calls.isCallScreenPresented = true }
                .accessibilityAction(named: "Hang up") { calls.hangUp() }
                .onChange(of: rect(position, size, geometry), initial: true) { _, frame in overlay.tileFrame = frame }
        }
        .ignoresSafeArea(.keyboard)
        .environment(\.colorScheme, .dark)
    }

    /// The tile's frame in window coordinates, for letting touches through around it.
    private func rect(_ center: CGPoint, _ size: CGSize, _ geometry: GeometryProxy) -> CGRect {
        let origin = geometry.frame(in: .global).origin
        let scale: CGFloat = held ? 1.04 : 1
        return CGRect(x: origin.x + center.x - size.width * scale / 2, y: origin.y + center.y - size.height * scale / 2,
                      width: size.width * scale, height: size.height * scale)
    }

    @ViewBuilder
    private var content: some View {
        if isVideo {
            videoTile
        } else {
            audioTile
        }
    }

    // MARK: Video

    private var videoTile: some View {
        ZStack(alignment: .bottom) {
            if let track = remoteVideo {
                SwiftUIVideoView(track, layoutMode: .fill)
            } else {
                #if DEBUG
                SampleVideoBackdrop()
                #else
                Color.black
                #endif
            }
            timer
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(minHeight: 22)
                .miiSurface(.overMedia, in: Capsule())
                .padding(.bottom, 8)
        }
        .overlay(alignment: .topTrailing) { mutedBadge.padding(8) }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
            .strokeBorder(Theme.Call.selfViewOutline, lineWidth: 1))
    }

    // MARK: Audio

    private var audioTile: some View {
        let conversation = model.conversation(session.convID)
        let peer = CallPeer(session: session, conversation: conversation)
        return VStack(spacing: 10) {
            peer.avatar(52)
            timer
        }
        .frame(width: 100, height: 120)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).fill(Theme.Call.page))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
            .strokeBorder(Theme.Call.selfViewOutline, lineWidth: 1))
        .overlay(alignment: .topTrailing) { mutedBadge.padding(8) }
    }

    @ViewBuilder
    private var timer: some View {
        CallTimeLine(session: session, font: .system(size: 13, weight: .semibold).monospacedDigit(), color: .white)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
    }

    @ViewBuilder
    private var mutedBadge: some View {
        if session.micMutedByYou {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Theme.Signal.danger))
        }
    }
}
