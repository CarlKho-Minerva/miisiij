#if DEBUG
import Foundation

// Debug builds only; this whole file is compiled out of Release.
//
//   -MiisiijScript <file>   a JSON list of lines this phone sends once a message arrives:
//       [{"conv": "Family", "after": "Sunday lunch", "text": "I will be there by noon."}]
//   For each line in order: wait (up to five minutes) until the conversation titled `conv` holds a
//   message containing `after`, then send `text` through the normal send path. A relative file name
//   is read from the app's Documents folder. Used with crates/demo/examples/screens_seed.rs to make
//   the sample family for screenshots on a local server.

@MainActor
enum DebugScript {
    private struct Line: Decodable {
        var conv: String
        var after: String?
        var text: String
    }

    static func runIfRequested(model: AppModel) async {
        guard let name = UserDefaults.standard.string(forKey: "MiisiijScript"), model.phase == .ready,
              let host = model.host else { return }
        let url = name.hasPrefix("/") ? URL(fileURLWithPath: name)
            : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url), let lines = try? JSONDecoder().decode([Line].self, from: data) else {
            model.notice = "Debug script: \(name) could not be read."
            return
        }
        for line in lines {
            let deadline = Date().addingTimeInterval(300)
            var target: String?
            while Date() < deadline {
                await model.refreshConversations()
                if let conv = model.conversations.first(where: { ConversationNames.title($0) == line.conv }) {
                    if let after = line.after {
                        let page = try? await host.call("msg.list", ["conv_id": conv.id, "limit": 60], as: MessagePage.self)
                        if page?.messages.contains(where: { $0.text.contains(after) }) == true { target = conv.id }
                    } else {
                        target = conv.id
                    }
                }
                if target != nil { break }
                try? await Task.sleep(for: .seconds(1))
            }
            guard let target else {
                model.notice = "Debug script: gave up waiting in \(line.conv)."
                return
            }
            do {
                _ = try await model.send(text: line.text, to: target)
                NSLog("MIISIIJ-DEBUG script sent in %@", line.conv)
            } catch {
                NSLog("MIISIIJ-DEBUG script send failed: %@", String(describing: error))
                model.notice = "Debug script: sending failed."
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
#endif
