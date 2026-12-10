#if DEBUG
import Foundation
import SwiftUI
import UIKit

// Debug builds only; this whole file is compiled out of Release.
//
// Shows a healthy sample call for design and store screenshots, which simulators cannot make with
// a live call without asking the Mac for its microphone. Nothing is sent and no room is joined; the
// pictures are rendered from this fixed state, not from a live call.
//
//   -MiisiijSampleCall voice|video|incoming|tile|videotile
//   -MiisiijSampleCallWith <conversation title>     which conversation the call is with
//   -MiisiijSampleRemote <file>   a still picture standing in for the other person's video
//   -MiisiijSampleSelf <file>     a still picture standing in for this iPhone's camera
//   Relative file names are read from the app's Documents folder. The pictures are never in the
//   app bundle; without them the remote side is a flat abstract still and the self view a plain tile.
//
// "tile" and "videotile" open that conversation with the call minimised to the floating tile.

/// A flat, abstract still that stands in for the other person's video in the sample call: a warm
/// evening room in plain blocks of colour (a wall, a window, a lamp's circle, a table). Drawn from
/// shapes, so it is no one's photograph. Never shown in a real call.
enum DebugSampleMedia {
    static let remote = image("MiisiijSampleRemote")
    static let selfView = image("MiisiijSampleSelf")

    private static func image(_ key: String) -> UIImage? {
        guard let name = UserDefaults.standard.string(forKey: key) else { return nil }
        let url = name.hasPrefix("/") ? URL(fileURLWithPath: name)
            : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
        return UIImage(contentsOfFile: url.path)
    }
}

/// The sample call's self view: the given still, or a plain tile.
struct SampleSelfView: View {
    var body: some View {
        if let image = DebugSampleMedia.selfView {
            Image(uiImage: image).resizable().scaledToFill()
        } else {
            Color(uiColor: UIColor(hex: 0x2A2D33))
        }
    }
}

struct SampleVideoBackdrop: View {
    private static func hex(_ value: UInt32) -> Color { Color(uiColor: UIColor(hex: value)) }

    var body: some View {
        if let image = DebugSampleMedia.remote {
            Color.black.overlay { Image(uiImage: image).resizable().scaledToFill() }.clipped()
        } else {
            abstract
        }
    }

    private var abstract: some View {
        GeometryReader { geometry in
            let w = geometry.size.width
            let h = geometry.size.height
            ZStack(alignment: .topLeading) {
                Self.hex(0x4A3A30)                                         // wall
                RoundedRectangle(cornerRadius: 10).fill(Self.hex(0x6E5A4A)) // window
                    .frame(width: w * 0.46, height: h * 0.34).offset(x: w * 0.44, y: h * 0.12)
                Rectangle().fill(Self.hex(0x5E4B3E))
                    .frame(width: 3, height: h * 0.34).offset(x: w * 0.67, y: h * 0.12)
                Circle().fill(Self.hex(0xC98F5A))                           // lamp
                    .frame(width: w * 0.30).offset(x: w * 0.08, y: h * 0.30)
                Rectangle().fill(Self.hex(0x3A2D25))                        // stand
                    .frame(width: 4, height: h * 0.20).offset(x: w * 0.23 - 2, y: h * 0.30 + w * 0.30)
                Rectangle().fill(Self.hex(0x2C221C))                        // table
                    .frame(width: w, height: h * 0.32).offset(y: h * 0.68)
                Capsule().fill(Self.hex(0x8A6D52))                          // cup
                    .frame(width: w * 0.12, height: h * 0.07).offset(x: w * 0.62, y: h * 0.63)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Debug builds only, for screenshots: `-MiisiijSampleList YES` makes the seeded list look lived in.
/// The seed sends every message within a minute, so every row would say the same time. This shows
/// the rows at "now", "2 min", "1 h", "3 h" and "Yesterday" with unread counts 2, none, 1, none,
/// none, by title. Display only; nothing in the store changes.
enum DebugListDressing {
    static let enabled = UserDefaults.standard.bool(forKey: "MiisiijSampleList")

    private static let looks: [String: (minutesAgo: Double, unread: Int)] = [
        "Family": (0, 2), "Lola": (2, 0), "Tito Ben": (61, 1), "Papa": (185, 0), "Mama": (26 * 60, 0),
    ]

    static func apply(_ conversations: [ConversationView], now: Date = Date()) -> [ConversationView] {
        guard enabled else { return conversations }
        return conversations.map { conversation in
            guard let look = looks[ConversationNames.title(conversation)] else { return conversation }
            var dressed = conversation
            dressed.lastTS = Int64((now.timeIntervalSince1970 - look.minutesAgo * 60) * 1000)
            dressed.unread = look.unread
            return dressed
        }
        .sorted { $0.lastTS > $1.lastTS }
    }
}

@MainActor
enum DebugSampleCall {
    static func showIfRequested(model: AppModel, calls: CallManager, router: AppRouter) async {
        let defaults = UserDefaults.standard
        guard let kind = defaults.string(forKey: "MiisiijSampleCall"), model.phase == .ready else { return }
        let title = defaults.string(forKey: "MiisiijSampleCallWith")
        var conversation: ConversationView?
        for _ in 0..<30 {
            await model.refreshConversations()
            conversation = title.map { wanted in model.conversations.first { $0.title == wanted } } ?? model.conversations.first
            if conversation != nil { break }
            try? await Task.sleep(for: .seconds(1))
        }
        guard let conversation else {
            model.notice = "Debug sample call: no conversation titled \(title ?? "anything")."
            return
        }
        switch kind {
        case "voice":
            calls.showDebugSample(conversation: conversation, ringing: false, video: false, presented: true)
        case "video":
            calls.showDebugSample(conversation: conversation, ringing: false, video: true, presented: true)
        case "incoming":
            calls.showDebugSample(conversation: conversation, ringing: true, video: false, presented: true)
        case "tile", "videotile":
            router.openConversation(conversation.id)
            try? await Task.sleep(for: .milliseconds(600))
            calls.showDebugSample(conversation: conversation, ringing: false, video: kind == "videotile", presented: false)
        default:
            model.notice = "Debug sample call: unknown kind \(kind)."
        }
    }
}
#endif
