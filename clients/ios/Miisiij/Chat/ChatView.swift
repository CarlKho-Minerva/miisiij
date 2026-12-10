import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// A file being encrypted and uploaded before its message can be sent.
private struct UploadItem: Identifiable {
    let id = UUID()
    var prepared: PreparedAttachment
    var replyTo: String?
    var failure: String?
}

/// One conversation: the transcript, the composer, and everything you can do to a message.
struct ChatView: View {
    let conversationID: String

    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router
    @Environment(CallManager.self) private var calls
    @Environment(AudioRouteManager.self) private var audio

    @State private var player = VoicePlayer()
    @State private var recorder = VoiceRecorder()
    @State private var draft = ""
    @State private var replyingTo: MessageView?
    @State private var editing: MessageView?
    @State private var uploads: [UploadItem] = []
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showCamera = false
    @State private var showFileImporter = false
    @State private var quickLookURL: URL?
    @State private var openingBlobID: String?
    @State private var deleteTarget: MessageView?
    @State private var errorText: String?
    @State private var transcripts: [String: String] = [:]
    @State private var atBottom = true
    @State private var didInitialScroll = false
    /// Bottom alignment for a short conversation: each message row reports its height, and the
    /// room above the first message is whatever the rows leave of the visible height. A long
    /// conversation's rows (even only those drawn so far) exceed it, so the room is zero.
    @State private var rowHeights: [String: CGFloat] = [:]
    @State private var viewport: CGFloat = 0
    @FocusState private var composerFocused: Bool
    @Environment(\.dismiss) private var dismiss

    private var conversation: ConversationView? { model.conversation(conversationID) }
    private var thread: ThreadState? { model.threads[conversationID] }

    var body: some View {
        ScrollViewReader { proxy in
            transcript
                .onChange(of: thread?.messages.last?.id) { _, _ in
                    scrollToBottomIfNeeded(proxy)
                }
                .onChange(of: thread?.loaded) { _, loaded in
                    if loaded == true { scrollToBottom(proxy, animated: false) }
                }
                .onChange(of: uploads.count) { _, _ in scrollToBottom(proxy, animated: true) }
                .onAppear { if thread?.loaded == true { scrollToBottom(proxy, animated: false) } }
        }
        .miiBar(edge: .top) { header }
        .miiBar(edge: .bottom) { bottomBar }
        .miiPage()
        .toolbar(.hidden, for: .navigationBar)
        .environment(player)
        .task(id: conversationID) { await model.loadThread(conversationID) }
        .onAppear { model.visibleConversationID = conversationID }
        .onDisappear {
            if model.visibleConversationID == conversationID { model.visibleConversationID = nil }
            model.setTyping(false, in: conversationID)
            player.stop()
            if recorder.state == .recording || recorder.state == .preparing { recorder.cancel() }
        }
        .onChange(of: draft) { _, value in
            guard editing == nil else { return }
            model.setTyping(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, in: conversationID)
        }
        .onChange(of: player.error) { _, error in
            if let error { errorText = error; player.error = nil }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoSelection, maxSelectionCount: 10,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: photoSelection) { _, items in
            guard !items.isEmpty else { return }
            photoSelection = []
            Task { await sendPicked(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { result in
                showCamera = false
                if let result { Task { await sendCamera(result) } }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await sendFiles(urls) }
            case .failure(let error): errorText = "The file could not be opened: \(error.localizedDescription)"
            }
        }
        .quickLookPreview($quickLookURL)
        .confirmationDialog("Delete this message?", isPresented: deleteDialogShown, titleVisibility: .visible,
                            presenting: deleteTarget) { message in
            Button("Delete for me", role: .destructive) { delete(message, forEveryone: false) }
            if message.mine, !message.deleted, message.state == "sent" || message.state == "received" {
                Button("Delete for everyone", role: .destructive) { delete(message, forEveryone: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { message in
            Text(message.mine && !message.deleted
                 ? "Delete for me removes it from your devices. Delete for everyone also removes it for the others in this conversation."
                 : "It is removed from your devices. The others keep their copy.")
        }
    }

    // MARK: Transcript

    private var transcript: some View {
        let context = BubbleContext(
            myUserID: model.account?.userID,
            isGroup: conversation?.isGroup ?? false,
            otherMemberCount: max(1, conversation?.otherMembers.count ?? 1),
            replyLookup: { model.message($0, in: conversationID) })
        let rows = MessageGrouping.rows(for: thread?.messages ?? [], isGroup: conversation?.isGroup ?? false)
        let timed = MessageTimes.shown(thread?.messages ?? [])
        let topRoom = roomAbove(rows: rows)
        return List {
            if topRoom > 0 {
                Color.clear
                    .frame(height: topRoom)
                    .listRowStyle()
                    .accessibilityHidden(true)
            }
            if thread?.loaded == true, thread?.hasMore == true {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowStyle()
                    .onAppear { Task { await model.loadOlder(conversationID) } }
                    .accessibilityLabel("Loading earlier messages")
            }
            if let conversation, conversation.isGroup, !conversation.left, conversation.otherMembers.isEmpty {
                // A group with only its creator in it: the next step is showing its code.
                VStack(spacing: 12) {
                    Text("Only you are in \(FamilyWording.groupPhrase(conversation.title)) so far. Show its code to the people you want in it.")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        router.open(.groupCode(conversationID))
                    } label: {
                        Label(FamilyWording.isFamily(conversation.title) ? "Show the family code" : "Show the group code",
                              systemImage: "qrcode")
                    }
                    .buttonStyle(.primaryPill)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
                .padding(.horizontal, 24)
                .listRowStyle()
            } else if thread?.loaded == true, rows.isEmpty, uploads.isEmpty {
                Text(emptyLine)
                    .font(Theme.Font.secondary)
                    .foregroundStyle(Theme.Ink.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                    .listRowStyle()
            }
            ForEach(rows) { row in
                switch row {
                case .day(_, let label):
                    DaySeparator(label: label).measured(row.id, into: $rowHeights).listRowStyle()
                case .notice(let message):
                    NoticeRow(sentence: SystemNotice.sentence(for: message, myUserID: model.account?.userID))
                        .measured(row.id, into: $rowHeights)
                        .listRowStyle()
                case .message(let message, let position, let showSender):
                    MessageRow(message: message, position: position, showSender: showSender, context: context,
                               actions: actions, openingBlobID: openingBlobID, transcript: transcripts[message.id],
                               showsTime: timed.contains(message.id))
                        .measured(row.id, into: $rowHeights)
                        .listRowStyle()
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if !message.deleted, message.state != "sending", composerEnabled {
                                Button { startReply(message) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                                    .tint(Color.gray)
                            }
                        }
                }
            }
            ForEach(uploads) { upload in
                UploadRow(item: upload,
                          retry: { retryUpload(upload.id) },
                          remove: { uploads.removeAll { $0.id == upload.id } })
                    .listRowStyle()
            }
            if let typing = TypingWords.sentence(model.typingNames(in: conversationID)) {
                Text(typing)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Ink.secondary)
                    .padding(.horizontal, 4)
                    .listRowStyle()
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Color.clear
                .frame(height: 1)
                .id("bottom")
                .listRowStyle()
                .onAppear { atBottom = true }
                .onDisappear { atBottom = false }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // A short conversation sits at the bottom, next to the composer, as messages do.
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .environment(\.defaultMinListRowHeight, 1)
        .overlay {
            if thread?.loaded != true { ProgressView().accessibilityLabel("Loading messages") }
        }
    }

    /// The room above the first message, so a short conversation ends just above the composer.
    /// Zero until every row of a short conversation has been measured, and zero with uploads,
    /// typing or older messages still to load (those rows are not measured).
    private func roomAbove(rows: [ChatRow]) -> CGFloat {
        guard viewport > 0, thread?.loaded == true, thread?.hasMore != true, !rows.isEmpty, uploads.isEmpty else { return 0 }
        var content: CGFloat = 0
        for row in rows {
            guard let height = rowHeights[row.id] else { return 0 }
            content += height
            if content >= viewport { return 0 }
        }
        return max(0, (viewport - content - 12).rounded())
    }

    private var emptyLine: String {
        guard let conversation else { return "No messages yet." }
        if conversation.isGroup { return "No messages in \(conversation.title) yet. Say hello." }
        return "No messages with \(conversation.title) yet. Messages here are end-to-end encrypted."
    }

    private var actions: BubbleActions {
        #if MIISIIJ_ASSISTANTS
        let transcribe: ((MessageView, Attachment) -> Void)? = AssistantSettings.transcriptionEnabled
            ? { message, attachment in self.transcribe(message, attachment) } : nil
        #else
        let transcribe: ((MessageView, Attachment) -> Void)? = nil
        #endif
        return BubbleActions(
            reply: { startReply($0) },
            react: { message, emoji in Task { await run { try await model.react(message, emoji: emoji) } } },
            edit: { startEdit($0) },
            delete: { deleteTarget = $0 },
            retry: { message in Task { await run { try await model.retry(message) } } },
            open: { open($0) },
            transcribe: transcribe)
    }

    // MARK: Banners, composer, toolbar

    /// The header bar: back, the person or group, the call capsule, a hairline; the banners under it.
    private var header: some View {
        VStack(spacing: 0) {
            ChatHeader(conversation: conversation, subtitle: subtitle, canCall: canCall,
                       onBack: { dismiss() },
                       onInfo: { router.open(.conversationInfo(conversationID)) },
                       onCall: { startCall(video: $0) })
            banners
        }
        .background(Theme.Page.background.ignoresSafeArea(edges: .top))
    }

    @ViewBuilder
    private var banners: some View {
        VStack(spacing: 8) {
            if let conversation, conversation.disappearSecs > 0 {
                Button { router.open(.conversationInfo(conversationID)) } label: {
                    Label("Messages here disappear after \(DisappearingTimer.label(seconds: conversation.disappearSecs)).",
                          systemImage: "timer")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 32)
                        .miiSurface(.raised, in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the conversation settings, where you can change the timer.")
            }
            if let errorText {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.Signal.bad)
                        .accessibilityHidden(true)
                    Text(errorText)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Dismiss") { self.errorText = nil }
                        .font(Theme.Font.caption.weight(.semibold))
                        .foregroundStyle(Theme.Ink.primary)
                }
                .padding(12)
                .miiSurface(.raised, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .padding(.horizontal, 16)
            }
        }
        .padding(.vertical, (conversation?.disappearSecs ?? 0) > 0 || errorText != nil ? 8 : 0)
    }

    private var composerEnabled: Bool {
        guard let conversation else { return false }
        return conversation.blocked == nil && !conversation.left
    }

    @ViewBuilder
    private var bottomBar: some View {
        if let conversation, let blocked = conversation.blocked {
            frozenNotice(title: "This conversation is paused", sentence: blocked)
        } else if let conversation, conversation.restored {
            restoredNotice
        } else if let conversation, conversation.left {
            frozenNotice(title: "You are no longer in this conversation",
                         sentence: "You left or were removed, so you cannot send messages here. Earlier messages stay on this phone.")
        } else if conversation != nil {
            Composer(text: $draft, replyingTo: replyingTo, editing: editing, myUserID: model.account?.userID,
                     recorder: recorder, canUseCamera: CameraPicker.isAvailable,
                     onSend: send,
                     onCancelReplyOrEdit: cancelReplyOrEdit,
                     onPickPhotos: { showPhotoPicker = true },
                     onCamera: { showCamera = true },
                     onFile: { showFileImporter = true },
                     onStartRecording: startRecording,
                     onFinishRecording: finishRecording,
                     focused: $composerFocused)
        }
    }

    /// A conversation that came back from the message backup: its history shows, and sending waits
    /// until someone in it opens Miisiij and lets this iPhone back in. Calm, not a warning.
    private var restoredNotice: some View {
        Text(BackupWording.restoredLine)
            .font(Theme.Font.secondary)
            .foregroundStyle(Theme.Ink.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .miiSurface(.raised, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.Page.background.ignoresSafeArea(edges: .bottom))
            .accessibilityLabel(Text(BackupWording.restoredLine))
    }

    private func frozenNotice(title: String, sentence: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "lock.trianglebadge.exclamationmark")
                .font(Theme.Font.secondary.weight(.semibold))
                .foregroundStyle(Theme.Signal.bad)
            Text(sentence)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .miiSurface(.raised, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.Page.background.ignoresSafeArea(edges: .bottom))
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String? {
        guard let conversation else { return nil }
        if let typing = TypingWords.sentence(model.typingNames(in: conversationID)) { return typing }
        if conversation.isGroup {
            let count = conversation.members.count
            return count == 1 ? "1 person" : "\(count) people"
        }
        return conversation.peerVerified ? "Verified" : nil
    }

    private var canCall: Bool {
        composerEnabled && calls.session == nil && model.serverInfo?.callsEnabled != false
    }

    private func startCall(video: Bool) {
        player.stop()
        let id = conversationID
        calls.startCall(conversationID: id, video: video)
    }

    // MARK: Sending

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let editing {
            let original = editing
            self.editing = nil
            draft = ""
            guard text != original.text else { return }
            Task { await run { try await model.edit(original, text: text) } }
            return
        }
        let replyTo = replyingTo?.id
        draft = ""
        replyingTo = nil
        let conv = conversationID
        Task { await run { try await model.send(text: text, to: conv, replyTo: replyTo) } }
    }

    private func startReply(_ message: MessageView) {
        editing = nil
        replyingTo = message
        composerFocused = true
    }

    private func startEdit(_ message: MessageView) {
        replyingTo = nil
        editing = message
        draft = message.text
        composerFocused = true
    }

    private func cancelReplyOrEdit() {
        if editing != nil { draft = "" }
        editing = nil
        replyingTo = nil
    }

    private func delete(_ message: MessageView, forEveryone: Bool) {
        Task { await run { try await model.delete(message, forEveryone: forEveryone) } }
    }

    private func run(_ work: () async throws -> Void) async {
        do {
            try await work()
        } catch let error as EngineError {
            errorText = error.sentence
        } catch {
            errorText = error.localizedDescription
        }
    }

    // MARK: Attachments

    private func enqueue(_ prepared: PreparedAttachment) {
        let item = UploadItem(prepared: prepared, replyTo: replyingTo?.id)
        replyingTo = nil
        uploads.append(item)
        upload(item.id)
    }

    private func upload(_ id: UUID) {
        guard let item = uploads.first(where: { $0.id == id }) else { return }
        let conv = conversationID
        Task {
            do {
                try await model.sendAttachment(item.prepared, to: conv, replyTo: item.replyTo)
                uploads.removeAll { $0.id == id }
            } catch {
                let sentence = (error as? EngineError)?.sentence ?? error.localizedDescription
                if let index = uploads.firstIndex(where: { $0.id == id }) { uploads[index].failure = sentence }
            }
        }
    }

    private func retryUpload(_ id: UUID) {
        guard let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        uploads[index].failure = nil
        upload(id)
    }

    private func sendPicked(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { throw AttachmentError.unreadable }
                    defer { try? FileManager.default.removeItem(at: movie.url) }
                    enqueue(try await AttachmentPreparer.video(url: movie.url, name: nil))
                } else {
                    guard let data = try await item.loadTransferable(type: Data.self) else { throw AttachmentError.unreadable }
                    enqueue(try AttachmentPreparer.photo(data: data, name: nil))
                }
            } catch {
                errorText = "One of the items could not be prepared: \(error.localizedDescription)"
            }
        }
    }

    private func sendCamera(_ result: CameraResult) async {
        do {
            switch result {
            case .photo(let image):
                enqueue(try AttachmentPreparer.photo(image: image, name: "Photo"))
            case .video(let url):
                defer { try? FileManager.default.removeItem(at: url) }
                enqueue(try await AttachmentPreparer.video(url: url, name: nil))
            }
        } catch {
            errorText = "The picture or video could not be prepared: \(error.localizedDescription)"
        }
    }

    private func sendFiles(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                enqueue(try AttachmentPreparer.file(url: url))
            } catch {
                errorText = "\(url.lastPathComponent) could not be read: \(error.localizedDescription)"
            }
        }
    }

    private func open(_ attachment: Attachment) {
        guard openingBlobID == nil else { return }
        openingBlobID = attachment.blobID
        Task {
            defer { openingBlobID = nil }
            do {
                quickLookURL = try await model.attachmentFile(attachment)
            } catch {
                errorText = "The attachment could not be downloaded: \((error as? EngineError)?.sentence ?? error.localizedDescription)"
            }
        }
    }

    // MARK: Voice messages

    private func startRecording() {
        guard calls.session == nil else {
            errorText = "Voice messages are paused during a call."
            return
        }
        player.stop()
        Task { await recorder.start(audio: audio) }
    }

    private func finishRecording(_ cancelled: Bool) {
        if cancelled {
            recorder.cancel()
            return
        }
        guard recorder.state == .recording else {
            // Lifted before the microphone started, or a prompt interrupted the hold.
            recorder.cancel()
            return
        }
        if let prepared = recorder.finish() {
            enqueue(prepared)
        } else {
            errorText = "That recording was too short to send. Hold the microphone button while you speak."
        }
    }

    #if MIISIIJ_ASSISTANTS
    private func transcribe(_ message: MessageView, _ attachment: Attachment) {
        transcripts[message.id] = "Transcribing on this iPhone."
        Task {
            do {
                let data = try await model.attachmentData(attachment)
                transcripts[message.id] = try await AssistantRegistry.transcribeVoice(attachment: attachment, data: data)
            } catch {
                transcripts[message.id] = nil
                errorText = error.localizedDescription
            }
        }
    }
    #endif

    // MARK: Scrolling

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            } else {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func scrollToBottomIfNeeded(_ proxy: ScrollViewProxy) {
        if !didInitialScroll {
            didInitialScroll = true
            scrollToBottom(proxy, animated: false)
            return
        }
        if atBottom || thread?.messages.last?.mine == true {
            scrollToBottom(proxy, animated: true)
        }
    }

    private var deleteDialogShown: Binding<Bool> {
        Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
    }
}

/// A file on its way: a spinner, or the reason it failed with Try again.
private struct UploadRow: View {
    let item: UploadItem
    let retry: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if item.failure == nil {
                ProgressView()
                Text(item.prepared.uploadingLabel)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Ink.secondary)
            } else {
                VStack(alignment: .trailing, spacing: 6) {
                    Text(item.failure ?? "")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Signal.bad)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        Button("Remove", action: remove)
                        Button("Try again", action: retry).fontWeight(.semibold)
                    }
                    .font(Theme.Font.caption)
                    .buttonStyle(.borderless)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }
}

private extension View {
    /// Reports this row's height, for bottom-aligning a short conversation.
    func measured(_ id: String, into heights: Binding<[String: CGFloat]>) -> some View {
        onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs((heights.wrappedValue[id] ?? -1) - height) > 0.5 { heights.wrappedValue[id] = height }
        }
    }

    /// A list row with no separator, no background and the chat's own spacing.
    func listRowStyle() -> some View {
        listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
    }
}
