import SwiftUI

// MARK: - FollowUpsView

/// What's open across every added conversation, in one list.
struct FollowUpsView: View {
    @Bindable var viewModel: WeftViewModel
    @Environment(\.undoManager) private var undoManager
    @State private var filter: FollowUpFilter = .all
    @State private var showSnoozed = false
    /// The one whose message is shown in place.
    @State private var expanded: UUID?
    /// "Marked done" with its Undo, until the next change.
    @State private var lastChange: (text: String, undo: () -> Void)?

    var body: some View {
        // Re-checks once a minute so snoozes end and dates turn overdue on time.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let items = viewModel.allFollowUps
            let shown = FollowUps.list(items, filter: filter, now: now)
            let snoozed = FollowUps.list(items, filter: filter, snoozed: true, now: now)
            VStack(spacing: 0) {
                header
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if shown.isEmpty {
                            Text(filter == .all ? String(localized: "Nothing outstanding.") : String(localized: "Nothing here."))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 40)
                        }
                        ForEach(shown) { row($0, now: now) }
                        if !snoozed.isEmpty {
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) { showSnoozed.toggle() }
                            } label: {
                                Label(String(localized: "Snoozed (\(snoozed.count))"),
                                      systemImage: showSnoozed ? "chevron.down" : "chevron.right")
                                    .scaledFont(.callout)
                                    .foregroundStyle(.secondary)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 6)
                            if showSnoozed { ForEach(snoozed) { row($0, now: now) } }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: WeftStyle.readableWidth)
                    .frame(maxWidth: .infinity)
                }
                .hideSystemTopSeparator()
                if let lastChange {
                    HStack(spacing: 10) {
                        Text(lastChange.text).scaledFont(.callout).lineLimit(1)
                        Button("Undo") {
                            lastChange.undo()
                            self.lastChange = nil
                        }
                        .glassButton()
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .glassSurface(Capsule())
                    .padding(12)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("All Follow-ups").scaledFont(.title3, weight: .semibold)
            Picker("Show", selection: $filter) {
                ForEach(FollowUpFilter.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460, alignment: .leading)
            if let notice = viewModel.notice {
                NoticeBanner(text: notice) { viewModel.dismissNotice() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: WeftStyle.readableWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
        .background(SidebarMaterial().ignoresSafeArea(edges: .horizontal))
    }

    private func change(_ item: FollowUpItem, _ name: String, saying text: String, _ edit: (inout OpenLoop) -> Void) {
        if let undo = viewModel.changeFollowUp(item, name, undoManager: undoManager, edit) {
            lastChange = (text, undo)
        }
    }

    private func row(_ item: FollowUpItem, now: Date) -> some View {
        let loop = item.loop
        let palette = ConversationColors.palette(forChat: item.chat, settings: viewModel.settings)
        let isOpen = expanded == item.id
        return HStack(alignment: .top, spacing: 10) {
            ThreadBar(color: palette.tint)
            VStack(alignment: .leading, spacing: 6) {
                // Click the text to see the message it came from.
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded = isOpen ? nil : item.id }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(viewModel.conversationName(item.chat))
                                .fontWeight(.semibold)
                                .foregroundStyle(palette.tint)
                            Text(verbatim: "·").foregroundStyle(.tertiary)
                            Text((loop.owner ?? .them).label).foregroundStyle(.secondary)
                        }
                        .scaledFont(.caption)
                        .lineLimit(1)
                        Text(loop.title).scaledFont(.body, weight: .semibold)
                        if !loop.detail.isEmpty {
                            Text(loop.detail)
                                .scaledFont(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(isOpen ? nil : 2)
                        }
                        if let due = loop.dueText(at: now) {
                            Text(due)
                                .scaledFont(.caption)
                                .foregroundStyle(loop.isOverdue(at: now) ? Color.red : Color.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Show the message this came from"))
                .accessibilityValue(isOpen ? "expanded" : "collapsed")
                if isOpen {
                    FollowUpExcerpt(viewModel: viewModel, item: item)
                }
                HStack(spacing: 8) {
                    Button("Done", systemImage: "checkmark") {
                        change(item, String(localized: "Mark Follow-up Done", comment: "Undo menu"),
                               saying: String(localized: "Marked done: \(loop.title)")) { $0.status = .resolved }
                    }
                    if loop.isSnoozed(at: now) {
                        Button("Unsnooze", systemImage: "moon.zzz") {
                            change(item, String(localized: "Unsnooze Follow-up", comment: "Undo menu"),
                                   saying: String(localized: "Back on the list: \(loop.title)")) { $0.snoozedUntil = nil }
                        }
                    } else {
                        Menu {
                            SnoozeOptions { date in
                                change(item, String(localized: "Snooze Follow-up", comment: "Undo menu"),
                                       saying: String(localized: "Snoozed: \(loop.title)")) { $0.snoozedUntil = date }
                            }
                        } label: {
                            Label("Snooze", systemImage: "moon.zzz")
                        }
                        .fixedSize()
                    }
                    if loop.dueDate != nil, loop.dueIsSuggested == true {
                        Button("Keep Date", systemImage: "calendar.badge.checkmark") {
                            change(item, String(localized: "Keep Suggested Date", comment: "Undo menu"),
                                   saying: String(localized: "Date kept: \(loop.title)")) { $0.dueIsSuggested = nil }
                        }
                        .help(String(localized: "The AI suggested this date from the message. Keep it if it's right."))
                    }
                    Spacer(minLength: 0)
                    Button("Go to Message", systemImage: "text.bubble") {
                        Task { await viewModel.showSource(of: item) }
                    }
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.08)))
    }
}

/// The message a follow-up came from, with a few before and after.
private struct FollowUpExcerpt: View {
    let viewModel: WeftViewModel
    let item: FollowUpItem
    @State private var messages: [ChatMessage]?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let failure {
                Text(failure).foregroundStyle(.secondary)
            } else if let messages {
                if messages.isEmpty {
                    Text("The message this came from isn't available.").foregroundStyle(.secondary)
                }
                ForEach(messages) { message in
                    let isSource = message.id == item.loop.sourceMessageId
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(message.displaySpeaker).fontWeight(.semibold)
                            Text(message.date.formatted(date: .abbreviated, time: .shortened))
                        }
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        Text(message.text)
                            .lineLimit(isSource ? nil : 3)
                            .foregroundStyle(isSource ? .primary : .secondary)
                            .textSelection(.enabled)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .scaledFont(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: item.id) {
            do { messages = try await viewModel.excerpt(for: item) } catch { failure = error.localizedDescription }
        }
    }
}

/// Later today, tomorrow morning, next week.
struct SnoozeOptions: View {
    let pick: (Date) -> Void

    var body: some View {
        Button("Later Today (3 hours)") { pick(Date().addingTimeInterval(3 * 3600)) }
        Button("Tomorrow Morning") { pick(Self.morning(inDays: 1)) }
        Button("Next Week") { pick(Self.morning(inDays: 7)) }
    }

    static func morning(inDays days: Int) -> Date {
        let cal = Calendar.current
        return cal.date(bySettingHour: 9, minute: 0, second: 0, of: cal.date(byAdding: .day, value: days, to: Date())!)!
    }
}
