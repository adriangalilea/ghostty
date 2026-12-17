import AppKit

/// Menu bar presence for vigil: list sessions with their state, open/detach/
/// rename/forget them, persist the front window. The menu is rebuilt on
/// every open so it never shows stale state.
@MainActor
class VigilStatusItem: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let ghostty: Ghostty.App
    private struct Badge: Equatable {
        let attention: Int
        let waiting: Int
        let unread: Int
        var eyeIsOpen: Bool { attention > 0 || waiting > 0 || unread > 0 }
    }
    private var displayedBadge: Badge?
    private var badgeUpdatePending = false

    /// Sessions menu items. Shortcuts come from the ghostty config (the
    /// `vigil_*` keybind actions) via AppDelegate.syncMenuShortcuts, never
    /// hardcoded: the user binds them, so conflicts are impossible here.
    let menuNext = NSMenuItem(title: "Go to What Needs You", action: #selector(nextSession(_:)), keyEquivalent: "")
    let menuCycle = NSMenuItem(title: "Next Workspace", action: #selector(cycleSession(_:)), keyEquivalent: "")
    let menuNextFloating = NSMenuItem(title: "Summon What Needs You", action: #selector(nextFloating(_:)), keyEquivalent: "")
    let menuOverview = NSMenuItem(title: "Overview", action: #selector(overview(_:)), keyEquivalent: "")
    let menuNewSession = NSMenuItem(title: "New Workspace", action: #selector(newSession(_:)), keyEquivalent: "")
    let menuDetach = NSMenuItem(title: "Send Workspace to Background", action: #selector(detachFrontWindow(_:)), keyEquivalent: "")

    init(ghostty: Ghostty.App) {
        self.ghostty = ghostty
        // variableLength always: flipping square<->variable on badge changes
        // makes menu bar managers (thaw) re-slot the item and its click
        // tracking goes dead. The button hugs its content either way.
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        VigilWorkspaces.shared.ghosttyApp = ghostty
        VigilRemote.shared.start()
        VigilMachine.publish()

        // Let macOS persist the item's menu-bar position across launches
        // (the Apple-standard mechanism; without it the item jumps around).
        statusItem.autosaveName = "com.mitchellh.ghostty.vigil"
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        VigilWorkspaces.shared.onAttentionChange = { [weak self] in
            self?.scheduleBadgeUpdate()
        }
        // An agent's message to the person read or arrived: the count moves.
        NotificationCenter.default.addObserver(forName: VigilMessageStore.forYouDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleBadgeUpdate() }
        }
        updateBadge()
        installMainMenu()

        // Any window becoming key while in service mode (AppleScript, dock,
        // whatever) brings back the regular app presence.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            MainActor.assumeIsolated {
                // The overview panel is a peek, not a return from service mode.
                if notification.object is VigilOverviewPanel { return }
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
            }
        }
    }

    /// Native "Workspaces" menu in the menu bar. Shortcuts are synced from the
    /// ghostty config exactly like every other menu item. Idempotent and
    /// re-callable: the app's main menu can be rebuilt after launch, wiping
    /// a menu installed at init.
    func installMainMenu() {
        guard let mainMenu = NSApp.mainMenu else { return }
        guard !mainMenu.items.contains(where: { $0.title == "Workspaces" }) else { return }

        let menu = NSMenu(title: "Workspaces")
        for item in [menuNext, menuNextFloating, menuCycle, menuOverview, .separator(), menuNewSession, menuDetach] {
            item.target = self
            item.menu?.removeItem(item)
            menu.addItem(item)
        }

        let holder = NSMenuItem(title: "Workspaces", action: nil, keyEquivalent: "")
        holder.submenu = menu
        // Before the Help menu, the conventional spot for app-domain menus.
        mainMenu.insertItem(holder, at: max(0, mainMenu.items.count - 1))
    }

    /// Several panes can change attention in one main-queue turn. Read the
    /// final counts once before asking AppKit to update the status item.
    private func scheduleBadgeUpdate() {
        guard !badgeUpdatePending else { return }
        badgeUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.badgeUpdatePending = false
            self.updateBadge()
        }
    }

    /// The eye opens when sessions want you, a message waits on your answer or
    /// an agent's message to you is unread: filled symbol + the count of
    /// each, one mark per meaning as every row draws them (`3`, a hand with
    /// the messages waiting on your answer, `✉2` unread). The eye is a TEMPLATE
    /// so the menu bar tints it for light/dark and the open-menu highlight;
    /// the hand is drawn in the label colour at draw time for the same reason.
    private func updateBadge() {
        let store = VigilMessageStore.shared
        let count = VigilWorkspaces.shared.pendingCount
        let waiting = store.waitingCount
        let unread = store.unreadCount
        let badge = Badge(attention: count, waiting: waiting, unread: unread)
        guard displayedBadge != badge, let button = statusItem.button else { return }
        if displayedBadge?.eyeIsOpen != badge.eyeIsOpen {
            let eye = NSImage(systemSymbolName: badge.eyeIsOpen ? "eye.fill" : "eye", accessibilityDescription: "vigil")
            eye?.isTemplate = true
            button.image = eye
        }
        displayedBadge = badge
        let font = NSFont.menuBarFont(ofSize: 0)
        var parts: [NSAttributedString] = []
        if count > 0 { parts.append(NSAttributedString(string: "\(count)")) }
        if waiting > 0 {
            let hand = NSMutableAttributedString(attributedString: Self.mark("hand.raised.fill", font: font))
            hand.append(NSAttributedString(string: "\(waiting)"))
            parts.append(hand)
        }
        if unread > 0 { parts.append(NSAttributedString(string: "✉\u{FE0E}\(unread)")) }
        let title = NSMutableAttributedString()
        for (index, part) in parts.enumerated() {
            if index > 0 { title.append(NSAttributedString(string: " ")) }
            title.append(part)
        }
        title.addAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: NSRange(location: 0, length: title.length))
        button.attributedTitle = title
        let said = [
            count > 0 ? "\(count) need you" : nil,
            waiting > 0 ? (waiting == 1 ? "1 message waits for your answer" : "\(waiting) messages wait for your answer") : nil,
            unread > 0 ? "\(unread) unread messages for you" : nil,
        ].compactMap { $0 }
        button.setAccessibilityLabel(said.isEmpty ? "vigil" : "vigil, " + said.joined(separator: ", "))
    }

    /// A symbol inside the title, drawn in the label colour of whatever
    /// appearance the menu bar has when it draws (a fixed colour would not
    /// follow light and dark).
    private static func mark(_ name: String, font: NSFont) -> NSAttributedString {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: font.pointSize * 0.85, weight: .regular))
        else { preconditionFailure("SF Symbols has no \(name)") }
        let size = symbol.size
        let drawn = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: rect)
            NSColor.labelColor.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        let attachment = NSTextAttachment()
        attachment.image = drawn
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - size.height) / 2, width: size.width, height: size.height)
        return NSAttributedString(attachment: attachment)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let manager = VigilWorkspaces.shared
        manager.reconcile()

        let pendingCount = manager.pendingCount
        if pendingCount > 0 {
            let next = NSMenuItem(title: "Go to What Needs You (\(pendingCount))", action: #selector(nextSession(_:)), keyEquivalent: "")
            next.target = self
            next.image = NSImage(systemSymbolName: "bell.badge", accessibilityDescription: nil)
            menu.addItem(next)
            menu.addItem(.separator())
        }

        if manager.workspaces.isEmpty {
            let item = NSMenuItem(title: "No workspaces", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        for session in manager.ordered {
            let place = manager.place(session.name)
            let verb: String
            switch place {
            case .windowed: verb = "Focus"
            case .floating: verb = "Focus (in the floating terminal)"
            case .background: verb = "Open (running in the background)"
            }

            // A parent item with a submenu never fires its own action on click,
            // so every verb lives in the submenu. The row's icon carries the
            // state: shape = lifecycle, colour = attention (see stateImage);
            // the emoji face rides the title, never the icon slot.
            let title = [session.emoji, session.label].compactMap { $0 }.joined(separator: " ")
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = Self.stateImage(place, session.attention)
            let submenu = NSMenu()
            submenu.addItem(sessionItem(verb, #selector(openSession(_:)), session.name, "macwindow"))
            if place == .windowed {
                submenu.addItem(sessionItem("Send to Background", #selector(detachSession(_:)), session.name, "rectangle.portrait.and.arrow.right"))
            }
            submenu.addItem(sessionItem("Rename…", #selector(renameSession(_:)), session.name, "pencil"))
            submenu.addItem(.separator())
            submenu.addItem(sessionItem("Kill… (undo 120s)", #selector(killSession(_:)), session.name, "trash"))
            item.submenu = submenu
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let create = NSMenuItem(title: "New Workspace", action: #selector(newSession(_:)), keyEquivalent: "")
        create.target = self
        create.image = NSImage(systemSymbolName: "plus.rectangle", accessibilityDescription: nil)
        menu.addItem(create)
        // Every chat of this Mac: what you have not read is counted in its title.
        let pending = VigilMessageStore.shared.unreadCount
        let messages = NSMenuItem(
            title: pending > 0 ? "Messages (\(pending))…" : "Messages…", action: #selector(openMessages(_:)), keyEquivalent: "")
        messages.target = self
        messages.image = NSImage(systemSymbolName: "envelope", accessibilityDescription: nil)
        menu.addItem(messages)
        // Every watch on every Mac: what is broken is counted in its title.
        let broken = VigilWatchStore.shared.brokenTotal
        let watches = NSMenuItem(
            title: broken > 0 ? "Watches (\(broken) unresolved)…" : "Watches…", action: #selector(openWatches(_:)), keyEquivalent: "")
        watches.target = self
        watches.image = NSImage(systemSymbolName: "binoculars", accessibilityDescription: nil)
        menu.addItem(watches)
        // Conversations written on this Mac and another that no pane here
        // holds, so no row wears them: listed where the person looks, each
        // opening its sheet (a pane's own wears its mark on its row).
        if let unheld = VigilWorkspaces.shared.unheldConflicts(), !unheld.isEmpty {
            let holder = NSMenuItem(title: "Conversations in Conflict (\(unheld.count))", action: nil, keyEquivalent: "")
            holder.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
            let list = NSMenu()
            for entry in unheld {
                let item = NSMenuItem(title: "\(entry.agent) \(entry.conversation.prefix(8)) · \(entry.mac)…",
                                      action: #selector(openConflict(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.conversation
                item.toolTip = entry.conflict?.headline() ?? "\(entry.mac)'s copy is not kept here"
                list.addItem(item)
            }
            holder.submenu = list
            menu.addItem(holder)
        }

        menu.addItem(.separator())
        // vigil drive's settings (its grants, their state, the button for
        // each): opening the helper's app shows them (vigil-drive.app).
        let drive = NSMenuItem(title: "vigil drive Permissions…", action: #selector(openDrive(_:)), keyEquivalent: "")
        drive.target = self
        drive.image = NSImage(systemSymbolName: "steeringwheel", accessibilityDescription: nil)
        menu.addItem(drive)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit and Kill Every Workspace", action: #selector(quitForReal(_:)), keyEquivalent: "")
        quit.target = self
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quit)
        Self.showImages(in: menu)
    }

    /// macOS 27 hides a menu item's image unless the item asks for it: a
    /// row's symbol here is its state (where a workspace is, whether it
    /// needs you), so every item with one asks.
    static func showImages(in menu: NSMenu) {
        for item in menu.items {
            if item.image != nil { item.preferredImageVisibility = .visible }
            if let submenu = item.submenu { showImages(in: submenu) }
        }
    }

    @objc private func quitForReal(_ sender: NSMenuItem) {
        VigilWorkspaces.shared.quitForReal()
    }

    @objc private func openMessages(_ sender: NSMenuItem) {
        // The window in front's bar, on its Messages: never a window of its own.
        VigilMessagesPanel.section(chat: nil)
    }

    @objc private func openWatches(_ sender: NSMenuItem) {
        VigilWatchesPanel.window()
    }

    @objc private func openConflict(_ sender: NSMenuItem) {
        guard let conversation = sender.representedObject as? String,
              let entry = VigilWorkspaces.shared.unheldConflicts()?.first(where: { $0.conversation == conversation }) else {
            return lifecycleLog.warn("conflict no longer stands", ["conversation": sender.representedObject as? String ?? ""])
        }
        NSApp.activate()
        guard let conflict = entry.conflict else {
            // Nothing to show side by side: said, with where to read it.
            let alert = NSAlert()
            alert.messageText = "\(entry.mac)'s copy of \(entry.conversation.prefix(8)) is not kept here"
            alert.informativeText = "The conversation stands in conflict, but this Mac holds no copy of \(entry.mac)'s to compare with yet. `vigil conflicts` lists it."
            alert.runModal()
            return
        }
        VigilWorkspaces.shared.conflictSheet(conflict, pane: nil)
    }

    @objc private func openDrive(_ sender: NSMenuItem) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.vigil.drive") else {
            lifecycleLog.error("vigil-drive.app is not installed", ["bundle": "dev.vigil.drive"])
            return
        }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { lifecycleLog.error("could not open vigil-drive.app", ["error": error.localizedDescription]) }
        }
    }

    private func sessionItem(_ title: String, _ action: Selector, _ name: String, _ symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = name
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return item
    }

    /// One SF Symbol per session row: SHAPE is where the session is
    /// displayed, COLOUR is attention (red = needs input, green = turn
    /// done, none = template so the menu tints it). A coloured symbol
    /// must be non-template for the palette colour to survive; a
    /// monochrome one stays template to adapt to the menu.
    private static func stateImage(
        _ place: VigilWorkspaces.Place,
        _ attention: VigilWorkspaces.Attention
    ) -> NSImage? {
        let symbol: String
        switch place {
        case .windowed: symbol = "macwindow"
        case .floating: symbol = "macwindow.on.rectangle"
        case .background: symbol = "rectangle.dashed"
        }
        let colour: NSColor?
        switch attention {
        case .midTurn, .input: colour = .systemRed
        case .done: colour = .systemGreen
        case .none: colour = nil
        }
        var config = NSImage.SymbolConfiguration(scale: .medium)
        if let colour { config = config.applying(.init(paletteColors: [colour])) }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = colour == nil
        return image
    }

    @objc private func nextSession(_ sender: NSMenuItem) {
        VigilWorkspaces.shared.next()
    }

    @objc private func cycleSession(_ sender: NSMenuItem) {
        VigilWorkspaces.shared.cycle()
    }

    @objc private func nextFloating(_ sender: NSMenuItem) {
        VigilWorkspaces.shared.nextFloating()
    }

    @objc private func overview(_ sender: NSMenuItem) {
        VigilOverview.shared.toggle()
    }

    @objc private func openSession(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        VigilWorkspaces.shared.open(name: name)
    }

    @objc private func detachSession(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        VigilWorkspaces.shared.detach(name: name)
    }

    @objc private func killSession(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        VigilWorkspaces.shared.killWithConfirm(name: name)
    }

    @objc private func renameSession(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        VigilIdentity.editModal(name: name)
    }

    @objc private func detachFrontWindow(_ sender: NSMenuItem) {
        VigilWorkspaces.shared.detachFrontWindow()
    }

    @objc private func newSession(_ sender: NSMenuItem) {
        VigilWorkspaces.shared.newWorkspace()
    }

}
