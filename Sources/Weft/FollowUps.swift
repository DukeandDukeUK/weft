import Foundation

// MARK: - FollowUpItem

/// A follow-up and the conversation it's from, for the all-conversations list.
struct FollowUpItem: Identifiable, Hashable {
    let chat: Int64
    let loop: OpenLoop
    var id: UUID { loop.id }
}

enum FollowUpFilter: CaseIterable, Hashable {
    case all, owed, waiting, dueSoon

    var label: String {
        switch self {
        case .all: return String(localized: "All", comment: "Follow-ups filter")
        case .owed: return String(localized: "Owed by me")
        case .waiting: return String(localized: "Waiting on them")
        case .dueSoon: return String(localized: "Due soon", comment: "Follow-ups filter: overdue, or due within a week")
        }
    }

    /// Due soon: overdue, or due within the next seven days.
    func includes(_ loop: OpenLoop, now: Date = Date()) -> Bool {
        switch self {
        case .all: return true
        case .owed: return loop.owner == .me
        case .waiting: return loop.owner != .me
        case .dueSoon: return loop.dueDate.map { $0 < now.addingTimeInterval(7 * 86_400) } ?? false
        }
    }
}

enum FollowUps {
    /// Open ones that match, soonest due first, then newest.
    static func list(_ items: [FollowUpItem], filter: FollowUpFilter, snoozed: Bool = false, now: Date = Date()) -> [FollowUpItem] {
        items
            .filter { $0.loop.status == .open && $0.loop.isSnoozed(at: now) == snoozed && filter.includes($0.loop, now: now) }
            .sorted { a, b in
                let x = a.loop.dueDate ?? .distantFuture, y = b.loop.dueDate ?? .distantFuture
                return x != y ? x < y : a.loop.createdDate > b.loop.createdDate
            }
    }
}

extension OpenLoop {
    /// "Due Fri, Dec 18", "Overdue · Dec 3"; says so when the AI suggested
    /// the date and you haven't confirmed it.
    func dueText(at now: Date = Date()) -> String? {
        guard status == .open, let dueDate else { return nil }
        let text = isOverdue(at: now)
            ? String(localized: "Overdue · \(dueDate.formatted(.dateTime.month(.abbreviated).day()))")
            : String(localized: "Due \(dueDate.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))")
        return dueIsSuggested == true ? String(localized: "\(text) (suggested)", comment: "A due date the AI suggested, e.g. 'Due Fri, Dec 18 (suggested)'") : text
    }
}

// MARK: - Follow-ups of every conversation

extension WeftViewModel {
    /// One conversation's follow-ups: live for the open one, as saved for
    /// the others (and while the open one is still loading).
    func followUps(in chat: Int64) -> [OpenLoop] {
        isLive(chat) ? loops : (savedLoops[chat] ?? [])
    }

    /// Every added conversation's follow-ups.
    var allFollowUps: [FollowUpItem] {
        settings.followedChats.flatMap { chat in followUps(in: chat).map { FollowUpItem(chat: chat, loop: $0) } }
    }

    func reloadSavedLoops(_ chat: Int64) {
        savedLoops[chat] = SegmentationCache.load(chatId: chat)?.loops ?? []
    }

    func reloadAllSavedLoops() {
        savedLoops = [:]
        for chat in settings.followedChats { reloadSavedLoops(chat) }
    }

    /// Change a follow-up in any conversation, with Undo (⌘Z). Returns a
    /// closure that takes the change back, or nil if nothing changed.
    @discardableResult
    func changeFollowUp(_ item: FollowUpItem, _ actionName: String, undoManager: UndoManager?,
                        _ change: (inout OpenLoop) -> Void) -> (() -> Void)? {
        guard let before = followUps(in: item.chat).first(where: { $0.id == item.loop.id }) else { return nil }
        var after = before
        change(&after)
        guard after != before, replaceFollowUp(before, with: after, in: item.chat) else { return nil }
        registerFollowUpUndo(actionName, undoManager, chat: item.chat, restore: before, current: after)
        return { [weak self] in self?.replaceFollowUp(after, with: before, in: item.chat) }
    }

    private func registerFollowUpUndo(_ name: String, _ undoManager: UndoManager?, chat: Int64, restore: OpenLoop, current: OpenLoop) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { vm in
            MainActor.assumeIsolated {
                guard vm.replaceFollowUp(current, with: restore, in: chat) else { return }
                vm.registerFollowUpUndo(name, undoManager, chat: chat, restore: current, current: restore)
            }
        }
        undoManager.setActionName(name)
    }

    /// Only if it's still as expected: an undo never overwrites something
    /// that changed since.
    @discardableResult
    private func replaceFollowUp(_ expected: OpenLoop, with new: OpenLoop, in chat: Int64) -> Bool {
        if isLive(chat) {
            guard loops.contains(expected) else { return false }
            updateLoop(expected.id) { $0 = new }
            return true
        }
        // Not open: change its saved file. A background sort running right
        // now notices the edit and starts over from it.
        guard settings.followedChats.contains(chat), var saved = SegmentationCache.load(chatId: chat),
              let i = saved.loops.firstIndex(of: expected) else {
            reloadSavedLoops(chat)
            return false
        }
        saved.loops[i] = new
        do {
            try SegmentationCache.save(saved, chatId: chat)
        } catch {
            notice = error.localizedDescription
            return false
        }
        savedLoops[chat] = saved.loops
        Notifier.shared.syncReminders(loops: saved.loops, chat: chat, conversationName: conversationName(chat), settings: settings)
        return true
    }

    func conversationName(_ chat: Int64) -> String {
        chats.first { $0.id == chat }.map { ContactNames.shared.shortDisplay($0.participants) } ?? String(localized: "Conversation")
    }

    /// The message a follow-up came from, with a few around it.
    func excerpt(for item: FollowUpItem) async throws -> [ChatMessage] {
        guard let id = item.loop.sourceMessageId else { return [] }
        let upTo = try await reader.fetchMessages(chatRowID: item.chat, upTo: id, newest: 3)
        guard upTo.contains(where: { $0.id == id }) else { return [] }
        let after = try await reader.fetchMessages(chatRowID: item.chat, after: id, oldest: 2)
        return (upTo + after).map(Self.labeled)
    }

    /// Open the conversation at the message a follow-up came from (or at
    /// the follow-up itself, when that message is gone).
    func showSource(of item: FollowUpItem) async {
        if settings.selectedChatRowID != item.chat || messages.isEmpty {
            guard let chat = chats.first(where: { $0.id == item.chat }) else { return }
            await selectChat(chat)
        }
        // Opened something else while it was loading? Leave that alone.
        guard settings.selectedChatRowID == item.chat else { return }
        if let message = messages.first(where: { $0.id == item.loop.sourceMessageId }) {
            jumpToMessage(message)
        } else if loops.contains(where: { $0.id == item.loop.id }) {
            sidebarSelection = .loop(item.loop.id)
        }
    }
}
