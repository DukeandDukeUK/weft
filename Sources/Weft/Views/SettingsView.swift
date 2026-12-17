import SwiftUI

// MARK: - SettingsView

struct SettingsView: View {
    @Bindable var viewModel: WeftViewModel
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var fdaOK: Bool?
    @State private var automationOK: Bool?

    var body: some View {
        Form {
            Section("Conversation") {
                LabeledContent("Conversation") {
                    Text(viewModel.settings.selectedHandleId.isEmpty
                        ? String(localized: "None chosen")
                        : ContactNames.shared.display(viewModel.settings.selectedHandleId))
                    .lineLimit(1)
                }
                Button("Choose conversation…") {
                    dismiss()
                    // Let the settings sheet finish dismissing before presenting the picker.
                    DispatchQueue.main.async { viewModel.showChatPicker = true }
                }
                Picker("Order in the sidebar", selection: Bindable(viewModel.settings).sortConversationsByRecent) {
                    Text("My order").tag(false)
                    Text("Most recent first").tag(true)
                }
                .onChange(of: viewModel.settings.sortConversationsByRecent) { _, _ in
                    Task { await viewModel.refreshLastActivity() }
                }
                Text("My order: drag conversations, or right-click → Move Up / Move Down. Most recent first: the conversation with the newest message moves to the top, like in Messages, and ⌘1–⌘9 follow that order.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Topics") {
                Toggle("Start topic replies with “Re: <topic> —”", isOn: Bindable(viewModel.settings).prefixThreadReplies)
                Text("Other participants see one long chat. The prefix tells them which subject your reply is about. This is the starting choice: right-click a conversation → Add Topic to My Replies to set it for that conversation (on for AI assistants, off for people).")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Notifications") {
                NotificationOptions(settings: viewModel.settings) { viewModel.resyncAllReminders() }
            }
            .onChange(of: viewModel.settings.dockBadge) { _, _ in viewModel.updateBadge() }

            UpdateSettingsSection()

            Section("Appearance") {
                Picker("Appearance", selection: Bindable(viewModel.settings).appearance) {
                    Text("Automatic").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
                Text("Automatic follows your Mac's setting in System Settings → Appearance.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Picker("Text size", selection: Bindable(viewModel.settings).textScale) {
                    ForEach(TextScale.steps, id: \.scale) { Text($0.label).tag($0.scale) }
                }
                Text("Also in the View menu: Bigger Text ⌘+, Smaller Text ⌘−, Default Size ⌘0.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Match each conversation's dark or light style from Messages", isOn: Bindable(viewModel.settings).matchMessagesStyle)
                Text("Messages can show a conversation dark or light to suit its background. With this on, Weft's window does the same while that conversation is open, then goes back to the appearance above.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }

            AISettingsSection(viewModel: viewModel)

            TokenUseSection()

            Section("Permissions") {
                permissionRow(
                    title: String(localized: "Full Disk Access"),
                    detail: String(localized: "Needed to read ~/Library/Messages/chat.db"),
                    ok: fdaOK,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
                )
                permissionRow(
                    title: String(localized: "Automation — Messages"),
                    detail: String(localized: "Needed to send replies from the app"),
                    ok: automationOK,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
                )
                Button("Check again", action: checkPermissions)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 500, minHeight: 460)
        // Sheets on macOS don't close on an outside click, so give it a
        // Done button (Return or Esc also close it).
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .glassButton(prominent: true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .padding()
        .onAppear(perform: checkPermissions)
    }

    private func checkPermissions() {
        fdaOK = nil
        automationOK = nil
        Task {
            // Inherits MainActor from the view, so state assignment is safe.
            let fda = await ChatDBReader.shared.fullDiskAccessOK()
            // osascript can take a few seconds (and show the permission
            // prompt); don't freeze the window while it runs.
            let automation = (try? await BlockingWork.run { MessageSender.automationAvailable() }) ?? false
            fdaOK = fda
            automationOK = automation
        }
    }

    @ViewBuilder
    private func permissionRow(title: String, detail: String, ok: Bool?, settingsURL: String) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                statusDot(ok)
                Button("Open System Settings") {
                    if let url = URL(string: settingsURL) { openURL(url) }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func statusDot(_ ok: Bool?) -> some View {
        switch ok {
        case .none:
            ProgressView().scaleEffect(0.6)
        case .some(true):
            Circle().fill(.green).frame(width: 10, height: 10)
        case .some(false):
            Circle().fill(.red).frame(width: 10, height: 10)
        }
    }
}

// MARK: - ChatPickerView

struct ChatPickerView: View {
    @Bindable var viewModel: WeftViewModel
    @State private var pickerQuery = ""

    private var filteredChats: [ChatInfo] {
        let q = pickerQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return viewModel.chats }
        let digits = q.filter(\.isNumber)
        return viewModel.chats.filter { chat in
            ContactNames.shared.shortDisplay(chat.participants).localizedCaseInsensitiveContains(q)
                || chat.participants.localizedCaseInsensitiveContains(q)
                || (digits.count >= 3 && chat.participants.filter(\.isNumber).contains(digits))
                || (chat.lastSnippet ?? "").localizedCaseInsensitiveContains(q)
        }
    }
    @Environment(\.dismiss) private var dismiss

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add a conversation to Weft")
                        .scaledFont(.headline)
                    Text("Each added conversation is kept sorted in the background, which uses a little of your AI plan as new messages arrive.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                // Only offer Cancel once a conversation has been chosen —
                // on first launch there's nothing to go back to.
                if viewModel.settings.selectedChatRowID != nil {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding()
            if viewModel.chats.isEmpty {
                Text("No conversations found in the Messages database.")
                    .foregroundStyle(.secondary)
                    .padding()
            } else {
                TextField("Search by name, number or message", text: $pickerQuery)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
                List(filteredChats) { chat in
                    Button {
                        Task { await viewModel.selectChat(chat) }
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            if viewModel.settings.followedChats.contains(chat.id) {
                                Label("Added", systemImage: "checkmark.circle.fill")
                                    .scaledFont(.caption)
                                    .foregroundStyle(WeftStyle.accent)
                            }
                            if chat.participants.isEmpty {
                                Text("(unknown participant)").lineLimit(1)
                            } else if ContactNames.shared.shortDisplay(chat.participants) != chat.participants {
                                // Known contact: name first, number after.
                                HStack(spacing: 6) {
                                    Text(ContactNames.shared.shortDisplay(chat.participants)).bold().lineLimit(1)
                                    Text(chat.participants).foregroundStyle(.secondary).lineLimit(1)
                                }
                            } else {
                                Text(chat.participants).lineLimit(1)
                            }
                            HStack(spacing: 4) {
                                Text("^[\(chat.messageCount) message](inflect: true)")
                                if let date = chat.lastDate {
                                    Text("·")
                                    Text(Self.dateFormatter.string(from: date))
                                }
                            }
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            if let snippet = chat.lastSnippet, !snippet.isEmpty {
                                Text(snippet)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 420)
        .task {
            await ContactNames.shared.load()
            await viewModel.reloadChats()
        }
    }
}
