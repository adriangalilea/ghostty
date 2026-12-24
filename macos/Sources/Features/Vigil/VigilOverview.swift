import AppKit
import Ink
import SwiftUI
import UniformTypeIdentifiers

/// The sessions overview: a switcher panel with thumbnails of every session,
/// driven like any tab switcher (arrows to move, enter to open, esc to close,
/// click works too). Thumbnails are live for windowed sessions, frozen at
/// detach for background ones (absent when none was ever taken).
/// Borderless panels refuse key status by default; the switcher needs it so
/// arrows/enter work end to end, shortcut in, shortcut out.
final class VigilOverviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
class VigilOverview: NSObject {
    static let shared = VigilOverview()

    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var resignObserver: Any?
    /// The kill confirmation owns the keyboard while it runs: the overview
    /// must neither treat losing key status as a dismissal nor keep eating
    /// keystrokes through its local monitor (Enter was firing open-session
    /// under the alert).
    private var modalActive = false
    private let model = OverviewModel()

    func toggle() {
        if panel != nil { hide() } else { show() }
    }

    /// All of ghostty, one grid: every session (any state) plus any stray
    /// window that slipped past registration (safety net).
    private func buildEntries() -> [OverviewEntry] {
        let manager = VigilWorkspaces.shared
        // Self-heal before showing anything: a dead-window session must never
        // become a card. Then scream if any impossible state slipped through.
        manager.reconcile()
        manager.assertInvariants("buildEntries")
        overviewLog.info("entries built", ["workspaces": manager.workspaces.keys.sorted()])
        // Every rebuild refreshes live thumbnails: p/u/undo change what a
        // card IS mid-showing, and a freshly born session has no frozen
        // snapshot to fall back on.
        manager.refreshThumbnails()
        var entries = manager.ordered
            .map { session -> OverviewEntry in
                OverviewEntry(
                    kind: .window,
                    name: session.name,
                    label: session.label,
                    emoji: session.emoji,
                    place: manager.place(session.name),
                    attention: session.attention,
                    thumbnail: session.thumbnail,
                    keptOnTop: manager.workspaceKeptOnTop(session.name),
                    controller: manager.anchorController(of: session.name),
                    running: manager.runningSummary(of: session.name),
                    died: manager.diedSummary(of: session.name))
            }
        for controller in manager.strayControllers() {
            let surface = controller.focusedSurface ?? controller.surfaceTree.root?.leftmostLeaf()
            let title = surface?.title.trimmingCharacters(in: .whitespaces) ?? ""
            let cwd = surface?.pwd ?? "~"
            let label = manager.strayLabel(controller)
                ?? (title.isEmpty ? URL(fileURLWithPath: cwd).lastPathComponent : title)
            entries.append(OverviewEntry(
                kind: .window,
                name: "stray-\(UInt(bitPattern: ObjectIdentifier(controller).hashValue))",
                label: label,
                emoji: nil,
                place: .windowed,
                attention: .none,
                thumbnail: VigilWorkspaces.windowSnapshot(controller),
                keptOnTop: manager.isKeptOnTop(controller),
                controller: controller,
                running: [],
                died: []))
        }
        // The new-session act is a card too, right where you are looking.
        entries.append(OverviewEntry(
            kind: .create,
            name: "vigil-create-tile",
            label: "new workspace",
            emoji: nil,
            place: .background,
            attention: .none,
            thumbnail: nil,
            keptOnTop: false,
            controller: nil,
            running: [],
            died: []))
        model.burials = manager.burials()
        return entries
    }

    private func show() {
        let manager = VigilWorkspaces.shared
        manager.reconcile()

        model.entries = buildEntries()
        // Start on the window you were just in (the active/front one), not
        // always the first card: the overview opens where you left off.
        let front = (NSApp.keyWindow?.windowController as? TerminalController)
            ?? TerminalController.preferredParent
        model.selection = front.flatMap { f in
            // Any tab of the front window selects its session's card.
            if let name = manager.workspaceName(of: f) {
                return model.entries.firstIndex { $0.name == name }
            }
            return model.entries.firstIndex { $0.controller === f }
        } ?? 0
        // Seed the hover anchor at the current cursor so the grid appearing
        // under a stationary mouse doesn't hijack the initial selection.
        model.lastHoverLocation = NSEvent.mouseLocation
        model.zoomed = false
        model.editing = false
        model.draft = nil
        model.undoKey = manager.ghosttyApp?.config.keyboardShortcut(for: "undo")
            .map(Self.displayShortcut)
        guard !model.entries.isEmpty else { return }

        // Real estate: the switcher is the moment of visual triage, cards
        // scale to the screen instead of postage stamps. Up to 4 per row,
        // rows wrap; on a big display two sessions get two huge cards.
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let count = model.entries.count
        let columns = min(count, 4)
        let usable = screen.width * 0.88 - CGFloat(columns - 1) * 18 - 48
        let width = min(560, max(300, usable / CGFloat(columns)))
        model.columns = columns
        let cardSize = CGSize(width: width, height: width * 0.625)
        let peekSize = CGSize(width: screen.width * 0.82, height: screen.height * 0.78)

        let view = OverviewView(
            model: model,
            cardSize: cardSize,
            peekSize: peekSize,
            onReorder: { [weak self] in self?.persistOrder() },
            onClose: { [weak self] in self?.hide() },
            onActivate: { [weak self] entry in self?.activate(entry) },
            onKill: { [weak self] entry in
                self?.model.selection = self?.model.entries.firstIndex { $0.id == entry.id } ?? 0
                self?.removeSelected()
            },
            onKeepOnTop: { [weak self] entry in
                self?.model.selection = self?.model.entries.firstIndex { $0.id == entry.id } ?? 0
                self?.toggleKeptOnTopSelected()
            },
            onRename: { [weak self] entry in
                self?.model.selection = self?.model.entries.firstIndex { $0.id == entry.id } ?? 0
                self?.renameSelected()
            },
            onCommitRename: { [weak self] in self?.commitRename() },
            onRecover: { [weak self] entry in self?.recover(entry) },
            onRecoverBurial: { [weak self] burial in self?.recoverBurial(burial) },
            onDismissBurial: { [weak self] burial in self?.dismissBurial(burial) },
            onRelaunchDied: { [weak self] entry in
                guard let self else { return }
                VigilWorkspaces.shared.relaunchDied(name: entry.name)
                self.model.entries = self.buildEntries()
            },
            onDismissDied: { [weak self] entry in
                guard let self else { return }
                VigilWorkspaces.shared.dismissDied(name: entry.name)
                self.model.entries = self.buildEntries()
            })
        let hosting = NSHostingView(rootView: view.vigilLook(.regular))
        hosting.frame = NSRect(x: 0, y: 0, width: 1, height: 1)

        let panel = VigilOverviewPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = hosting

        let size = hosting.fittingSize
        panel.setFrame(
            NSRect(
                x: screen.midX - size.width / 2,
                y: screen.midY - size.height / 2,
                width: size.width,
                height: size.height),
            display: true)
        // Key WITHOUT activating the app: a nonactivating panel receives the
        // keyboard like Spotlight does, whatever app is active. Activating
        // here dragged a session window to the foreground under the panel,
        // and esc then left you in that window; the previous app keeps
        // activation the whole time and esc returns you to it. Choosing a
        // card is the moment ghostty activates (openAndHide), not the peek.
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel

        // A switcher is a moment, not a window: clicking anywhere else
        // dismisses it exactly like esc.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // While editing, losing key status is normal life (the
                    // character palette takes it to insert emoji), never a
                    // dismissal.
                    guard let self, !self.modalActive, !self.model.editing else { return }
                    self.hide()
                }
            }
        }

        // Switcher semantics: while the overview is up, arrows/enter/esc are
        // ours app-wide. The monitor dies with the panel.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // The kill confirmation owns the keyboard: pass everything
            // through so Enter/esc hit the alert's buttons, not us.
            if self.modalActive { return event }

            // The inline editor owns the keyboard: every key belongs to
            // its fields (Enter commits via onSubmit); esc alone is ours
            // and cancels the edit, not the overview.
            if self.model.editing {
                if event.keyCode == 53 { self.cancelRename(); return nil }
                return event
            }

            // The toggle shortcut closes from inside: while this panel is
            // key there is no surface to run the keybind, so the monitor
            // is the only one who can honor it. Read from config, never
            // hardcoded.
            if let config = VigilWorkspaces.shared.ghosttyApp?.config,
               let shortcut = config.keyboardShortcut(for: "vigil_overview"),
               Self.eventMatches(event, shortcut) {
                self.hide()
                return nil
            }

            // The configured undo shortcut works from inside the panel
            // (no surface here to run the keybind): exhume the last
            // kill and refresh the grid so it reappears in place.
            if let config = VigilWorkspaces.shared.ghosttyApp?.config,
               let shortcut = config.keyboardShortcut(for: "undo"),
               Self.eventMatches(event, shortcut) {
                (NSApp.delegate as? AppDelegate)?.undoManager.undo()
                self.model.entries = self.buildEntries()
                self.model.selection = min(self.model.selection, max(self.model.entries.count - 1, 0))
                self.refit()
                return nil
            }

            switch event.keyCode {
            case 123: self.model.move(-1); return nil // left
            case 124: self.model.move(1); return nil // right
            case 126: self.model.move(-self.model.columns); return nil // up
            case 125: self.model.move(self.model.columns); return nil // down
            case 45: self.createSession(); return nil // n
            case 3: self.toggleKeptOnTopSelected(); return nil // f: floating (on top)
            case 15: self.renameSelected(); return nil // r: rename session
            case 49: self.model.zoomed.toggle(); self.refit(); return nil // space
            case 51: self.removeSelected(); return nil // backspace
            case 53: // esc: leave the peek first, close second
                if self.model.zoomed {
                    self.model.zoomed = false
                    self.refit()
                } else {
                    self.hide()
                }
                return nil
            case 36, 76: // return, keypad enter
                if let entry = self.model.selected { self.activate(entry) }
                return nil
            default:
                return event
            }
        }
    }

    /// Human form of a config shortcut for the hint bar.
    static func displayShortcut(_ shortcut: KeyboardShortcut) -> String {
        var out = ""
        if shortcut.modifiers.contains(.control) { out += "⌃" }
        if shortcut.modifiers.contains(.option) { out += "⌥" }
        if shortcut.modifiers.contains(.shift) { out += "⇧" }
        if shortcut.modifiers.contains(.command) { out += "⌘" }
        return out + String(shortcut.key.character).uppercased()
    }

    private static func eventMatches(_ event: NSEvent, _ shortcut: KeyboardShortcut) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        var want: NSEvent.ModifierFlags = []
        if shortcut.modifiers.contains(.command) { want.insert(.command) }
        if shortcut.modifiers.contains(.shift) { want.insert(.shift) }
        if shortcut.modifiers.contains(.option) { want.insert(.option) }
        if shortcut.modifiers.contains(.control) { want.insert(.control) }
        guard mods == want else { return false }
        return (event.charactersIgnoringModifiers ?? "").lowercased()
            == String(shortcut.key.character).lowercased()
    }

    /// Drag & drop wrote a new entries order; mirror it into the sessions'
    /// order fields so it survives restarts. Stray windows keep their
    /// relative place only for this showing.
    private func persistOrder() {
        let manager = VigilWorkspaces.shared
        for (index, entry) in model.entries.enumerated() where manager.workspaces[entry.name] != nil {
            manager.setOrder(name: entry.name, order: index)
        }
    }

    /// Enter/click on a card: what it does depends on what the card IS.
    private func activate(_ entry: OverviewEntry) {
        switch entry.kind {
        case .window: openAndHide(entry)
        case .create: createSession()
        }
    }

    private func openAndHide(_ entry: OverviewEntry) {
        hide()
        // Windowed already has a window: just focus it. Background needs
        // open() to re-embed or resurrect. Place decides, not the class.
        if entry.place == .windowed, let controller = entry.controller {
            overviewLog.info("focus", ["workspace": entry.name])
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            overviewLog.info("open", ["workspace": entry.name])
            VigilWorkspaces.shared.open(name: entry.name)
        }
    }

    /// New session always rooted in HOME: a fresh scratch, never silently
    /// inheriting some other session's cwd (Adrian: `n` must not pick a random
    /// path).
    private func createSession() {
        hide()
        VigilWorkspaces.shared.newWorkspace(
            cwd: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    /// Edit the selected card's identity (emoji + label) IN PLACE: the
    /// editor floats over the card, no dialog, no focus trip. Enter commits
    /// (onSubmit → commitRename), esc cancels (the key monitor).
    private func renameSelected() {
        guard let entry = model.selected, entry.isWindow else { return }
        let manager = VigilWorkspaces.shared
        model.draft = VigilIdentityDraft(label: entry.label, emoji: entry.emoji ?? "")
        model.editContext = manager.workspaces[entry.name] != nil
            ? manager.identityContext(name: entry.name)
            : "title: \(entry.label)\nscreen:\n"
                + String((entry.controller?.focusedSurface?.cachedScreenContents.get() ?? "").suffix(1500))
        model.editRecents = manager.recentEmoji()
        model.editing = true
    }

    /// Enter in the editor: read the draft, write the session. Any
    /// registered session takes the full identity; only the safety-net
    /// unregistered window falls back to the runtime label.
    private func commitRename() {
        guard model.editing, let entry = model.selected, let draft = model.draft else { return }
        model.editing = false
        model.draft = nil
        let manager = VigilWorkspaces.shared
        let label = draft.label.trimmingCharacters(in: .whitespaces)
        if manager.workspaces[entry.name] != nil {
            manager.rename(
                name: entry.name,
                label: label.isEmpty ? entry.label : label,
                emoji: draft.emoji.isEmpty ? nil : draft.emoji)
        } else if let controller = entry.controller, !label.isEmpty {
            manager.renameStray(controller, label)
        }
        panel?.makeKeyAndOrderFront(nil)
        let keep = model.selection
        model.entries = buildEntries()
        model.selection = min(keep, max(model.entries.count - 1, 0))
        refit()
    }

    private func cancelRename() {
        model.editing = false
        model.draft = nil
        panel?.makeKeyAndOrderFront(nil)
    }

    /// Pin/unpin the selected window on top. A session stores the intent
    /// (works for background sessions too); a stray window is pure window level.
    private func toggleKeptOnTopSelected() {
        guard let entry = model.selected, entry.isWindow else { return }
        let manager = VigilWorkspaces.shared
        if manager.workspaces[entry.name] != nil {
            manager.toggleKeptOnTop(workspace: entry.name)
        } else if let controller = entry.controller {
            manager.toggleKeptOnTop(controller)
        }
        let keep = model.selection
        model.entries = buildEntries()
        model.selection = min(keep, max(model.entries.count - 1, 0))
    }

    /// Pull a killed session back out of its grace period, intact.
    private func recover(_ entry: OverviewEntry) {
        VigilWorkspaces.shared.exhume(entry.name)
        model.entries = buildEntries()
        model.selection = min(model.selection, max(model.entries.count - 1, 0))
        refit()
    }

    /// Recover a burial from the tray (back to a living session).
    private func recoverBurial(_ burial: VigilWorkspaces.Burial) {
        VigilWorkspaces.shared.exhume(burial.name)
        model.entries = buildEntries()
        model.selection = min(model.selection, max(model.entries.count - 1, 0))
        refit()
    }

    /// Dismiss a burial NOW: reap it immediately instead of waiting the grace.
    private func dismissBurial(_ burial: VigilWorkspaces.Burial) {
        VigilWorkspaces.shared.reapNow(burial.name)
        model.entries = buildEntries()
        model.selection = min(model.selection, max(model.entries.count - 1, 0))
        refit()
    }

    /// Backspace kills for real, whatever the card is: window + processes for
    /// live ones, tree release for held runtimes, registry drop always. The
    /// confirmation shows the thumbnail and the exact consequence, so you
    /// never kill blind.
    private func removeSelected() {
        guard let entry = model.selected, entry.isWindow else { return }
        let manager = VigilWorkspaces.shared

        let alert = NSAlert()
        alert.messageText = "\(entry.removeVerb.capitalized) \(entry.title)?"
        // Same truth as every other close: what actually dies is what holds
        // a tty right now, never the shell sitting at its prompt.
        let busy = manager.busyPrograms(of: entry.name)
        let dying = busy.isEmpty ? "Nothing is running in it." : "\(busy.joined(separator: ", ")) still running; it dies."
        var info: String
        switch entry.place {
        case .windowed: info = "The window closes. \(dying)"
        case .floating: info = "In the floating terminal; this is the kill. \(dying)"
        case .background: info = "Running in the background; this is the kill. \(dying)"
        }
        if let session = manager.workspaces[entry.name] {
            info = "cwd: \(session.cwd)\ntabs: \(max(session.tabs.count, 1)) panes: \(max(session.paneCount, 1))\n" + info
        }
        alert.informativeText = info
        if let thumb = entry.thumbnail { alert.icon = thumb }
        alert.alertStyle = entry.removeVerb == "forget" ? .warning : .critical
        alert.addButton(withTitle: entry.removeVerb.capitalized)
        alert.addButton(withTitle: "Cancel")

        modalActive = true
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        modalActive = false
        panel?.makeKeyAndOrderFront(nil)
        guard confirmed else { return }

        // Any registered session (any state) buries via kill(); killStray
        // is only for an unregistered window (safety net).
        if manager.workspaces[entry.name] != nil {
            manager.kill(name: entry.name)
        } else if let controller = entry.controller {
            manager.killStray(controller)
        }
        model.entries = buildEntries()
        guard !model.entries.isEmpty else { hide(); return }
        model.selection = min(model.selection, model.entries.count - 1)
        refit()
    }

    /// The panel is sized for its content at show(); after a card leaves,
    /// content shrinks and the frame must follow or the survivor floats in
    /// dead space. Columns re-derive from the new count, then the frame
    /// animates to the new fit, recentered.
    private func refit() {
        model.columns = min(model.entries.count, 4)
        guard let panel, let hosting = panel.contentView else { return }
        DispatchQueue.main.async {
            let size = hosting.fittingSize
            let screen = NSScreen.main?.visibleFrame ?? .zero
            panel.setFrame(
                NSRect(
                    x: screen.midX - size.width / 2,
                    y: screen.midY - size.height / 2,
                    width: size.width,
                    height: size.height),
                display: true,
                animate: true)
        }
    }

    private func hide() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

// MARK: Model

struct OverviewEntry: Identifiable {
    /// What the card IS: a window/session, a killed session resting in its
    /// grace (dimmed, countdown, recoverable), or the new-session tile.
    enum Kind {
        case window
        case create
    }

    let kind: Kind
    let name: String
    let label: String
    /// The session's emoji face; display ornament, never identity.
    let emoji: String?
    /// Where the session is displayed (derived by the manager at build).
    let place: VigilWorkspaces.Place
    let attention: VigilWorkspaces.Attention
    let thumbnail: NSImage?
    /// Pinned on top (Antinote-style); only meaningful for live windows.
    let keptOnTop: Bool

    var id: String { name }

    /// The display string everywhere a card/row names itself: face + label.
    var title: String {
        [emoji, label].compactMap { $0 }.joined(separator: " ")
    }

    var isWindow: Bool {
        if case .window = kind { return true }
        return false
    }

    /// The live controller behind this card, if any (windowed session: the
    /// session's selected tab).
    let controller: TerminalController?
    /// What the session is RUNNING right now (daemon tree files), compact.
    let running: [String]
    /// What died with a reboot and nobody re-armed (tombstones on disk).
    let died: [String]

    /// Every kill is a kill: daemons die at reap, wherever the session
    /// was displayed.
    var removeVerb: String { "kill" }

}

@MainActor
class OverviewModel: ObservableObject {
    @Published var entries: [OverviewEntry] = []
    @Published var selection: Int = 0
    /// Mouse location at the last hover-driven selection. Hover only steals
    /// the selection when the pointer actually MOVED, not when a card
    /// appears under a stationary cursor (leaving the peek, or the grid
    /// first showing): that was hijacking keyboard focus back to wherever
    /// the mouse happened to sit.
    var lastHoverLocation: NSPoint?

    /// True when the cursor genuinely moved since the last hover selection.
    func mouseMoved() -> Bool {
        let loc = NSEvent.mouseLocation
        defer { lastHoverLocation = loc }
        guard let last = lastHoverLocation else { return true }
        return abs(last.x - loc.x) > 1 || abs(last.y - loc.y) > 1
    }
    /// Peek-zoom (space): the selected card fills the panel, Quick Look
    /// style. Arrows keep working; space or esc returns to the grid.
    @Published var zoomed: Bool = false
    /// Inline identity editing of the SELECTED card (r / the pencil): the
    /// editor floats over the card's thumbnail; Enter commits, esc cancels.
    /// While editing the key monitor passes everything but esc through to
    /// the fields, and hover must not steal the selection out from under
    /// the edit.
    @Published var editing: Bool = false
    /// The draft the editor mutates; the commit reads it (single source of
    /// truth for whichever gesture ends the edit).
    var draft: VigilIdentityDraft?
    /// Sparkle context + reuse strip, computed once at edit start.
    var editContext: String = ""
    var editRecents: [String] = []
    /// Name of the entry being dragged for reorder, while a drag is live.
    var dragging: String?
    /// Cards per row; up/down arrows jump a whole row.
    var columns: Int = 4
    /// Display form of the configured `undo` shortcut (config-driven, shown
    /// only when one is bound).
    @Published var undoKey: String?
    /// Killed sessions in their grace period, rendered as a compact tray
    /// below the grid (out of the navigable grid, so a kill never reflows
    /// the live cards and each has its own unambiguous recover/dismiss).
    @Published var burials: [VigilWorkspaces.Burial] = []

    var selected: OverviewEntry? {
        entries.indices.contains(selection) ? entries[selection] : nil
    }

    func move(_ delta: Int) {
        guard !entries.isEmpty else { return }
        selection = (selection + delta + entries.count) % entries.count
    }
}

// MARK: View

struct OverviewView: View {
    @ObservedObject var model: OverviewModel
    let cardSize: CGSize
    let peekSize: CGSize
    let onReorder: () -> Void
    let onClose: () -> Void
    let onActivate: (OverviewEntry) -> Void
    let onKill: (OverviewEntry) -> Void
    let onKeepOnTop: (OverviewEntry) -> Void
    let onRename: (OverviewEntry) -> Void
    let onCommitRename: () -> Void
    let onRecover: (OverviewEntry) -> Void
    let onRecoverBurial: (VigilWorkspaces.Burial) -> Void
    let onDismissBurial: (VigilWorkspaces.Burial) -> Void
    let onRelaunchDied: (OverviewEntry) -> Void
    let onDismissDied: (OverviewEntry) -> Void

    var body: some View {
        InkStack(.gap(.lg), align: .center) {
            if model.zoomed, let selected = model.selected {
                peek(selected)
            } else {
                grid
            }

            // Killed sessions live in a compact tray, NOT the grid: a kill
            // never reflows the live cards, and each has its own recover
            // and a dismiss-now so it need not linger the full grace.
            if !model.burials.isEmpty { burialTray }
        }
        .fixedSize()
        // Close top-LEFT, macOS convention, OVERLAID on the same line as the
        // cards' name lane (a stacked header row was a band of dead space
        // above the grid).
        .overlay(alignment: .topLeading) {
            InkKeyedTool("Close", symbol: "xmark", key: "esc", action: onClose).frame(height: Self.lane)
        }
        .inkFloating(.dialog.pad(.sm).pad(.horizontal, .lg))
    }

    /// The line over a card that holds its name, and between two cards.
    private static let lane: CGFloat = 24
    private static let gap: CGFloat = 18

    private var burialTray: some View {
        InkStack(.gap(.sm), align: .center) {
            Text("Recently killed").ink(.label)
            InkInline(.gap(.sm)) {
                ForEach(model.burials, id: \.name) { burial in
                    InkInline(.group.gap(.edge)) {
                        Text([burial.emoji, burial.label].compactMap { $0 }.joined(separator: " "))
                            .ink(.body.weight(.semibold))
                            .lineLimit(1)
                            .frame(maxWidth: 130, alignment: .leading)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let left = max(0, Int(burial.deadline.timeIntervalSince(context.date).rounded()))
                            Text(burial.deadline == .distantFuture ? "recovered" : "\(left)s")
                                .ink(.body.face(.figures).ink(.tone(.warn)))
                        }
                        Button("Recover", systemImage: "arrow.uturn.backward") { onRecoverBurial(burial) }
                            .labelStyle(.titleAndIcon)
                            .buttonStyle(.ink(.prominent.tone(.warn)))
                        Button("Dismiss", systemImage: "xmark") { onDismissBurial(burial) }
                            .buttonStyle(.tool)
                            .inkTip("Dismiss now: kill immediately instead of waiting out the grace.")
                    }
                }
            }
        }
    }

    /// Quick Look-style peek: the selected session near-fullscreen. For a
    /// LIVE window the image re-captures a few times a second so the peek
    /// tracks the terminal in near real time (a background session has
    /// no live window, so it stays its frozen snapshot). Arrows still move
    /// the selection, so triage happens without leaving the peek.
    private func peek(_ entry: OverviewEntry) -> some View {
        InkStack(.gap(.edge), align: .center) {
            TimelineView(.periodic(from: .now, by: 0.3)) { _ in
                let live = entry.controller.flatMap(VigilWorkspaces.windowSnapshot)
                picture(live ?? entry.thumbnail)
            }
            .frame(width: peekSize.width, height: peekSize.height - 80)
            .ink(.workspacePicture)

            Text(entry.title).ink(.title).lineLimit(1)
        }
    }

    /// A workspace as it looks, whole, on the dark it is letterboxed by.
    private func picture(_ image: NSImage?) -> some View {
        Color.clear.overlay {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Text("no preview").ink(.body.ink(.white))
            }
        }
        .clipShape(ContainerRelativeShape())
    }

    private var grid: some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.fixed(cardSize.width), spacing: Self.gap),
                count: model.columns),
            spacing: Self.gap
        ) {
            ForEach(Array(model.entries.enumerated()), id: \.element.id) { index, entry in
                card(index: index, entry: entry)
            }
        }
    }

    // MARK: One card

    @ViewBuilder
    private func card(index: Int, entry: OverviewEntry) -> some View {
        let focused = index == model.selection
        // Editing is a MODE: the editor owns the card's top band alone; the
        // corner controls vanish for its duration (they collide otherwise,
        // and none of them belongs in the middle of a rename).
        let editingThis = focused && model.editing
        InkStack(.gap(.sm), align: .center) {
            // The lane ABOVE the thumbnail holds ONLY the name (+ rename).
            InkInline(.gap(.sm)) {
                if entry.isWindow {
                    Text(entry.title).ink(.body.weight(focused ? .semibold : .medium)).lineLimit(1)
                    InkKeyedTool("Edit emoji + name", symbol: "pencil", key: "r", fires: focused) { onRename(entry) }
                        .opacity(focused ? 1 : Self.elsewhere)
                }
            }
            .frame(width: cardSize.width, height: Self.lane)

            thumbnail(entry, focused: focused)
                .frame(width: cardSize.width, height: cardSize.height)
                .ink(.workspacePicture, on: focused)
                // Floating + kill top-RIGHT, on the picture.
                .overlay(alignment: .topTrailing) {
                    if entry.isWindow && !editingThis {
                        InkInline(.pad(.sm).gap(.xs)) {
                            InkKeyedTool(entry.keptOnTop ? "Kept on top. Click to stop." : "Keep on top",
                                         symbol: entry.keptOnTop ? "macwindow.on.rectangle" : "macwindow",
                                         key: "f", fires: focused) { onKeepOnTop(entry) }
                            InkKeyedTool("Kill", symbol: "trash", key: "⌫", fires: focused, tone: .bad) { onKill(entry) }
                        }
                        .inkOnPicture()
                        .opacity(focused ? 1 : Self.elsewhere)
                    }
                }
                // The identity editor floats over the card being edited
                // (topmost overlay: rename happens where you are already
                // looking, nothing competing above it).
                .overlay(alignment: .top) {
                    if editingThis, let draft = model.draft {
                        VigilIdentityEditor(
                            draft: draft,
                            context: model.editContext,
                            recents: model.editRecents,
                            onSubmit: onCommitRename)
                            .padding(10)
                    }
                }

            // What died with a reboot and nobody re-armed: the human decides,
            // one click. Relaunch types the exact captured command into the
            // pane it died in (only when its shell is idle); the explicit
            // click is the consent that makes replay acceptable.
            if !entry.died.isEmpty {
                InkInline(.gap(.sm)) {
                    InkInline(.detail.ink(.tone(.warn)).gap(.xs)) {
                        Image(systemName: "bolt.slash")
                        Text("died: " + entry.died.prefix(3).joined(separator: " · ")
                             + (entry.died.count > 3 ? " +\(entry.died.count - 3)" : ""))
                            .lineLimit(1)
                    }
                    Button("Relaunch") { onRelaunchDied(entry) }
                        .buttonStyle(.ink(.button.tone(.warn)))
                        .inkTip("Type each command back into the pane it died in (panes with an idle shell only).")
                    Button("Dismiss", systemImage: "xmark") { onDismissDied(entry) }
                        .buttonStyle(.tool)
                        .inkTip("Dismiss without relaunching.")
                }
                .controlSize(.small)
            }

            // One footer row, no dead space: LEFT is the truth lane (what
            // the session actually runs, from the daemons' live tree
            // files), RIGHT the peek hint (shown on focus). Height
            // reserved so focus never shifts.
            InkInline(.pad(.horizontal, .xs)) {
                Text(entry.running.prefix(4).joined(separator: " · ")
                     + (entry.running.count > 4 ? " +\(entry.running.count - 4)" : ""))
                    .ink(.code.ink(.muted))
                    .lineLimit(1)
                Spacer(minLength: 0)
                InkInline(.detail.gap(.xs)) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                    InkKey("space")
                    Text("peek")
                }
                .opacity(focused && entry.isWindow ? 1 : 0)
            }
            .frame(width: cardSize.width)
        }
        .onTapGesture { onActivate(entry) }
        .onHover { hovering in
            // Hover must not drag the selection out from under a live edit.
            if hovering && !model.editing && model.mouseMoved() { model.selection = index }
        }
        .modifier(DragReorder(entry: entry, model: model, onReorder: onReorder))
    }

    /// What the controls of a card nobody is on step back to.
    private static let elsewhere = 0.6

    /// The card's picture: its workspace as it looks, or the new-session tile.
    @ViewBuilder
    private func thumbnail(_ entry: OverviewEntry, focused: Bool) -> some View {
        switch entry.kind {
        case .create:
            Color.clear.overlay {
                InkStack(.gap(.edge), align: .center) {
                    Image(systemName: "plus").ink(.display.ink(.white))
                    InkInline(.gap(.xs)) {
                        InkKey("n")
                        Text("new workspace").ink(.body.ink(.white))
                    }
                }
            }

        case .window:
            picture(entry.thumbnail)
                // Attention lives BOTTOM-left; the titlebar strip owns the
                // top; the running readout (what the daemons actually host)
                // BOTTOM-right. State is words anyone can read, colour is
                // reinforcement, never the only carrier.
                .overlay(alignment: .bottomLeading) {
                    if entry.attention != .none {
                        let waits = entry.attention.rawValue >= VigilWorkspaces.Attention.input.rawValue
                        Text(waits ? "needs you" : "done").ink(.onPicture(waits ? .bad : .ok)).ink(.pad(.sm))
                    }
                }
        }
    }
}

/// Drag-to-reorder, but only for real windows: the create tile and buried
/// cards are not reorderable, so the modifier passes them through untouched.
private struct DragReorder: ViewModifier {
    let entry: OverviewEntry
    let model: OverviewModel
    let onReorder: () -> Void

    func body(content: Content) -> some View {
        if entry.isWindow {
            content
                .onDrag {
                    model.dragging = entry.name
                    return NSItemProvider(object: entry.name as NSString)
                }
                .onDrop(of: [UTType.text], delegate: CardDrop(
                    target: entry.name, model: model, onReorder: onReorder))
        } else {
            content
        }
    }
}

/// Live drag & drop reordering: cards shift while hovering (dropEntered)
/// and the final order persists on drop.
struct CardDrop: DropDelegate {
    let target: String
    let model: OverviewModel
    let onReorder: () -> Void

    func dropEntered(info: DropInfo) {
        MainActor.assumeIsolated {
            guard let dragging = model.dragging, dragging != target,
                  let from = model.entries.firstIndex(where: { $0.name == dragging }),
                  let to = model.entries.firstIndex(where: { $0.name == target })
            else { return }
            withAnimation {
                model.entries.move(
                    fromOffsets: IndexSet(integer: from),
                    toOffset: to > from ? to + 1 : to)
            }
            model.selection = min(model.selection, model.entries.count - 1)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            model.dragging = nil
            onReorder()
        }
        return true
    }
}
