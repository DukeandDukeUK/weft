import Foundation
import AppKit

// MARK: - WeftViewModel

/// @MainActor UI state. All SQLite access goes through the ChatDBReader actor;
/// all sends go through MessageSender (detached so osascript never blocks UI).
@MainActor @Observable
final class WeftViewModel {
    let settings = AppSettings.shared
    /// Which Messages database to read (tests use a fixture).
    var reader: ChatDBReader = .shared
    /// Your own replies sent inside a topic: filed straight into it, but
    /// still checked for follow-ups ("I'll send it tomorrow", "Done!").
    var followUpQueue: Set<Int64> = []
    /// Sorts the conversations you aren't looking at.
    let background = BackgroundSorter()

    /// Added conversations, in the order added (for the sidebar switcher).
    var followedChats: [ChatInfo] {
        let mine = settings.followedChats.compactMap { id in chats.first { $0.id == id } }
        guard settings.sortConversationsByRecent else { return mine }
        return Self.newestFirst(mine, lastActivity: lastActivity)
    }

    /// When each added conversation last had a message (kept current only
    /// while conversations are ordered by it).
    private(set) var lastActivity: [Int64: Date] = [:]

    /// Newest message first; your own order decides ties and conversations
    /// with nothing known yet.
    static func newestFirst(_ chats: [ChatInfo], lastActivity: [Int64: Date]) -> [ChatInfo] {
        chats.enumerated().sorted { a, b in
            let x = lastActivity[a.element.id] ?? .distantPast, y = lastActivity[b.element.id] ?? .distantPast
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
    }

    /// Look up when each added conversation last had a message.
    func refreshLastActivity() async {
        guard settings.sortConversationsByRecent,
              let dates = try? await reader.latestMessageDates(chats: settings.followedChats),
              dates != lastActivity else { return }
        lastActivity = dates
    }

    /// Older-history sorting progress (nil when not running).
    var historyProgress: (done: Int, total: Int)?
    /// Why older-history sorting stopped, if it failed.
    var historyError: String?
    private var backfillTask: Task<Void, Never>?

    /// New incoming messages in the open conversation while Weft wasn't in front.
    var openUnread = 0
    /// First-time setup: the notifications step.
    var showNotificationSetup = false

    /// Group chats show who said what.
    var isGroupChat: Bool { settings.selectedHandleId.contains(",") }

    // Data
    var chats: [ChatInfo] = []
    /// The open conversation's photo background from Messages, if it has one.
    var backgroundPhoto: NSImage?
    /// Whether Messages shows the open conversation dark (true) or light
    /// (false) to suit its background; nil = follow the Mac.
    var backgroundIsDark: Bool?

    /// The open conversation's dark/light style: your choice for it
    /// (right-click → Appearance), else Messages' (if matching is on), else
    /// nil = Weft's normal appearance.
    var conversationIsDark: Bool? {
        guard let chat = settings.selectedChatRowID else { return nil }
        switch settings.appearance(forChat: chat) {
        case "dark": return true
        case "light": return false
        default: return settings.matchMessagesStyle ? backgroundIsDark : nil
        }
    }
    var messages: [ChatMessage] = [] {
        didSet { dateByID = Dictionary(messages.map { ($0.id, $0.date) }, uniquingKeysWith: { a, _ in a }) }
    }
    @ObservationIgnored private var dateByID: [Int64: Date] = [:]

    /// When a thread last had a message (for "2m" / "Yesterday" in the sidebar).
    func lastActivity(of topic: Topic) -> Date? {
        topic.messageIds.max().flatMap { dateByID[$0] }
    }
    var topics: [Topic] = []
    var loops: [OpenLoop] = []
    /// Follow-ups of the conversations that aren't open, as last saved.
    var savedLoops: [Int64: [OpenLoop]] = [:]
    /// Your messages in the open conversation that Messages couldn't send.
    private(set) var failedSends: Set<Int64> = []

    // UI state
    var sidebarSelection: SidebarSelection? = .all {
        // Opening a topic yourself answers the "Back to …" offer.
        didSet { if case .topic = sidebarSelection { returnTopicID = nil } }
    }

    /// The topic you last had open in each conversation (this session), so
    /// coming back can offer a one-click way back into it.
    private var lastTopicByChat: [Int64: UUID] = [:]
    /// Offered on return to a conversation: "Back to <topic>". Weft never
    /// reopens it by itself: a reply inside a topic gets its "Re:" tag, and
    /// that should always be your choice.
    var returnTopicID: UUID?
    var returnTopic: Topic? { returnTopicID.flatMap { id in topics.first { $0.id == id } } }

    func goBackToTopic() {
        guard let topic = returnTopic else { return }
        sidebarSelection = .topic(topic.id)
    }
    var searchText = ""
    var showChatPicker = false
    var showSettings = false
    var isLoading = false
    var isAnalyzing = false
    var isSending = false
    var notice: String?
    var dbMissing = false
    /// First launch before Full Disk Access is granted.
    var needsFullDiskAccess = false
    /// Set when Ollama is the sorter and a better model for this Mac is
    /// recommended but not downloaded yet.
    var betterLocalModel: Recommendations.LocalTier?
    let localPull = OllamaPull()
    var topicsStale = false
    /// Incremented to ask the message list to scroll to bottom (topic change, send).
    var scrollToken = 0
    /// A specific message to jump to (search result tap).
    var jumpToMessageID: Int64?

    /// New messages already shown (in the topic you're viewing, or the most
    /// recently active one) but not yet filed by Claude.
    var pendingMessageIDs: Set<Int64> = []

    /// Changes whenever the open conversation changes. Every AI call
    /// remembers the session it started in and throws its result away if
    /// the session has moved on — so a slow sort for conversation A can
    /// never land in conversation B.
    private(set) var session = UUID()

    /// A new conversation was opened (or the open one removed): anything
    /// still running for the previous one is discarded when it returns.
    func startNewSession() { session = UUID() }

    /// Unsent text per conversation, kept across switching, searching and
    /// failed sends.
    var drafts: [Int64: String] = [:] {
        didSet { UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: drafts.map { (String($0.key), $0.value) }), forKey: "weft.drafts") }
    }
    var currentDraft: String {
        get { settings.selectedChatRowID.flatMap { drafts[$0] } ?? "" }
        set { if let id = settings.selectedChatRowID { drafts[id] = newValue.isEmpty ? nil : newValue } }
    }

    /// First sort of a conversation waits for your OK (which AI, how much).
    var firstSortRequest: ChatInfo?

    /// A notice's optional "Retry"/"Sort" button (only for that notice).
    struct NoticeAction { let forText: String; let label: String; let run: @MainActor () -> Void }
    var noticeAction: NoticeAction?
    func showNotice(_ text: String, action label: String? = nil, run: (@MainActor () -> Void)? = nil) {
        notice = text
        noticeAction = (label != nil && run != nil) ? NoticeAction(forText: text, label: label!, run: run!) : nil
    }

    private var pollTask: Task<Void, Never>?
    /// Registered once; `startup()` can run again from the Retry button.
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    private var watcher: ChatDBWatcher?
    private var isPolling = false
    /// The open conversation couldn't be read: nothing is polled, sorted or
    /// saved for it until it loads.
    private var loadFailed = false
    /// This conversation is open and loaded, so `loops` is the truth for it.
    func isLive(_ chat: Int64) -> Bool { chat == settings.selectedChatRowID && !isLoading && !loadFailed }
    private var autoSortTask: Task<Void, Never>?
    private(set) var lastSeenRowID: Int64 = 0
    /// Newest reaction row applied (reactions are separate rows in chat.db).
    private var lastReactionRowID: Int64 = 0
    /// Where each pending message is shown until Claude files it.
    private var provisionalTopic: [Int64: UUID] = [:]
    /// How many filing calls each waiting message has been in without the
    /// AI placing it. After `maxFilingAttempts` it's filed next to its
    /// neighbour instead of being sent again and again.
    @ObservationIgnored private var filingAttempts: [Int64: Int] = [:]
    static let maxFilingAttempts = 3
    /// The thread you last replied in from this app. Your own reply goes
    /// straight into it; replies after it are filed by Claude with this
    /// thread as the likely home, until you reply elsewhere, send from your
    /// phone, or 30 minutes pass.
    private var activeThread: (topicID: UUID, sentText: String, at: Date)?

    var selectedTopic: Topic? {
        guard case .topic(let id)? = sidebarSelection else { return nil }
        return topics.first { $0.id == id }
    }

    func openThread(_ id: UUID) {
        sidebarSelection = .topic(id)
        scrollToken += 1
    }

    var selectedChat: ChatInfo? {
        guard let id = settings.selectedChatRowID else { return nil }
        return chats.first { $0.id == id }
    }

    /// The open conversation's colours (its own hue, or the one you chose).
    var palette: ConversationPalette {
        guard let id = settings.selectedChatRowID else { return ConversationColors.palette(index: 0) }
        return ConversationColors.palette(forChat: id, settings: settings)
    }

    /// The colours for one message's bubble: in a group chat each person
    /// has their own; otherwise the conversation's.
    func palette(for message: ChatMessage) -> ConversationPalette {
        if isGroupChat, !message.isFromMe, !message.handleId.isEmpty {
            return ConversationColors.palette(forHandle: message.handleId)
        }
        return palette
    }

    /// Sending is only supported for 1:1 conversations (one handle).
    /// One-to-one: send to the person. Group: send to the chat itself, which
    /// reaches the whole group.
    var canSend: Bool {
        if isGroupChat { return !(selectedChat?.guid ?? "").isEmpty }
        return !settings.selectedHandleId.isEmpty
    }

    var openLoopCount: Int { loops.filter { $0.status == .open }.count }

    var visibleMessages: [ChatMessage] {
        switch sidebarSelection {
        case .topic(let id)?:
            guard let topic = topics.first(where: { $0.id == id }) else { return messages }
            let ids = Set(topic.messageIds)
            return messages.filter { ids.contains($0.id) }
        default:
            // .all, .loop (loop detail replaces the list; see DetailView), nil
            return messages
        }
    }

    /// Search scope: just the open conversation, or every added one.
    var searchAllConversations = false

    /// Open a search result from any conversation.
    func jumpToMessage(_ message: ChatMessage, inChat chat: Int64) async {
        if chat != settings.selectedChatRowID, let info = chats.first(where: { $0.id == chat }) {
            await selectChat(info)
        }
        if let loaded = messages.first(where: { $0.id == message.id }) { jumpToMessage(loaded) }
    }

    var searchResults: [ChatMessage] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return messages.filter { $0.text.localizedCaseInsensitiveContains(q) }.suffix(200).reversed()
    }

    // MARK: - Lifecycle

    static let noAIMessage = String(localized: "No AI is set up to sort messages yet. Open Settings (gear icon) and pick one.")

    func startup() async {
        if let saved = UserDefaults.standard.dictionary(forKey: "weft.drafts") as? [String: String] {
            drafts = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int64(k).map { ($0, v) } })
        }
        background.onChange = { [weak self] in self?.updateBadge() }
        background.onFiled = { [weak self] chat in self?.reloadSavedLoops(chat) }
        background.conversationName = { [weak self] id in
            self?.chats.first { $0.id == id }.map { ContactNames.shared.shortDisplay($0.participants) } ?? "Messages"
        }
        // Coming back to Weft = you've now seen the open conversation.
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didBecomeActive() }
            }
        }
        await RecommendationStore.shared.refresh()
        settings.migrateProviderModelsOnce()
        await settings.autoPickProviderIfNeeded()
        // After the AI is known: the one-time migration counts already
        // sorted conversations as OK'd for the AI in use.
        settings.migrateLegacyConsentOnce()
        await checkForBetterLocalModel()
        isLoading = true
        defer { isLoading = false }
        notice = nil
        dbMissing = false
        switch await reader.checkAccess() {
        case .ok:
            needsFullDiskAccess = false
            // Names for the picker and title (asks for Contacts once).
            await ContactNames.shared.load()
        case .noPermission:
            // macOS shows its own "Quit & Reopen" prompt when the switch is
            // turned on, so Weft just waits for that.
            needsFullDiskAccess = true
            return
        case .missing:
            dbMissing = true
            return
        }
        reloadAllSavedLoops()
        do {
            chats = try await reader.listChats()
            // Don't announce messages that were already there at launch.
            for id in settings.followedChats {
                if let latest = try? await reader.latestMessageRowID(chatRowID: id) {
                    Notifier.shared.seed(chat: id, through: latest)
                    // A conversation added before Weft tracked "last viewed"
                    // would otherwise count its whole history as new.
                    if settings.lastViewedRowID(chat: id) == 0 {
                        settings.markViewed(chat: id, through: latest)
                    }
                }
            }
        } catch {
            notice = error.localizedDescription
            return
        }
        await refreshLastActivity()
        let rebuildMigratedReminderPreviews = settings.completeNotificationPreviewMigrationOnce()
        if let saved = settings.selectedChatRowID,
           let chat = chats.first(where: { $0.id == saved }) {
            await selectChat(chat)
        } else {
            showChatPicker = true
        }
        if rebuildMigratedReminderPreviews { resyncAllReminders() }
    }

    /// Restart Weft so macOS applies newly granted Full Disk Access.
    func relaunch() {
        let path = Bundle.main.bundlePath
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? proc.run()
        NSApplication.shared.terminate(nil)
    }

    func selectChat(_ chat: ChatInfo) async {
        // Already open and loaded: nothing to do. Reopening it (startup
        // running again, ⌘1–9, a click on the open conversation) used to reset
        // the view to All messages, so a reply typed afterwards went out
        // without its "Re: <topic>" tag.
        if chat.id == settings.selectedChatRowID, !messages.isEmpty { return }
        // Remember the topic you're leaving, for the "Back to …" offer.
        if let leaving = settings.selectedChatRowID, case .topic(let id)? = sidebarSelection {
            lastTopicByChat[leaving] = id
        }
        if let leaving = settings.selectedChatRowID { reloadSavedLoops(leaving) }
        reloadSavedLoops(chat.id)
        failedSends = []
        returnTopicID = lastTopicByChat[chat.id]
        backgroundPhoto = nil
        backgroundIsDark = nil
        loadBackground(for: chat)
        stopPolling()
        startNewSession()
        // Opened something else before this finished loading? Then this
        // load is dropped — it must never show (or save) under the other one.
        let mySession = session
        firstSortRequest = nil
        followUpQueue = []
        settings.selectedChatRowID = chat.id
        if !settings.followedChats.contains(chat.id) { settings.followedChats.append(chat.id) }
        // Zero first: markRead refreshes the Dock badge from both counts.
        openUnread = 0
        background.markRead(chat.id)
        // First-time setup: ask about notifications after the first pick.
        if !settings.notificationsOnboarded { showNotificationSetup = true }
        // For 1:1 chats the single participant is who we send to.
        settings.selectedHandleId = chat.participants
        sidebarSelection = .all
        searchText = ""
        topics = []
        loops = []
        topicsStale = false
        isLoading = true
        loadFailed = false
        defer { if mySession == session { isLoading = false } }
        do {
            let loaded = try await Self.withAttachments(reader.fetchMessages(chatRowID: chat.id).map(Self.labeled), chat: chat.id, reader: reader)
            guard mySession == session else { return }
            messages = loaded
            lastSeenRowID = messages.last?.id ?? 0
            settings.markViewed(chat: chat.id, through: messages.map(\.id).max() ?? 0)
            lastReactionRowID = 0
            await applyNewReactions(chatRowID: chat.id)
            guard mySession == session else { return }
            await checkFailedSends(chatRowID: chat.id)
            guard mySession == session else { return }
            pendingMessageIDs = []
            provisionalTopic = [:]
            filingAttempts = [:]
            summaryFailed = []
            // Restore the saved topics, then file anything that arrived while
            // the app was closed. No saved topics yet -> one full sort.
            // No messages at all: leave the saved topics alone — never
            // "repair" them against nothing.
            if !messages.isEmpty, var cached = SegmentationCache.load(chatId: chat.id), !cached.topics.isEmpty {
                // Only this conversation's messages belong in its topics
                // (repairs files an older version mixed up).
                let repair = Self.dropForeignMessages(&cached, keeping: Set(messages.map(\.id)))
                if repair.changed {
                    try? SegmentationCache.save(cached, chatId: chat.id)
                }
                topics = cached.topics
                loops = cached.loops
                followUpQueue = Set(cached.followUpQueue ?? []).intersection(messages.map(\.id))
                let filed = Set(cached.topics.flatMap(\.messageIds))
                showProvisionally(messages.filter { $0.id > cached.newestRowId && !filed.contains($0.id) })
                let toRefile = Set(repair.refile)
                showProvisionally(messages.filter { toRefile.contains($0.id) })
                fillMissingSummaries()
                if hasWaitingWork { scheduleAutoSort(after: 0) }
            } else if !messages.isEmpty {
                // First time: the consent check (at the AI call) asks first.
                scheduleAutoSort(after: 0)
            }
            scrollToken += 1
            startPolling()
            startHistoryBackfill()
        } catch {
            guard mySession == session else { return }
            // Don't leave the previous conversation's messages showing under
            // this one, and don't sort or save anything until it loads.
            loadFailed = true
            messages = []
            pendingMessageIDs = []
            provisionalTopic = [:]
            showNotice(error.localizedDescription, action: String(localized: "Retry")) { [weak self] in
                guard let self, self.settings.selectedChatRowID == chat.id else { return }
                Task { await self.selectChat(chat) }
            }
        }
    }

    // MARK: - Polling (5s; no FSEvents — simple and robust)

    /// New messages are picked up the moment Messages writes them (file
    /// watch on its database), with a slow poll as a safety net.
    private func startPolling() {
        // Only reset the watching — never the sorting just scheduled for
        // this conversation (that's what used to stop first sorts).
        pollTask?.cancel()
        pollTask = nil
        watcher?.stop()
        watcher = nil
        guard settings.selectedChatRowID != nil else { return }
        watcher = ChatDBWatcher { [weak self] in
            Task { @MainActor in await self?.pollOnce() }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                await self?.pollOnce()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        watcher?.stop()
        watcher = nil
        autoSortTask?.cancel()
        autoSortTask = nil
        backfillTask?.cancel()
        backfillTask = nil
        historyProgress = nil
        historyError = nil
    }

    func pollOnce() async {
        // Something was written to Messages: the order may have changed.
        await refreshLastActivity()
        guard let chatId = settings.selectedChatRowID, !isPolling, !isLoading, !loadFailed else { return }
        let mySession = session
        isPolling = true
        defer { isPolling = false }
        do {
            let known = Set(messages.map(\.id))
            // Other added conversations get checked too (debounced).
            background.schedule(settings: settings) { [weak self] in self?.settings.selectedChatRowID }
            let fresh = try await Self.withAttachments(reader
                .fetchMessages(chatRowID: chatId, after: lastSeenRowID)
                .filter { !known.contains($0.id) }
                .map(Self.labeled), chat: chatId, after: lastSeenRowID, reader: reader)
            // Switched conversations meanwhile: these belong to the old one.
            guard mySession == session else { return }
            if !fresh.isEmpty {
                messages.append(contentsOf: fresh)
                lastSeenRowID = max(lastSeenRowID, fresh.map(\.id).max() ?? 0)
                if NSApp.isActive {
                    settings.markViewed(chat: chatId, through: lastSeenRowID)
                } else {
                    // Not in front: count it and announce it.
                    openUnread += fresh.filter { !$0.isFromMe }.count
                    Notifier.shared.announce(fresh, chat: chatId,
                                             conversationName: selectedChat.map { ContactNames.shared.shortDisplay($0.participants) } ?? "Messages",
                                             settings: settings)
                    updateBadge()
                }
            }
            // Read them in Messages meanwhile? Then they're not new here
            // either: recount from Messages' own read markers.
            if openUnread > 0, !NSApp.isActive,
               let unread = try? await reader.countIncoming(chatRowID: chatId, after: settings.lastViewedRowID(chat: chatId)),
               unread != openUnread, mySession == session {
                openUnread = unread
                updateBadge()
            }
            // Switched conversations during any of these reads? Then the rest
            // must not touch the one that's open now.
            guard mySession == session else { return }
            // Reactions can arrive on their own, after the message they're on.
            await applyNewReactions(chatRowID: chatId)
            guard mySession == session else { return }
            // A failure shows up a while after the message itself, and goes
            // away again if it's re-sent from Messages.
            await checkFailedSends(chatRowID: chatId)
            guard mySession == session else { return }
            guard !fresh.isEmpty else { return }
            let unfiled = fileIntoActiveThread(fresh)
            if !unfiled.isEmpty {
                showProvisionally(unfiled)
                // Your own sent message: file it right away. Incoming
                // messages: short pause so a burst of replies is filed in
                // one call. (A reply that lands mid-filing waits its turn.)
                scheduleAutoSort(after: unfiled.allSatisfy(\.isFromMe) ? 0 : 3)
            } else if !followUpQueue.isEmpty {
                // Only a topic reply of yours: check it for follow-ups,
                // shortly, so the answer it gets can share the same call.
                scheduleAutoSort(after: 3)
            }
        } catch {
            // Polling failures are transient (e.g. DB briefly locked); don't
            // spam the user. The next tick retries.
        }
    }

    // MARK: - Analysis

    /// Full re-sort of the whole conversation. Runs automatically only when a
    /// conversation has no saved topics; otherwise new messages are filed
    /// incrementally by `fileNewMessages()`.
    func analyze() async {
        guard !messages.isEmpty, let myChat = settings.selectedChatRowID, !isAnalyzing, uploadAllowed() else { return }
        isAnalyzing = true
        defer { isAnalyzing = false }
        let mySession = session
        let snapshot = messages
        guard let client = clientForUpload() else {
            if settings.provider == nil { notice = Self.noAIMessage }
            return
        }
        do {
            async let segmented = TopicSegmenter(client: client).segment(messages: snapshot)
            async let detected = Self.capture { try await OpenLoopDetector(client: client).detect(messages: snapshot) }
            let newTopics = try await segmented
            let detection = await detected
            guard mySession == session else { return }   // conversation changed meanwhile
            switch detection {
            case .success(let newLoops):
                let previouslyOpen = loops.filter { $0.status == .open }
                loops = mergeLoops(newLoops)
                await reconcile(previouslyOpen: previouslyOpen, stillDetected: newLoops, client: client, session: mySession)
            case .failure(let error):
                showNotice(String(localized: "Couldn't check follow-ups: \(error.localizedDescription)"), action: String(localized: "Retry")) { [weak self] in
                    Task { await self?.retryFollowUps() }
                }
            }
            guard mySession == session else { return }
            let covered = Set(snapshot.map(\.id))
            topics = newTopics
            // Anything that arrived during the sort is still pending —
            // including your topic replies that were placed directly: their
            // old topic is gone, so they're filed again.
            pendingMessageIDs = pendingMessageIDs.subtracting(covered)
                .union(messages.lazy.filter { !covered.contains($0.id) }.map(\.id))
            provisionalTopic = provisionalTopic.filter { !covered.contains($0.key) }
            showProvisionally(messages.filter { pendingMessageIDs.contains($0.id) })
            sortTopicsByActivity()
            topicsStale = false
            saveCache(chat: myChat, filedThrough: snapshot.map(\.id).max() ?? 0)
        } catch {
            guard mySession == session else { return }
            topicsStale = true
            showNotice(String(localized: "Sorting failed: \(error.localizedDescription)"), action: String(localized: "Retry")) { [weak self] in
                Task { await self?.analyze() }
            }
        }
        if hasWaitingWork { scheduleAutoSort(after: 3) }
        startHistoryBackfill()
    }

    /// Run an async throwing job and keep its error instead of throwing.
    private static func capture<T: Sendable>(_ job: @Sendable () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await job()) } catch { return .failure(error) }
    }

    /// Re-sort: follow-ups that were open before but weren't found again
    /// may have been settled. Ask once and close those that were. Ones you
    /// marked yourself (resolved/dismissed) are never touched.
    private func reconcile(previouslyOpen: [OpenLoop], stillDetected: [OpenLoop], client: LLMClient, session mySession: UUID) async {
        let found = Set(stillDetected.map { $0.title.lowercased() })
        let toCheck = previouslyOpen.filter { !found.contains($0.title.lowercased()) }
        guard !toCheck.isEmpty else { return }
        let earliest = toCheck.compactMap(\.sourceMessageId).min() ?? 0
        let later = messages.filter { $0.id > earliest }
        guard !later.isEmpty,
              let resolved = try? await OpenLoopDetector(client: client).resolvedLater(loops: toCheck, laterMessages: later),
              mySession == session else { return }
        for i in loops.indices where loops[i].status == .open && resolved.contains(loops[i].id) {
            loops[i].status = .resolved
        }
    }

    // MARK: - Per-conversation sorting controls

    func isPaused(_ chat: Int64) -> Bool { settings.pausedChats.contains(chat) }

    /// New messages waiting to be filed, or your topic replies waiting
    /// for a follow-up check.
    var hasWaitingWork: Bool { !pendingMessageIDs.isEmpty || !followUpQueue.isEmpty }

    func setPaused(_ chat: Int64, _ paused: Bool) {
        if paused {
            settings.pausedChats.insert(chat)
            if chat == settings.selectedChatRowID {
                autoSortTask?.cancel()
                backfillTask?.cancel()
                backfillTask = nil
                historyProgress = nil
            }
        } else {
            settings.pausedChats.remove(chat)
            if chat == settings.selectedChatRowID {
                if hasWaitingWork || topics.isEmpty { scheduleAutoSort(after: 0) }
                startHistoryBackfill()
            }
        }
    }

    func setRecentOnly(_ chat: Int64, _ recentOnly: Bool) {
        if recentOnly {
            settings.recentOnlyChats.insert(chat)
            if chat == settings.selectedChatRowID { backfillTask?.cancel(); backfillTask = nil; historyProgress = nil }
        } else {
            settings.recentOnlyChats.remove(chat)
            if chat == settings.selectedChatRowID { startHistoryBackfill() }
        }
    }

    /// "Retry" on the new-messages banner: file them again (not a full re-sort).
    func retryFiling() {
        topicsStale = false
        scheduleAutoSort(after: 0)
    }

    /// What Weft is doing right now, for the queue popover.
    struct QueueItem: Identifiable {
        let id = UUID()
        let conversation: String
        let status: String
        let symbol: String
    }

    var queue: [QueueItem] {
        var items: [QueueItem] = []
        let name = selectedChat.map { ContactNames.shared.shortDisplay($0.participants) } ?? String(localized: "This conversation")
        if let chat = settings.selectedChatRowID {
            if settings.pausedChats.contains(chat) {
                let waiting = pendingMessageIDs.count
                items.append(.init(conversation: name,
                                   status: waiting == 0 ? String(localized: "Sorting paused") : String(localized: "Sorting paused — \(waiting) new waiting"),
                                   symbol: "pause.circle"))
            } else if firstSortRequest != nil {
                items.append(.init(conversation: name, status: String(localized: "Waiting for your OK to sort"), symbol: "hand.raised"))
            } else if isAnalyzing && topics.isEmpty {
                items.append(.init(conversation: name, status: String(localized: "First sort in progress"), symbol: "arrow.triangle.2.circlepath"))
            } else if !pendingMessageIDs.isEmpty {
                items.append(.init(conversation: name, status: String(localized: "Filing ^[\(pendingMessageIDs.count) new message](inflect: true)"), symbol: "tray.and.arrow.down"))
            }
            if let p = historyProgress, p.total > 0 {
                let percent = Int(Double(p.done) / Double(p.total) * 100)
                items.append(.init(conversation: name, status: String(localized: "Sorting older history — \(percent)%"), symbol: "clock.arrow.circlepath"))
            }
            if let err = historyError {
                items.append(.init(conversation: name, status: String(localized: "Older history stopped: \(err)"), symbol: "exclamationmark.triangle"))
            }
        }
        if let busy = background.working, let chat = chats.first(where: { $0.id == busy }) {
            items.append(.init(conversation: ContactNames.shared.shortDisplay(chat.participants), status: String(localized: "Filing new messages in the background"), symbol: "tray.and.arrow.down"))
        }
        for id in settings.followedChats where id != settings.selectedChatRowID && settings.pausedChats.contains(id) {
            if let chat = chats.first(where: { $0.id == id }) {
                items.append(.init(conversation: ContactNames.shared.shortDisplay(chat.participants), status: String(localized: "Sorting paused"), symbol: "pause.circle"))
            }
        }
        return items
    }

    /// "Retry" after the follow-up check failed.
    func retryFollowUps() async {
        guard let myChat = settings.selectedChatRowID, !isAnalyzing, let client = clientForUpload() else { return }
        isAnalyzing = true
        defer { isAnalyzing = false }
        let mySession = session
        do {
            let newLoops = try await OpenLoopDetector(client: client).detect(messages: messages)
            guard mySession == session else { return }
            let previouslyOpen = loops.filter { $0.status == .open }
            loops = mergeLoops(newLoops)
            await reconcile(previouslyOpen: previouslyOpen, stillDetected: newLoops, client: client, session: mySession)
            guard mySession == session else { return }
            notice = nil
            saveCache(chat: myChat, filedThrough: Self.checkpoint(messages: messages, pending: pendingMessageIDs))
        } catch {
            guard mySession == session else { return }
            showNotice(String(localized: "Couldn't check follow-ups: \(error.localizedDescription)"), action: String(localized: "Retry")) { [weak self] in
                Task { await self?.retryFollowUps() }
            }
        }
    }

    /// Conversations you said "Not Now" to (this session): no nagging.
    private var postponed: Set<Int64> = []

    /// THE consent check — every AI call for the open conversation goes
    /// through here. Without your OK for this conversation AND this
    /// destination (local vs. a cloud AI), nothing is sent: Weft asks
    /// instead (unless you just said "Not Now").
    func uploadAllowed() -> Bool {
        guard let chat = settings.selectedChatRowID else { return false }
        if settings.hasConsent(chat) { return true }
        if !postponed.contains(chat), firstSortRequest == nil {
            // Ask even if the conversation list is momentarily out of date.
            firstSortRequest = selectedChat
                ?? ChatInfo(id: chat, participants: settings.selectedHandleId, messageCount: messages.count, lastDate: messages.last?.date, lastSnippet: nil)
        }
        return false
    }

    /// The only way to get an AI client for calls that carry your messages:
    /// no consent for this conversation and destination, no client.
    private func clientForUpload() -> LLMClient? {
        guard uploadAllowed() else { return nil }
        return settings.makeClient()
    }

    /// Consent given: remember it (for this destination) and start.
    func approveFirstSort() {
        guard let chat = firstSortRequest else { return }
        settings.grantConsent(chat.id)
        postponed.remove(chat.id)
        firstSortRequest = nil
        notice = nil
        scheduleAutoSort(after: 0)
        startHistoryBackfill()
    }

    /// "Not now": nothing is sent until you choose Sort.
    func postponeFirstSort() {
        guard let chat = firstSortRequest else { return }
        postponed.insert(chat.id)
        firstSortRequest = nil
        showNotice(String(localized: "This conversation isn't being sorted."), action: String(localized: "Sort…")) { [weak self] in
            self?.postponed.remove(chat.id)
            self?.firstSortRequest = chat
        }
    }

    /// Newest message that can be marked "sorted": never past a message
    /// still waiting to be filed, so nothing is lost if Weft quits.
    static func checkpoint(messages: [ChatMessage], pending: Set<Int64>) -> Int64 {
        let filed = messages.map(\.id).filter { !pending.contains($0) }.max() ?? 0
        guard let firstPending = pending.min() else { return filed }
        return min(filed, firstPending - 1)
    }

    // MARK: - Editing topics by hand (with Undo)

    /// Apply a hand correction, save it, and register Undo/Redo (Edit menu,
    /// ⌘Z / ⇧⌘Z). Later sorting only adds new messages, so corrections
    /// stick — until a full Re-sort Everything.
    func editTopics(_ actionName: String, undoManager: UndoManager?, _ change: ([Topic]) -> [Topic]) {
        guard let chat = settings.selectedChatRowID else { return }
        let before = topics
        let after = change(before)
        guard after != before else { return }
        // Messages you placed by hand are filed: take them out of the
        // waiting list so a sort already in progress can't move them back.
        let placement = { (ts: [Topic]) in Dictionary(ts.flatMap { t in t.messageIds.map { ($0, t.id) } }, uniquingKeysWith: { a, _ in a }) }
        let was = placement(before), now = placement(after)
        let movedByHand = Set(now.compactMap { id, topic in was[id] != topic ? id : nil })
        pendingMessageIDs.subtract(movedByHand)
        for id in movedByHand { provisionalTopic[id] = nil }
        applyEdit(after, chat: chat)
        registerEditUndo(actionName, undoManager: undoManager, chat: chat, target: before, applied: topics)
        fillMissingSummaries()
    }

    /// Topics you made by hand (Move to New Topic, Split) start without a
    /// summary: ask the AI for one, in the same style as the sorted ones.
    /// Your title is kept. Only with your OK for this conversation.
    private var summarizing: Set<UUID> = []
    /// Topics whose summary call failed: not asked again until the
    /// conversation is reopened, so a failing AI isn't called in a loop.
    private var summaryFailed: Set<UUID> = []
    /// Each summary is its own AI call; a few at a time is plenty.
    static let maxConcurrentSummaries = 2
    func fillMissingSummaries() {
        guard let chat = settings.selectedChatRowID, settings.hasConsent(chat),
              !settings.pausedChats.contains(chat) else { return }
        for topic in topics where topic.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !summarizing.contains(topic.id) && !summaryFailed.contains(topic.id) {
            guard summarizing.count < Self.maxConcurrentSummaries else { return }
            summarize(topic.id, chat: chat)
        }
    }

    private func summarize(_ id: UUID, chat: Int64) {
        guard let topic = topics.first(where: { $0.id == id }), var client = clientForUpload() else { return }
        client.effort = "low"
        let ids = Set(topic.messageIds)
        var transcript = ""
        for m in messages.filter({ ids.contains($0.id) }).suffix(40) {
            var text = m.text.replacingOccurrences(of: "\n", with: " ")
            if text.count > 400 { text = String(text.prefix(400)) + "…" }
            transcript += "\(m.speaker): \(text)\n"
        }
        guard !transcript.isEmpty else { return }
        summarizing.insert(id)
        let mySession = session
        let system = """
            You summarize one topic from a chat between a person ("You") and others. Reply with ONE sentence of at most
            25 words saying what was discussed and where it ended up, addressing the person as "You" (e.g. "You chose
            the Ember Mug as a gift and declined a reminder."). Only the sentence: no quotes, no markdown.
            """
        Task { [weak self] in
            let raw = try? await client.complete(systemPrompt: system, userPrompt: "TOPIC: \(topic.title)\n\n" + transcript, purpose: .summary)
            guard let self else { return }
            self.summarizing.remove(id)
            guard mySession == self.session else { return }
            // Next one in line, whatever happened to this one.
            defer { self.fillMissingSummaries() }
            guard let raw else { self.summaryFailed.insert(id); return }
            guard let index = self.topics.firstIndex(where: { $0.id == id }),
                  self.topics[index].summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let sentence = TopicSegmenter.stripFences(raw).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
            guard !sentence.isEmpty else { self.summaryFailed.insert(id); return }
            self.topics[index].summary = String(sentence.prefix(300))
            self.saveCache(chat: chat, filedThrough: Self.checkpoint(messages: self.messages, pending: self.pendingMessageIDs))
        }
    }

    private func applyEdit(_ newTopics: [Topic], chat: Int64) {
        topics = newTopics
        sortTopicsByActivity()
        if case .topic(let id)? = sidebarSelection, !topics.contains(where: { $0.id == id }) {
            sidebarSelection = .all
        }
        saveCache(chat: chat, filedThrough: Self.checkpoint(messages: messages, pending: pendingMessageIDs))
    }

    /// - Parameters:
    ///   - target: what Undo goes back to.
    ///   - applied: the topics right after the edit — anything filed later
    ///     than this is kept where it is when undoing.
    private func registerEditUndo(_ name: String, undoManager: UndoManager?, chat: Int64, target: [Topic], applied: [Topic]) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { vm in
            MainActor.assumeIsolated {
                // Only undo into the conversation the edit was made in.
                guard vm.settings.selectedChatRowID == chat else { return }
                let beforeUndo = vm.topics
                vm.applyEdit(TopicEditor.rebase(target: target, applied: applied, current: beforeUndo), chat: chat)
                vm.registerEditUndo(name, undoManager: undoManager, chat: chat, target: beforeUndo, applied: vm.topics)
            }
        }
        undoManager.setActionName(name)
    }

    // MARK: - Older history

    /// Messages in the open conversation that no thread holds yet (and that
    /// aren't new messages waiting to be filed) — the part of a long
    /// history the first sort couldn't fit.
    private func unsortedHistory() -> [ChatMessage] {
        let filed = Set(topics.flatMap(\.messageIds))
        return messages.filter { !filed.contains($0.id) && !pendingMessageIDs.contains($0.id) }
    }

    /// Sort older history in the background, a chunk at a time, newest
    /// first, into the existing threads (or new ones). New messages always
    /// go first: this waits whenever something new is being filed.
    func startHistoryBackfill() {
        guard settings.sortOlderHistory, backfillTask == nil, !topics.isEmpty,
              let chat = settings.selectedChatRowID, historyError == nil,
              !settings.pausedChats.contains(chat), !settings.recentOnlyChats.contains(chat) else { return }
        let chatAtStart = settings.selectedChatRowID
        backfillTask = Task { [weak self] in
            await self?.runBackfill(chat: chatAtStart)
            self?.backfillTask = nil
            self?.historyProgress = nil
        }
    }

    private func runBackfill(chat: Int64?) async {
        let mySession = session
        historyError = nil
        let total = unsortedHistory().count
        guard total > 0 else {
            await checkHistoryLoops()
            return
        }
        while !Task.isCancelled, mySession == session, settings.sortOlderHistory,
              let c = chat, !settings.pausedChats.contains(c), !settings.recentOnlyChats.contains(c) {
            let remaining = unsortedHistory()
            if remaining.isEmpty {
                await checkHistoryLoops()
                return
            }
            historyProgress = (total - remaining.count, total)
            // New messages first.
            if isAnalyzing || !pendingMessageIDs.isEmpty {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            guard var client = clientForUpload() else { return }
            client.effort = "low"

            // Oldest unsorted messages first, so each chunk can see (and
            // close) the loops raised before it.
            let local = settings.provider?.isLocal ?? false
            let maxCount = local ? 40 : 120
            let maxChars = local ? 8_000 : 40_000
            var chunk: [ChatMessage] = []
            var chars = 0
            for m in remaining {
                let size = min(m.text.count, 2_000) + 40
                if !chunk.isEmpty && (chunk.count >= maxCount || chars + size > maxChars) { break }
                chunk.append(m); chars += size
            }
            guard let firstInChunk = chunk.first, let lastInChunk = chunk.last else { return }

            // Threads nearest in time to this chunk (the oldest ones).
            let candidates = Array(topics.sorted { ($0.messageIds.min() ?? 0) < ($1.messageIds.min() ?? 0) }.prefix(60))
            let titleByID = Dictionary(candidates.flatMap { t in t.messageIds.map { ($0, t.title) } }, uniquingKeysWith: { a, _ in a })
            // Context: the already-sorted messages just before this chunk.
            let context = messages.filter { $0.id < firstInChunk.id && titleByID[$0.id] != nil }.suffix(12)
                .map { ($0, titleByID[$0.id]!) }
            // Loops raised earlier in old history that this chunk might close.
            let historyLoops = loops.filter { $0.status == .open && $0.needsLaterCheck == true }

            isAnalyzing = true
            let result: TopicFiler.Result
            do {
                result = try await TopicFiler(client: client).file(
                    newMessages: chunk, context: Array(context), topics: candidates,
                    openLoops: historyLoops, purpose: .history
                )
            } catch {
                isAnalyzing = false
                historyError = error.localizedDescription
                return
            }
            isAnalyzing = false
            guard !Task.isCancelled, mySession == session else { return }

            let already = Set(topics.flatMap(\.messageIds))
            var placed = 0
            for a in result.assignments {
                let ids = a.messageIds.filter { !already.contains($0) }
                guard !ids.isEmpty else { continue }
                let named = a.topicIndex.map { candidates[$0] }
                if let named, let target = TopicEditor.currentIndex(of: named, in: topics) {
                    topics[target].messageIds.append(contentsOf: ids)
                    topics[target].messageIds.sort()
                    // Only if this chunk holds the thread's newest messages —
                    // old news mustn't overwrite a current summary.
                    if let s = a.updatedSummary, !s.isEmpty,
                       lastInChunk.id >= (topics[target].messageIds.max() ?? 0) {
                        topics[target].summary = s
                    }
                } else {
                    topics.append(Topic(id: UUID(), title: TopicEditor.title(a.newTitle, fallback: named?.title ?? ""),
                                        summary: a.newSummary.isEmpty ? (named?.summary ?? "") : a.newSummary,
                                        messageIds: ids))
                }
                placed += ids.count
            }
            // Anything the AI skipped joins the thread of the message before
            // it (or after, at the very start), so the loop always progresses.
            if placed < chunk.count {
                for m in chunk where !topics.contains(where: { $0.messageIds.contains(m.id) }) {
                    if let target = TopicEditor.neighborTopicIndex(for: m.id, in: topics) {
                        topics[target].messageIds.append(m.id)
                        topics[target].messageIds.sort()
                    }
                }
            }

            // Open loops: close the ones this chunk resolved; add new ones,
            // marked to be checked against the later conversation.
            let resolved = Set(result.resolvedLoopIDs)
            for i in loops.indices where resolved.contains(loops[i].id) {
                loops[i].status = .resolved
                loops[i].needsLaterCheck = nil
            }
            for var loop in result.newLoops where !loops.contains(where: { $0.matches(loop) }) {
                loop.needsLaterCheck = true
                loops.append(loop)
            }

            sortTopicsByActivity()
            if let chat { saveCache(chat: chat, filedThrough: Self.checkpoint(messages: messages, pending: pendingMessageIDs)) }
        }
    }

    /// Loops raised in old history may have been resolved later in the
    /// conversation. One check against the later messages closes those.
    private func checkHistoryLoops() async {
        let chat = settings.selectedChatRowID
        let mySession = session
        let pending = loops.filter { $0.status == .open && $0.needsLaterCheck == true }
        guard !pending.isEmpty, var client = clientForUpload() else { return }
        client.effort = "low"
        let earliest = pending.compactMap(\.sourceMessageId).min() ?? 0
        let later = messages.filter { $0.id > earliest }
        guard !later.isEmpty else { return }
        isAnalyzing = true
        defer { isAnalyzing = false }
        do {
            let resolved = try await OpenLoopDetector(client: client).resolvedLater(loops: pending, laterMessages: later)
            guard mySession == session else { return }
            for i in loops.indices where pending.contains(where: { $0.id == loops[i].id }) {
                if resolved.contains(loops[i].id) { loops[i].status = .resolved }
                loops[i].needsLaterCheck = nil
            }
            if let chat { saveCache(chat: chat, filedThrough: Self.checkpoint(messages: messages, pending: pendingMessageIDs)) }
        } catch {
            guard mySession == session else { return }
            historyError = error.localizedDescription
        }
    }

    /// Settings / sidebar "Retry" after a history-sorting error.
    func retryHistory() {
        historyError = nil
        startHistoryBackfill()
    }

    // MARK: - Better local model

    private static func dismissedKey(_ model: String) -> String { "weft.dismissedModel.\(model)" }

    func checkForBetterLocalModel() async {
        betterLocalModel = nil
        guard settings.provider == .ollama,
              let tier = RecommendationStore.shared.current.recommendedLocalModel(),
              settings.effectiveModel(for: .ollama) != tier.model,
              !UserDefaults.standard.bool(forKey: Self.dismissedKey(tier.model)),
              let installed = await LocalServer.listModels(.ollama),
              !installed.contains(tier.model) else { return }
        betterLocalModel = tier
    }

    func dismissBetterLocalModel() {
        if let model = betterLocalModel?.model {
            UserDefaults.standard.set(true, forKey: Self.dismissedKey(model))
        }
        betterLocalModel = nil
    }

    /// Download the recommended model and switch sorting to it.
    func installBetterLocalModel() async {
        guard let tier = betterLocalModel else { return }
        await localPull.run(model: tier.model)
        if localPull.error == nil {
            settings.setModel(tier.model, for: .ollama)
            betterLocalModel = nil
        }
    }

    // MARK: - Notifications

    func updateBadge() {
        let total = background.unreadCounts.values.reduce(0, +) + openUnread
        Notifier.shared.setBadge(total, enabled: settings.dockBadge)
    }

    /// Read the conversation's photo background (off the main thread; the
    /// image is a few MB). Runs on open and when Weft comes to the front, so a
    /// background changed in Messages shows up.
    func loadBackground(for chat: ChatInfo) {
        let identifier = ConversationBackgrounds.identifier(fromGUID: chat.guid)
        let chatID = chat.id
        Task.detached {
            let image = ConversationBackgrounds.imageURL(forChat: identifier).flatMap { NSImage(contentsOf: $0) }
            let dark = ConversationBackgrounds.isDark(forChat: identifier)
            await MainActor.run { [weak self] in
                guard let self, self.settings.selectedChatRowID == chatID else { return }
                self.backgroundPhoto = image
                self.backgroundIsDark = dark
            }
        }
    }

    private func didBecomeActive() {
        if let open = selectedChat { loadBackground(for: open) }
        guard let chat = settings.selectedChatRowID else { return }
        settings.markViewed(chat: chat, through: lastSeenRowID)
        openUnread = 0
        updateBadge()
    }

    /// A banner or reminder was clicked.
    func openConversation(_ id: Int64, loop: UUID? = nil) async {
        if settings.selectedChatRowID != id, let chat = chats.first(where: { $0.id == id }) { await selectChat(chat) }
        if let loop, loops.contains(where: { $0.id == loop }) { sidebarSelection = .loop(loop) }
    }

    // MARK: - Conversations

    /// Attach photos and files to their messages.
    static func withAttachments(_ messages: [ChatMessage], chat: Int64, after: Int64 = 0, reader: ChatDBReader = .shared) async -> [ChatMessage] {
        let byMessage = (try? await reader.fetchAttachments(chatRowID: chat, after: after)) ?? [:]
        let links = (try? await reader.fetchLinkPreviews(chatRowID: chat, after: after)) ?? [:]
        guard !byMessage.isEmpty || !links.isEmpty else { return messages }
        return messages.map { m in
            var m = m
            m.attachments = byMessage[m.id] ?? []
            m.link = links[m.id]
            return m
        }
    }

    /// Remove topics (and follow-ups) built from messages that aren't in
    /// this conversation. A topic that mixed in another conversation's
    /// messages can't be trusted (its title and summary came from them), so
    /// it's taken apart: its own messages are returned to be sorted again.
    /// Returns whether anything changed, and the messages to re-sort.
    static func dropForeignMessages(_ cached: inout CachedAnalysis, keeping ids: Set<Int64>) -> (changed: Bool, refile: [Int64]) {
        var refile: [Int64] = []
        var changed = false
        cached.topics = cached.topics.filter { t in
            let own = t.messageIds.filter(ids.contains)
            guard own.count != t.messageIds.count else { return true }
            changed = true
            refile += own
            return false
        }
        let loopsBefore = cached.loops.count
        cached.loops.removeAll { loop in loop.sourceMessageId.map { !ids.contains($0) } ?? false }
        if cached.loops.count != loopsBefore { changed = true }
        cached.followUpQueue = cached.followUpQueue?.filter(ids.contains)
        return (changed, refile.sorted())
    }

    /// Right-click → Remove Topic: the topic goes away and its messages are
    /// sorted again into the right topics.
    func removeTopic(_ id: UUID) {
        guard let chat = settings.selectedChatRowID, let topic = topics.first(where: { $0.id == id }) else { return }
        let ids = Set(topic.messageIds)
        for i in ids { provisionalTopic[i] = nil }
        pendingMessageIDs.subtract(ids)
        applyEdit(topics.filter { $0.id != id }, chat: chat)
        refile(messages.filter { ids.contains($0.id) })
    }

    /// Put messages back in the waiting list and sort them again.
    private func refile(_ list: [ChatMessage]) {
        guard !list.isEmpty, let chat = settings.selectedChatRowID else { return }
        showProvisionally(list)
        saveCache(chat: chat, filedThrough: Self.checkpoint(messages: messages, pending: pendingMessageIDs))
        scheduleAutoSort(after: 0)
    }

    /// Open this conversation in Messages. One-to-one conversations open to
    /// that person; for group chats Messages itself opens (there's no
    /// public way to open a specific group).
    func openInMessages(_ chat: ChatInfo? = nil) {
        guard let chat = chat ?? selectedChat else { return }
        let handles = chat.participants.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if handles.count == 1, let handle = handles.first,
           let url = URL(string: (chat.service == "SMS" ? "sms:" : "imessage:") + handle) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Messages.app"),
                                               configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Contact name (or number) on each incoming message, for group chats
    /// and for the AI transcript.
    static func labeled(_ m: ChatMessage) -> ChatMessage {
        var m = m
        m.senderName = BackgroundSorter.senderName(m)
        return m
    }

    /// Refresh the list of all conversations (for the picker).
    func reloadChats() async {
        if let fresh = try? await reader.listChats() { chats = fresh }
    }

    /// Stop following a conversation. Its saved threads are kept, so adding
    /// it back later is instant.
    /// Reorder: put a conversation just before another (dragged onto it), or
    /// one place up or down (right-click → Move Up / Move Down).
    func moveConversation(_ id: Int64, before target: Int64) {
        var ids = settings.followedChats
        guard id != target, let from = ids.firstIndex(of: id) else { return }
        ids.remove(at: from)
        let to = ids.firstIndex(of: target) ?? ids.count
        ids.insert(id, at: to)
        settings.followedChats = ids
    }

    func moveConversation(_ id: Int64, by offset: Int) {
        var ids = settings.followedChats
        guard let from = ids.firstIndex(of: id) else { return }
        let to = min(max(from + offset, 0), ids.count - 1)
        guard to != from else { return }
        ids.remove(at: from)
        ids.insert(id, at: to)
        settings.followedChats = ids
    }

    func removeConversation(_ id: Int64) async {
        settings.followedChats.removeAll { $0 == id }
        // Its topics and follow-ups go too: added back later, it's sorted
        // from scratch like any new conversation.
        SegmentationCache.delete(chatId: id)
        settings.forgetConversation(id)
        drafts[id] = nil
        attachments[id] = nil
        savedLoops[id] = nil
        // Its reminders go too.
        Notifier.shared.syncReminders(loops: [], chat: id, conversationName: "", settings: settings)
        background.markRead(id)
        guard settings.selectedChatRowID == id else { return }
        if let next = followedChats.first {
            await selectChat(next)
        } else {
            stopPolling()
            startNewSession()
            settings.selectedChatRowID = nil
            isLoading = false
            loadFailed = false
            messages = []; topics = []; loops = []
            showChatPicker = true
        }
    }

    private func checkFailedSends(chatRowID: Int64) async {
        let mySession = session
        guard let failed = try? await reader.fetchFailedSends(chatRowID: chatRowID),
              mySession == session, failed != failedSends else { return }
        failedSends = failed
    }

    // MARK: - Reactions

    /// Apply reaction rows newer than the last one seen: each person has at
    /// most one reaction of a kind per message; a removal row takes it back.
    private func applyNewReactions(chatRowID: Int64) async {
        let mySession = session
        guard let events = try? await reader.fetchReactions(chatRowID: chatRowID, after: lastReactionRowID),
              !events.isEmpty, mySession == session else { return }
        lastReactionRowID = events.map(\.rowID).max() ?? lastReactionRowID
        var indexByGuid: [String: Int] = [:]
        for (i, m) in messages.enumerated() where !m.guid.isEmpty { indexByGuid[m.guid] = i }
        for event in events {
            guard let i = indexByGuid[event.targetGuid] else { continue }
            var reactions = messages[i].reactions
            // Match on who reacted, so in a group one person's reaction
            // doesn't replace someone else's.
            if event.isRemoval {
                reactions.removeAll { $0.sender == event.sender && $0.emoji == event.emoji }
            } else {
                // A person's new reaction replaces their previous one.
                reactions.removeAll { $0.sender == event.sender }
                reactions.append(Reaction(emoji: event.emoji, isFromMe: event.isFromMe, sender: event.sender))
            }
            messages[i].reactions = reactions
        }
    }

    // MARK: - Automatic filing

    /// Puts your own reply straight into the thread you sent it from.
    /// Returns the messages that still need Claude to file them (others'
    /// replies are filed with that thread as the likely home).
    private func fileIntoActiveThread(_ fresh: [ChatMessage]) -> [ChatMessage] {
        guard let chatId = settings.selectedChatRowID else { return fresh }
        guard let thread = activeThread,
              Date().timeIntervalSince(thread.at) < 30 * 60,
              let index = topics.firstIndex(where: { $0.id == thread.topicID }) else {
            activeThread = nil
            return fresh
        }
        var unfiled: [ChatMessage] = []
        for (offset, message) in fresh.enumerated() {
            // A message you typed somewhere else (your phone) means the
            // conversation has moved on: let Claude file it and the rest.
            if message.isFromMe && message.text != thread.sentText {
                activeThread = nil
                unfiled.append(contentsOf: fresh[offset...])
                break
            }
            // Your own reply from this thread: its topic is certain, but it
            // still gets a follow-up check.
            if message.isFromMe {
                if !topics[index].messageIds.contains(message.id) {
                    topics[index].messageIds.append(message.id)
                }
                followUpQueue.insert(message.id)
            } else {
                unfiled.append(message)
            }
        }
        sortTopicsByActivity()
        saveCache(chat: chatId, filedThrough: Self.checkpoint(messages: messages, pending: pendingMessageIDs.union(unfiled.map(\.id))))
        return unfiled
    }

    /// Show new messages immediately: in the topic you're looking at, or else
    /// the most recently active topic. Claude then files them properly.
    private func showProvisionally(_ fresh: [ChatMessage]) {
        guard !fresh.isEmpty, !topics.isEmpty else {
            pendingMessageIDs.formUnion(fresh.map(\.id))
            return
        }
        let targetID: UUID
        if case .topic(let id)? = sidebarSelection, topics.contains(where: { $0.id == id }) {
            targetID = id
        } else {
            targetID = topics[0].id // list is kept most-recently-active first
        }
        guard let index = topics.firstIndex(where: { $0.id == targetID }) else { return }
        for message in fresh where !topics[index].messageIds.contains(message.id) {
            topics[index].messageIds.append(message.id)
            provisionalTopic[message.id] = targetID
            pendingMessageIDs.insert(message.id)
        }
    }

    private func scheduleAutoSort(after seconds: Double) {
        autoSortTask?.cancel()
        autoSortTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.autoSort()
        }
    }

    private func autoSort() async {
        // Paused: new messages stay shown but nothing goes to the AI.
        if let chat = settings.selectedChatRowID, settings.pausedChats.contains(chat) { return }
        guard !isAnalyzing else {
            scheduleAutoSort(after: 3)
            return
        }
        if topics.isEmpty {
            await analyze()
        } else {
            await fileNewMessages()
        }
    }

    /// Ask Claude where the pending messages belong, given the existing topics.
    private func fileNewMessages() async {
        // Waiting to be filed, plus topic replies of yours waiting for a
        // follow-up check (their placement is already done and is ignored).
        let allPending = messages.filter { pendingMessageIDs.contains($0.id) || followUpQueue.contains($0.id) }
        guard !allPending.isEmpty, let myChat = settings.selectedChatRowID, uploadAllowed() else { return }
        // Oldest first, and no more than this AI can take in one call —
        // the rest wait for the next pass.
        let batch = Self.batch(allPending, local: settings.provider?.isLocal ?? false)
        ActivityLog.write("filing: open chat \(myChat), \(batch.count) new")
        isAnalyzing = true
        defer { isAnalyzing = false }
        let mySession = session

        let batchIDs = Set(batch.map(\.id))
        // Topics as they are without the provisional placements.
        var base = topics.map { topic -> Topic in
            var t = topic
            t.messageIds.removeAll { pendingMessageIDs.contains($0) }
            return t
        }.filter { !$0.messageIds.isEmpty }
        let candidates = Array(base.prefix(60))
        let titleByMessage = Dictionary(
            candidates.flatMap { t in t.messageIds.map { ($0, t.title) } },
            uniquingKeysWith: { first, _ in first }
        )
        let firstNew = batch.first!.id
        let context = messages
            .filter { $0.id < firstNew && !pendingMessageIDs.contains($0.id) }
            .suffix(12)
            .map { ($0, titleByMessage[$0.id] ?? "unsorted") }
        let openLoops = loops.filter { $0.status == .open }
        // Just replied in a thread? Point Claude at it (it can still pick another).
        var preferred: Int?
        if let thread = activeThread, Date().timeIntervalSince(thread.at) < 30 * 60 {
            preferred = candidates.firstIndex(where: { $0.id == thread.topicID })
        }

        // Filing is a simple job: low reasoning keeps it to a few seconds.
        guard var client = clientForUpload() else {
            if settings.provider == nil { notice = Self.noAIMessage }
            return
        }
        client.effort = "low"
        do {
            let result = try await TopicFiler(client: client).file(
                newMessages: batch,
                context: Array(context),
                topics: candidates,
                openLoops: openLoops,
                preferredTopic: preferred
            )
            guard mySession == session else { return }   // conversation changed meanwhile
            // Rebuild from the topics as they are now (others may have been
            // filed while we waited), minus provisional placements.
            base = topics.map { topic -> Topic in
                var t = topic
                t.messageIds.removeAll { pendingMessageIDs.contains($0) }
                return t
            }.filter { !$0.messageIds.isEmpty }
            var filed = Set<Int64>()
            for a in result.assignments {
                // Only messages still waiting: one you moved by hand while
                // this was running stays where you put it.
                let stillWaiting = a.messageIds.filter { pendingMessageIDs.contains($0) }
                guard !stillWaiting.isEmpty else { continue }
                // The named topic may have been merged away meanwhile:
                // follow it to where its messages are now.
                let named = a.topicIndex.map { candidates[$0] }
                if let named, let target = TopicEditor.currentIndex(of: named, in: base) {
                    base[target].messageIds.append(contentsOf: stillWaiting)
                    if let s = a.updatedSummary, !s.isEmpty { base[target].summary = s }
                } else {
                    base.append(Topic(id: UUID(), title: TopicEditor.title(a.newTitle, fallback: named?.title ?? ""),
                                      summary: a.newSummary.isEmpty ? (named?.summary ?? "") : a.newSummary,
                                      messageIds: stillWaiting))
                }
                filed.formUnion(stillWaiting)
            }
            // Skipped again (a lone photo, a bare emoji…)? After a few
            // tries it joins the topic of the message before it, so the
            // same batch isn't sent to the AI every few seconds for ever.
            var forced = Set<Int64>()
            for id in batchIDs.sorted() where !filed.contains(id) && pendingMessageIDs.contains(id) {
                let attempts = (filingAttempts[id] ?? 0) + 1
                filingAttempts[id] = attempts
                guard attempts >= Self.maxFilingAttempts else { continue }
                if let target = TopicEditor.neighborTopicIndex(for: id, in: base) {
                    base[target].messageIds.append(id)
                } else {
                    base.append(Topic(id: UUID(), title: TopicEditor.title("", fallback: ""), summary: "", messageIds: [id]))
                }
                forced.insert(id)
            }
            for id in filed.union(forced) { filingAttempts[id] = nil }
            for i in base.indices { base[i].messageIds.sort() }
            followUpQueue.subtract(batchIDs)

            // Loops: add new ones, close the ones these messages resolved.
            loops = mergeLoops(result.newLoops)
            let resolved = Set(result.resolvedLoopIDs)
            for i in loops.indices where loops[i].status == .open && resolved.contains(loops[i].id) {
                loops[i].status = .resolved
            }

            // Messages Claude skipped, or that arrived during the call, stay
            // where they're shown and get another pass.
            let stillPending = pendingMessageIDs.subtracting(filed).subtracting(forced)
            topics = base
            pendingMessageIDs = []
            let provisional = provisionalTopic
            provisionalTopic = [:]
            for id in stillPending.sorted() {
                guard let message = messages.first(where: { $0.id == id }) else { continue }
                if let topicID = provisional[id], let index = topics.firstIndex(where: { $0.id == topicID }) {
                    topics[index].messageIds.append(id)
                    provisionalTopic[id] = topicID
                    pendingMessageIDs.insert(id)
                } else {
                    sortTopicsByActivity()
                    showProvisionally([message])
                }
            }
            sortTopicsByActivity()
            topicsStale = false
            saveCache(chat: myChat, filedThrough: Self.checkpoint(messages: messages, pending: pendingMessageIDs))
            if hasWaitingWork {
                // More waiting (a later batch, skipped, or replies still to
                // check for follow-ups): go again.
                scheduleAutoSort(after: stillPending.isDisjoint(with: batchIDs) ? 0 : 3)
            }
        } catch {
            guard mySession == session else { return }
            topicsStale = true
            showNotice(String(localized: "Couldn't sort new messages: \(error.localizedDescription)"), action: String(localized: "Retry")) { [weak self] in
                self?.scheduleAutoSort(after: 0)
            }
        }
    }

    /// The oldest pending messages that fit one AI call.
    static func batch(_ pending: [ChatMessage], local: Bool) -> [ChatMessage] {
        let maxCount = local ? 40 : 120
        let maxChars = local ? 8_000 : 40_000
        var out: [ChatMessage] = []
        var chars = 0
        for m in pending {
            let size = min(m.text.count, 2_000) + 40
            if !out.isEmpty && (out.count >= maxCount || chars + size > maxChars) { break }
            out.append(m); chars += size
        }
        return out
    }

    /// Most recently active topic first (Mail-style).
    private func sortTopicsByActivity() {
        topics.sort { ($0.messageIds.max() ?? 0) > ($1.messageIds.max() ?? 0) }
    }

    private func saveCache(chat chatId: Int64, filedThrough: Int64) {
        // Don't save provisional placements — they get re-filed on next launch.
        let saved = topics.map { topic -> Topic in
            var t = topic
            t.messageIds.removeAll { pendingMessageIDs.contains($0) }
            return t
        }.filter { !$0.messageIds.isEmpty }
        try? SegmentationCache.save(
            CachedAnalysis(
                messageCount: messages.count,
                newestRowId: min(filedThrough, Self.checkpoint(messages: messages, pending: pendingMessageIDs)),
                generatedAt: Date(),
                topics: saved,
                loops: loops,
                followUpQueue: followUpQueue.sorted()
            ),
            chatId: chatId
        )
        if chatId == settings.selectedChatRowID { syncReminders() }
    }

    /// Merge freshly detected loops with stored ones, preserving the user's
    /// resolved/dismissed decisions (matched case-insensitively by title).
    func mergeLoops(_ detected: [OpenLoop]) -> [OpenLoop] {
        var merged = loops // keep resolved/dismissed history
        for loop in detected {
            let exists = merged.contains { $0.matches(loop) }
            if !exists { merged.append(loop) }
        }
        return merged
    }

    func setLoopStatus(_ loop: OpenLoop, _ status: LoopStatus) {
        updateLoop(loop.id) { $0.status = status }
    }

    /// Change one follow-up (owner, due date, snooze…), save, and refresh
    /// its reminder.
    func updateLoop(_ id: UUID, _ change: (inout OpenLoop) -> Void) {
        guard let index = loops.firstIndex(where: { $0.id == id }) else { return }
        change(&loops[index])
        persistLoops()
    }

    /// Snooze presets: later today (+3h), tomorrow 9:00, next week 9:00.
    func snooze(_ loop: OpenLoop, until date: Date) {
        updateLoop(loop.id) { $0.snoozedUntil = date }
        if sidebarSelection == .loop(loop.id) { sidebarSelection = .all }
    }

    /// Notification settings changed (allow / hide text / sound): rebuild
    /// or cancel every conversation's scheduled reminders, not just this one.
    func resyncAllReminders() {
        // Reminders from conversations you've since removed: cancel them.
        Notifier.shared.removeReminders(exceptChats: Set(settings.followedChats))
        for chat in settings.followedChats {
            let cachedLoops = SegmentationCache.load(chatId: chat)?.loops ?? []
            let chatLoops = chat == settings.selectedChatRowID && !loops.isEmpty ? loops : cachedLoops
            let name = chats.first { $0.id == chat }.map { ContactNames.shared.shortDisplay($0.participants) } ?? "Weft"
            Notifier.shared.syncReminders(loops: chatLoops, chat: chat, conversationName: name, settings: settings)
        }
    }

    /// Keep this conversation's reminder notifications in step with its
    /// follow-ups (due dates and snoozes in the future, open ones only).
    func syncReminders() {
        guard let chat = settings.selectedChatRowID else { return }
        let name = selectedChat.map { ContactNames.shared.shortDisplay($0.participants) } ?? "Weft"
        Notifier.shared.syncReminders(loops: loops, chat: chat, conversationName: name, settings: settings)
    }

    private func persistLoops() {
        guard let chatId = settings.selectedChatRowID else { return }
        let cached = SegmentationCache.load(chatId: chatId)
        let analysis = CachedAnalysis(
            messageCount: cached?.messageCount ?? messages.count,
            newestRowId: cached?.newestRowId ?? lastSeenRowID,
            generatedAt: cached?.generatedAt ?? Date(),
            topics: cached?.topics ?? topics,
            loops: loops,
            followUpQueue: followUpQueue.sorted()
        )
        try? SegmentationCache.save(analysis, chatId: chatId)
        syncReminders()
    }

    // MARK: - Sending

    /// Files waiting to be sent, per conversation (+ button or drag & drop).
    /// Like drafts, they stay with their conversation when you switch.
    private var attachments: [Int64: [URL]] = [:]
    var pendingAttachments: [URL] {
        get { settings.selectedChatRowID.flatMap { attachments[$0] } ?? [] }
        set { if let id = settings.selectedChatRowID { attachments[id] = newValue.isEmpty ? nil : newValue } }
    }

    func addAttachments(_ urls: [URL]) {
        for url in urls where url.isFileURL && !pendingAttachments.contains(url) {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            pendingAttachments.append(url)
        }
    }

    /// One reply, fixed at the moment you pressed Return: what it says and
    /// who it goes to. Opening another conversation can't change it.
    private struct OutgoingReply {
        enum Destination {
            case person(String)
            case group(guid: String, service: String)
        }
        let chat: Int64?
        let session: UUID
        let destination: Destination
        let text: String
        let files: [URL]
        /// The thread you were in before, put back if nothing goes out.
        let previousThread: (topicID: UUID, sentText: String, at: Date)?
    }

    /// Return pressed: takes the draft and its files as they are right now,
    /// empties the reply box and sends. If the text doesn't go out it's put
    /// back in that conversation's draft, ahead of anything typed since.
    /// Returns nil (and leaves the draft alone) if it can't be sent now.
    @discardableResult
    func submitDraft() -> Task<Void, Never>? {
        let text = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let reply = beginReply(text) else { return nil }
        currentDraft = ""
        return Task {
            guard await !deliver(reply), !text.isEmpty, let chat = reply.chat,
                  settings.followedChats.contains(chat) else { return }
            let existing = drafts[chat] ?? ""
            drafts[chat] = existing.isEmpty ? text : text + "\n\n" + existing
        }
    }

    /// Sends the text (if any), then any waiting files. Returns false if
    /// nothing was sent.
    @discardableResult
    func send(_ text: String) async -> Bool {
        guard let reply = beginReply(text) else { return false }
        return await deliver(reply)
    }

    /// Fixes the reply's text, files and recipient, and marks a send as
    /// running. Every reply it returns must go to `deliver`.
    private func beginReply(_ text: String) -> OutgoingReply? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = pendingAttachments
        guard !trimmed.isEmpty || !files.isEmpty, canSend, !isSending else { return nil }
        let destination: OutgoingReply.Destination
        if isGroupChat {
            guard let group = selectedChat, !group.guid.isEmpty else { return nil }
            destination = .group(guid: group.guid, service: group.service)
        } else {
            destination = .person(settings.selectedHandleId)
        }
        isSending = true
        returnTopicID = nil
        let previousThread = activeThread
        // Replying inside a thread: tell the other side which subject this is, and
        // keep this message and the replies to it in the thread.
        if let topic = selectedTopic, !trimmed.isEmpty {
            if let chat = settings.selectedChatRowID, settings.prefixesReplies(chat: chat) {
                trimmed = String(localized: "Re: \(topic.title) — \(trimmed)", comment: "A reply sent from inside a topic: topic title, then the message")
            }
            noteReplySent(inTopic: topic.id, text: trimmed)
        } else {
            activeThread = nil
        }
        return OutgoingReply(chat: settings.selectedChatRowID, session: session, destination: destination,
                             text: trimmed, files: files, previousThread: previousThread)
    }

    /// Returns false if nothing was sent. Once the text is out this is true
    /// even if a file then fails, so the text is never offered (and sent)
    /// a second time; the unsent files stay waiting.
    private func deliver(_ reply: OutgoingReply) async -> Bool {
        defer { isSending = false }
        let destination = reply.destination
        // osascript is synchronous: run it off the UI and off the
        // concurrency pool.
        func send(_ payload: MessageSender.Payload) async throws {
            try await BlockingWork.run {
                switch destination {
                case .person(let handle): try MessageSender.send(payload, to: handle)
                case .group(let guid, let service): try MessageSender.send(payload, toChat: guid, service: service)
                }
            }
        }
        var sentAnything = false
        var current: URL?
        do {
            // Get every file ready first: if one is missing, nothing goes.
            let files = reply.files
            let staged = try await BlockingWork.run { try files.map(MessageSender.stage) }
            if !reply.text.isEmpty {
                try await send(.text(reply.text))
                sentAnything = true
            }
            for (file, copy) in zip(files, staged) {
                current = file
                try await send(.file(copy))
                sentAnything = true
                if let chat = reply.chat {
                    let left = (attachments[chat] ?? []).filter { $0 != file }
                    attachments[chat] = left.isEmpty ? nil : left
                }
            }
            MessageSender.clearOldStagedFiles()
        } catch {
            if sentAnything, let current {
                let name = current.lastPathComponent
                notice = reply.text.isEmpty
                    ? String(localized: "“\(name)” wasn't sent: \(error.localizedDescription)")
                    : String(localized: "Your message was sent, but “\(name)” wasn't: \(error.localizedDescription)")
            } else {
                notice = error.localizedDescription
                if reply.session == session { activeThread = reply.previousThread }
            }
        }
        guard sentAnything else { return false }
        await pollOnce() // pick up our own message quickly
        if reply.session == session { scrollToken += 1 }
        return true
    }

    /// You replied inside a topic: that reply and the answers to it go
    /// straight into the topic for a while.
    func noteReplySent(inTopic topic: UUID, text: String) {
        activeThread = (topic, text, Date())
    }

    // MARK: - Search / navigation helpers

    func jumpToMessage(_ message: ChatMessage) {
        if let topic = topics.first(where: { $0.messageIds.contains(message.id) }) {
            sidebarSelection = .topic(topic.id)
        } else {
            sidebarSelection = .all
        }
        searchText = ""
        jumpToMessageID = message.id
    }

    func topicTitle(for message: ChatMessage) -> String? {
        topics.first(where: { $0.messageIds.contains(message.id) })?.title
    }

    func isFirstOfDay(_ index: Int, in list: [ChatMessage]) -> Bool {
        guard index >= 0, index < list.count else { return false }
        if index == 0 { return true }
        let calendar = Calendar.current
        return !calendar.isDate(list[index].date, inSameDayAs: list[index - 1].date)
    }

    func dismissNotice() { notice = nil; noticeAction = nil }
}
