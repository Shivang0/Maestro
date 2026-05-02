import AppKit

/// Menu-bar controller. The icon morphs into a "pill" with the cite when an
/// unread whisper is available — peripheral, never blocks. Click the pill
/// (or the icon) to re-show the cursor bubble for the latest whisper.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    var onPause: () -> Void = {}
    var onResume: () -> Void = {}
    var onShowAudit: () -> Void = {}
    var onQuit: () -> Void = {}
    var onReshowLatest: () -> Void = {}

    private var statusItem: NSStatusItem?
    private var paused = false
    private var unread: Whisper?

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.title = "ƒ"
            button.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .bold)
            button.toolTip = "Maestro"
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        updateIcon()
    }

    /// Coordinator wires this to open the rich SwiftUI settings window.
    /// Falls back to a simple NSAlert if not wired.
    var openSettingsAction: (() -> Void)?

    func openSettings() {
        if let action = openSettingsAction {
            action()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Maestro"
        alert.informativeText = """
        Vision pipeline: claude-haiku-4-5
        Trigger: app/URL transitions, post-activity dwell, 60s heartbeat
        Surface: cursor speech bubble + menu-bar pill
        Hotkeys:
          ⌥⌘L  — look at my screen now
          ⌥⌘.   — replay sample whisper
          ⌥⌘K  — this dialog
        """
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Set or clear the menu-bar pill state.
    func setUnread(_ whisper: Whisper?) {
        self.unread = whisper
        updateIcon()
    }

    func setPaused(_ paused: Bool) {
        self.paused = paused
        updateIcon()
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        if paused {
            button.title = "ƒ•"
            button.attributedTitle = NSAttributedString()
            return
        }
        if let cite = unread?.cite, !cite.isEmpty {
            // Pill mode — show the first author surname inline.
            let primary = cite.split(separator: "·").first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? "MAESTRO"
            let attr = NSMutableAttributedString()
            let dot = NSAttributedString(
                string: "ƒ ",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
                    .foregroundColor: NSColor.systemPurple,
                ])
            let label = NSAttributedString(
                string: primary,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.labelColor,
                    .baselineOffset: 1.0,
                ])
            attr.append(dot)
            attr.append(label)
            button.attributedTitle = attr
        } else {
            button.attributedTitle = NSAttributedString()
            button.title = "ƒ"
        }
    }

    @objc private func handleClick(_ sender: Any?) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp {
            showMenu()
            return
        }
        // Left click: re-show the latest whisper if there is one, else menu.
        if unread != nil {
            onReshowLatest()
        } else {
            showMenu()
        }
    }

    private func showMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Settings…", action: #selector(handleSettings), keyEquivalent: "k").target = self
        menu.addItem(withTitle: "Show what I sent", action: #selector(handleAudit), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let pauseItem = NSMenuItem(title: paused ? "Resume" : "Pause",
                                   action: #selector(handlePauseToggle), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Maestro", action: #selector(handleQuit), keyEquivalent: "q").target = self
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil // detach so left-click works next time
    }

    @objc private func handleSettings() { openSettings() }
    @objc private func handleAudit()    { onShowAudit() }
    @objc private func handleQuit()     { onQuit() }
    @objc private func handlePauseToggle() {
        paused.toggle()
        if paused { onPause() } else { onResume() }
        updateIcon()
    }
}
