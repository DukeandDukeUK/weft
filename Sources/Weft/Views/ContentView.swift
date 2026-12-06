import SwiftUI

struct ContentView: View {
    @State private var viewModel = WeftViewModel()
    @State private var confirmResort = false

    /// Whether Weft's own appearance (Settings → Appearance, or the Mac's
    /// when that's Automatic) is dark. Not affected by a conversation's style.
    @State private var macIsDark = ContentView.macIsDark()

    /// The Mac's own light/dark setting (System Settings → Appearance).
    static func macIsDark() -> Bool {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    /// Weft's normal appearance: its own setting, or the Mac's when Automatic.
    private var appIsDark: Bool {
        switch viewModel.settings.appearance {
        case "dark": return true
        case "light": return false
        default: return macIsDark
        }
    }

    /// The open conversation's style from Messages, when matching is on.
    private var conversationScheme: ColorScheme? {
        viewModel.conversationIsDark.map { $0 ? .dark : .light }
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(viewModel: viewModel)
        } detail: {
            DetailView(viewModel: viewModel)
        }
        // Text with no style of its own (message bubbles, sidebar rows)
        // follows the Text Size setting too.
        .scaledFont(.body)
        // Like Messages: while a conversation that Messages shows dark (or
        // light) to suit its background is open, the whole window follows;
        // opening any other conversation goes back to the usual appearance.
        // Always an explicit choice: SwiftUI never switches a window back
        // from dark when told "no preference", and setting the window's
        // appearance directly fought SwiftUI's own setting.
        .preferredColorScheme(conversationScheme ?? (appIsDark ? .dark : .light))
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))) { _ in
            macIsDark = Self.macIsDark()
        }
        .environment(\.conversationPalette, viewModel.palette)
        .navigationTitle("Weft")
        .tint(WeftStyle.accent)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if viewModel.isAnalyzing {
                    ProgressView()
                        .scaleEffect(0.7)
                        .help("Sorting…")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                QueueButton(viewModel: viewModel)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Add Conversation…", systemImage: "plus") { viewModel.showChatPicker = true }
                    Divider()
                    Button("Re-sort Everything…", systemImage: "arrow.triangle.2.circlepath") { confirmResort = true }
                        .disabled(viewModel.messages.isEmpty || viewModel.isAnalyzing)
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .help("More")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    viewModel.showSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Settings")
            }
        }
        .searchable(text: $viewModel.searchText, placement: .toolbar, prompt: "Search conversation")
        .sheet(isPresented: $viewModel.showChatPicker) {
            ChatPickerView(viewModel: viewModel)
        }
        .sheet(isPresented: $viewModel.showSettings) {
            SettingsView(viewModel: viewModel)
        }
        .sheet(item: $viewModel.firstSortRequest) { chat in
            FirstSortView(viewModel: viewModel, chat: chat)
        }
        .confirmationDialog("Re-sort this whole conversation?", isPresented: $confirmResort) {
            Button("Re-sort Everything") { Task { await viewModel.analyze() } }
        } message: {
            Text("Not needed day to day — new messages are sorted automatically. This rebuilds every topic from scratch — replacing any renames, merges or moves you made — and uses more of your AI plan than normal sorting.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .weftSelectConversation)) { note in
            if let n = note.userInfo?["index"] as? Int, viewModel.followedChats.indices.contains(n) {
                Task { await viewModel.selectChat(viewModel.followedChats[n]) }
            }
        }
        .task {
            await viewModel.startup()
        }
        .onReceive(NotificationCenter.default.publisher(for: .weftOpenSettings)) { _ in
            viewModel.showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .weftOpenConversation)) { note in
            if let id = note.userInfo?["chat"] as? Int64 {
                let loop = (note.userInfo?["loop"] as? String).flatMap(UUID.init(uuidString:))
                Task { await viewModel.openConversation(id, loop: loop) }
            }
        }
        .sheet(isPresented: $viewModel.showNotificationSetup) {
            NotificationSetupView(settings: viewModel.settings) { viewModel.updateBadge(); viewModel.resyncAllReminders() }
        }
    }
}

extension Notification.Name {
    /// Weft > Settings… — the window opens the settings sheet.
    static let weftOpenSettings = Notification.Name("weftOpenSettings")
}

extension Notification.Name {
    /// Conversations menu ⌘1–⌘9: open the Nth conversation.
    static let weftSelectConversation = Notification.Name("weftSelectConversation")
}

// MARK: - FirstSortView

/// Before a conversation is sent to an AI for the first time: say exactly
/// where it goes and how much of it.
struct FirstSortView: View {
    @Bindable var viewModel: WeftViewModel
    let chat: ChatInfo

    var body: some View {
        let settings = viewModel.settings
        let provider = settings.provider
        let local = provider?.isLocal ?? false
        let limit = provider?.transcriptCharLimit ?? 400_000
        let firstPart = TopicSegmenter.buildTranscript(messages: viewModel.messages, maxTotalChars: limit).messages.count
        let total = viewModel.messages.count
        VStack(alignment: .leading, spacing: 14) {
            Label(viewModel.topics.isEmpty ? String(localized: "Sort this conversation?") : String(localized: "Use this AI for this conversation?"),
                  systemImage: "square.stack.3d.up")
                .scaledFont(.title2, weight: .bold)
            Text(ContactNames.shared.display(chat.participants)).scaledFont(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("AI").foregroundStyle(.secondary)
                    Text(provider.map { p -> String in
                        let model = settings.effectiveModel(for: p)
                        return "\(p.displayName) — \(model.isEmpty ? String(localized: "default model") : model)"
                    } ?? String(localized: "None chosen"))
                }
                GridRow {
                    Text("Goes to").foregroundStyle(.secondary)
                    Text(local ? String(localized: "Nowhere — processed on this Mac") : (provider.map(Self.vendor) ?? "—"))
                }
                GridRow {
                    Text("How much").foregroundStyle(.secondary)
                    Text(Self.howMuch(sortedAlready: !viewModel.topics.isEmpty, olderHistory: settings.sortOlderHistory,
                                      firstPart: firstPart, total: total))
                }
            }
            Text("New messages are sorted automatically. Older history is also processed when enabled (Settings → Sorting, or right-click the conversation → Skip Older History).")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Choose a Different AI…") {
                    viewModel.postponeFirstSort()
                    viewModel.showSettings = true
                }
                Spacer()
                Button("Not Now") { viewModel.postponeFirstSort() }
                    .keyboardShortcut(.cancelAction)
                Button("Sort") { viewModel.approveFirstSort() }
                    .keyboardShortcut(.defaultAction)
                    .glassButton(prominent: true)
                    .disabled(provider == nil)
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }

    static func vendor(_ p: Provider) -> String {
        switch p {
        case .claude: return String(localized: "Anthropic (Claude)")
        case .codex: return String(localized: "OpenAI (ChatGPT)")
        case .gemini: return String(localized: "Google (Antigravity)")
        case .grok: return String(localized: "xAI (Grok)")
        case .ollama, .lmstudio: return String(localized: "this Mac")
        }
    }

    /// "How much" of the conversation goes to the AI.
    static func howMuch(sortedAlready: Bool, olderHistory: Bool, firstPart: Int, total: Int) -> String {
        if sortedAlready {
            return olderHistory
                ? String(localized: "New messages as they arrive, plus any older history not yet sorted")
                : String(localized: "New messages as they arrive")
        }
        if firstPart >= total { return String(localized: "All ^[\(total) messages](inflect: true)") }
        return olderHistory
            ? String(localized: "The newest \(firstPart) of \(total) messages, then the older ones in the background")
            : String(localized: "The newest \(firstPart) of \(total) messages")
    }
}

// MARK: - QueueButton

/// Shows what Weft is working on (only when something is going on).
struct QueueButton: View {
    @Bindable var viewModel: WeftViewModel
    @State private var showing = false

    var body: some View {
        let items = viewModel.queue
        if !items.isEmpty {
            Button {
                showing.toggle()
            } label: {
                Label("Activity (\(items.count))", systemImage: "list.bullet.rectangle")
            }
            .help("What Weft is working on")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Activity").scaledFont(.headline)
                    ForEach(items) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: item.symbol).foregroundStyle(WeftStyle.accent).frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.conversation).scaledFont(.callout, weight: .medium)
                                Text(item.status).scaledFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text("Right-click a conversation to pause its sorting, or Skip Older History so only new messages are sorted.")
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(width: 300)
            }
        }
    }
}

