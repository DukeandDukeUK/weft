import AppKit
import SwiftUI

// MARK: - HoverCard

extension View {
    /// Text shown beside a row while the pointer rests on it. Unlike a
    /// macOS tooltip, which hides itself after a few seconds, it stays until
    /// the pointer leaves the row.
    func hoverCard(_ text: String) -> some View {
        background(HoverCardArea(text: text))
            .accessibilityHint(text)
    }
}

private struct HoverCardArea: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> HoverCardView { HoverCardView() }
    func updateNSView(_ view: HoverCardView, context: Context) { view.text = text }
    static func dismantleNSView(_ view: HoverCardView, coordinator: ()) { view.end() }
}

/// Watches the pointer over its own area and shows the card. The card lets
/// every click through, so it never gets in the way of the row.
final class HoverCardView: NSView {
    var text = "" {
        didSet { if text != oldValue, isShowing { text.isEmpty ? end() : show() } }
    }
    /// How long the pointer rests before the card appears.
    static var delay: TimeInterval = 0.6
    /// Tests stand in for the real pointer and for Weft being in front.
    static var pointer: () -> NSPoint = { NSEvent.mouseLocation }
    static var appIsActive: () -> Bool = { NSApp.isActive }

    private(set) var panel: NSPanel?
    private var pending: Timer?
    private var watch: Timer?
    private var clicks: Any?
    var isShowing: Bool { panel != nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    /// Only watches; clicks belong to the row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func mouseEntered(with event: NSEvent) { begin() }
    override func mouseExited(with event: NSEvent) { end() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { end() }
    }

    func begin() {
        guard !text.isEmpty, pending == nil, !isShowing else { return }
        // A click or scroll means you're done reading.
        clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
            self?.end()
            return event
        }
        pending = Self.timer(after: Self.delay, repeats: false) { [weak self] in
            self?.pending = nil
            self?.show()
        }
    }

    func end() {
        pending?.invalidate(); pending = nil
        watch?.invalidate(); watch = nil
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private static func timer(after seconds: TimeInterval, repeats: Bool, _ run: @escaping @MainActor () -> Void) -> Timer {
        let t = Timer(timeInterval: seconds, repeats: repeats) { _ in MainActor.assumeIsolated(run) }
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    /// This row on the screen (only the part that's scrolled into view).
    private var area: NSRect? {
        // visibleRect can reach past a view that doesn't clip.
        let shown = visibleRect.intersection(bounds)
        guard let window, window.isVisible, !shown.isEmpty else { return nil }
        return window.convertToScreen(convert(shown, to: nil))
    }

    private var pointerIsHere: Bool { Self.appIsActive() && (area?.contains(Self.pointer()) ?? false) }

    private func show() {
        guard let area, pointerIsHere else { return end() }
        let card = NSHostingView(rootView: HoverCardText(text: text))
        let size = card.fittingSize
        let panel = self.panel ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.appearance = effectiveAppearance
        panel.contentView = card
        // Beside the row, level with its top, kept on the screen.
        let screen = (window?.screen ?? NSScreen.main)?.visibleFrame ?? area
        let x = area.maxX + 8 + size.width <= screen.maxX ? area.maxX + 8 : max(screen.minX, area.minX - 8 - size.width)
        let y = min(max(area.maxY - size.height, screen.minY), screen.maxY - size.height)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
        panel.orderFront(nil)
        self.panel = panel
        // Rows can move or vanish under a still pointer (new messages, the
        // sidebar closing, another app coming forward): then it goes too.
        if watch == nil {
            watch = Self.timer(after: 0.15, repeats: true) { [weak self] in
                guard let self, !self.pointerIsHere else { return }
                self.end()
            }
        }
    }
}

private struct HoverCardText: View {
    let text: String

    var body: some View {
        Text(text)
            .scaledFont(.callout)
            .frame(width: 300, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.15)))
    }
}
