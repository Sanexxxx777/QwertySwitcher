import AppKit

/// Hover hint for the menu bar icon, replacing `NSStatusBarButton.toolTip`.
///
/// Why not the system tooltip (Sasha 10.12): `updateStatusIcon()` re-assigns
/// it on every refresh (layout change, health timer ≤ ~500 ms); AppKit then
/// re-arms the tooltip and shows it at the CURRENT cursor position — in the
/// middle of the screen, long after the mouse left the icon — and keeps it
/// up for many seconds. This hint is anchored under the icon, appears only
/// while the cursor is over it, and is gone after `visibleFor` seconds or on
/// mouse exit, whichever comes first.
final class StatusHoverHint: NSResponder {
    /// Delay before the hint appears (a mouse just passing by shows nothing).
    private let showDelay: TimeInterval = 0.5
    /// Hard cap on how long the hint stays up.
    private let visibleFor: TimeInterval = 2.5

    private weak var button: NSStatusBarButton?
    private var trackingArea: NSTrackingArea?
    private var window: NSPanel?
    private var pending: DispatchWorkItem?
    private var hovering = false

    /// Text to show; nil = no hint. Changing it never shows anything by itself.
    var text: String? {
        didSet {
            guard text != oldValue else { return }
            if text == nil { hide() }
        }
    }

    func attach(to button: NSStatusBarButton) {
        self.button = button
        button.toolTip = nil
        if let old = trackingArea { button.removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        )
        button.addTrackingArea(area)
        trackingArea = area
        // Clicking the icon opens the menu: the hint must not sit on top of it.
        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.hide() }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.show() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + showDelay, execute: work)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        hide()
    }

    private func show() {
        guard hovering, let text, let button, let buttonWindow = button.window else { return }

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .white
        label.sizeToFit()
        let padX: CGFloat = 10, padY: CGFloat = 5
        let size = NSSize(width: ceil(label.frame.width) + padX * 2,
                          height: ceil(label.frame.height) + padY * 2)

        let background = NSView(frame: NSRect(origin: .zero, size: size))
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor(white: 0.15, alpha: 0.92).cgColor
        background.layer?.cornerRadius = 6
        label.frame.origin = NSPoint(x: padX, y: padY)
        background.addSubview(label)

        // Anchor: centred under the icon, clamped to the icon's screen.
        let iconFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        var origin = NSPoint(x: iconFrame.midX - size.width / 2,
                             y: iconFrame.minY - size.height - 4)
        if let visible = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - size.width - 4)
        }

        let panel = window ?? makePanel()
        panel.contentView = background
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        window = panel

        let work = DispatchWorkItem { [weak self] in self?.hide() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + visibleFor, execute: work)
    }

    private func hide() {
        pending?.cancel()
        pending = nil
        window?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        return panel
    }
}
