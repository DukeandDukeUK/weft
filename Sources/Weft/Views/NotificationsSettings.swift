import SwiftUI

// MARK: - NotificationOptions

/// The notification choices — used in Settings and in first-time setup.
struct NotificationOptions: View {
    @Bindable var settings: AppSettings
    /// Called when anything that affects scheduled reminders changes.
    var onChange: () -> Void = {}
    @State private var testResult: String?
    @Environment(\.openURL) private var openURL

    /// Opens System Settings → Notifications → (that app).
    static func notificationSettingsURL(bundleID: String) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)")!
    }

    var body: some View {
        Toggle("Allow notifications from Weft", isOn: $settings.notifyBanners)
            .onChange(of: settings.notifyBanners) { _, _ in onChange() }
            .onChange(of: settings.notifyHidePreviews) { _, _ in onChange() }
            .onChange(of: settings.notifySound) { _, _ in onChange() }
        HStack {
            Picker("Sound", selection: $settings.notifySound) {
                Text("Default").tag("default")
                Text("None").tag("none")
                Divider()
                ForEach(Notifier.systemSounds, id: \.self) { Text($0).tag($0) }
            }
            .disabled(!settings.notifyBanners)
            Button {
                Notifier.preview(settings.notifySound)
            } label: {
                Image(systemName: "play.circle")
            }
            .buttonStyle(.borderless)
            .help("Play this sound")
            .disabled(!settings.notifyBanners || settings.notifySound == "none")
        }
        Toggle("Hide message text in notifications", isOn: $settings.notifyHidePreviews)
            .disabled(!settings.notifyBanners)
        Text("Message text is hidden by default. Turning this off lets notifications and follow-up reminders show message text, which macOS can display on the lock screen; you can also choose “Show previews: When Unlocked” in Weft's notification settings.")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        Toggle("Show the number of new messages on Weft's Dock icon", isOn: $settings.dockBadge)
        HStack {
            Button("Send test notification") {
                Task { testResult = await Notifier.shared.sendTest(settings: settings) }
            }
            .disabled(!settings.notifyBanners)
            if let testResult {
                Text(testResult).scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
        Text("How notifications look (banners, alerts, previews) is set in macOS. Messages also sends its own notifications — if you'd rather have only Weft's, turn off Messages' notifications there.")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        HStack {
            Button("Open Weft's notification settings") {
                openURL(Self.notificationSettingsURL(bundleID: Bundle.main.bundleIdentifier ?? "com.dukeandduke.weft"))
            }
            Button("Open Messages' notification settings") {
                openURL(Self.notificationSettingsURL(bundleID: "com.apple.MobileSMS"))
            }
        }
        .controlSize(.small)
    }
}

// MARK: - NotificationSetupView

/// First-time setup step, shown after picking the first conversation.
struct NotificationSetupView: View {
    @Bindable var settings: AppSettings
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Notifications", systemImage: "bell.badge")
                .scaledFont(.title2, weight: .bold)
            Text("Choose how Weft tells you about new messages. You can change this any time in Settings.")
                .foregroundStyle(.secondary)
            Form { NotificationOptions(settings: settings) }
                .formStyle(.grouped)
                .frame(minHeight: 260)
            HStack {
                Spacer()
                Button("Continue") {
                    settings.notificationsOnboarded = true
                    Task {
                        if settings.notifyBanners { _ = await Notifier.shared.requestPermission() }
                        onDone()
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .glassButton(prominent: true)
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }
}
