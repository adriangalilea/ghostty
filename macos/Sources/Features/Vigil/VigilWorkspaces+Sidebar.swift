import AppKit
import AskKit
import Listen
import MachineStates
import Say
import SwiftUI
import GhosttyKit
import VigilHarness
import VigilWire

extension VigilWorkspaces {
    // MARK: Sidebar snapshot (the left bar's tree, one immutable read)

    /// Where you ARE in one window: its session, mounted tab row, focused
    /// pane. PER WINDOW: a sidebar asks for its own host, never the key
    /// window (every bar would paint the key window's chain, and focusing a
    /// pane in one window would relight the same rows in every other). Its
    /// own channel, read on every key-window and focus
    /// change without the snapshot's throttle: the chain must repaint the
    /// instant a tab is clicked, never a tick later.
    struct ActiveChain: Equatable {
        let session: String
        let tab: String?
        let pane: String?
    }

    func activeChain(in host: TerminalController? = nil) -> ActiveChain? {
        guard let front = host ?? (NSApp.keyWindow ?? NSApp.mainWindow)?.windowController as? TerminalController,
              let name = workspaceName(of: front) ?? mirroredWorkspace(of: front) else { return nil }
        let ids = Set(front.surfaceTree.compactMap(\.vigilAttachId)
            + (dockMap.object(forKey: front)?.views.compactMap(\.vigilAttachId) ?? []))
        // A remote viewport: the chain's ids are device-namespaced like the
        // remote rows'.
        if let (device, remote) = VigilRemote.shared.session(name) {
            let tab = (remote.tabs ?? []).first { !Set($0.paneIds).isDisjoint(with: ids) }
            let anchor = tab.flatMap { $0.panes.first?.id ?? $0.dock?.panes.first?.id }
            return ActiveChain(
                session: name,
                tab: anchor.map { Self.tabRowId(name, anchor: VigilRemote.compositeId(device, $0)) },
                pane: front.focusedSurface?.vigilAttachId.map { VigilRemote.compositeId(device, $0) })
        }
        guard let session = workspaces[name] else { return nil }
        let tab = session.tabs.first { !Set($0.paneIds).isDisjoint(with: ids) }
        let anchor = tab.flatMap { $0.panes.first?.id ?? $0.dock?.panes.first?.id }
        return ActiveChain(
            session: name,
            tab: anchor.map { Self.tabRowId(name, anchor: $0) },
            pane: front.focusedSurface?.vigilAttachId)
    }

    /// What the left bar's rows are built from, read in one pass on the main
    /// thread, where the registry, the views and the other Macs' directories
    /// live: values only, copied (the registry, the facts revision and each
    /// directory are copy-on-write). The rows are worked out from them off
    /// the main thread (`VigilSidebarSnapshots`, `SidebarBuilder`).
    func sidebarInputs() -> SidebarInputs {
        let sessions = workspaces.values.map { session -> SidebarInputs.Workspace in
            // Every live view of this session by pane id: member trees and
            // docks when windowed, held runtimes otherwise.
            var live = Set<String>()
            for runtime in runtimes(session) {
                for view in Array(runtime.tree) + (runtime.dock?.views ?? []) {
                    if let id = view.vigilAttachId { live.insert(id) }
                }
            }
            return SidebarInputs.Workspace(
                name: session.name, label: session.label, emoji: session.emoji, order: session.order,
                attention: session.attention, place: place(session.name), tabs: session.tabs, live: live, pinned: session.pinned)
        }
        let remote = VigilRemote.shared
        return SidebarInputs(
            workspaces: sessions,
            facts: facts,
            continuations: offlineContinuations(),
            remotes: remote.sidebarInputs(),
            moveRoot: moveRoot,
            moveDestinations: [(name: Self.thisMac, tickets: Array(moveTickets.values))]
                + remote.hosts.map { (name: $0.name, tickets: $0.moves) },
            home: NSHomeDirectory())
    }
    // MARK: Keep on top

    /// Keeps a live window on top of other windows, or stops (Antinote-style
    /// float-on-top + follow-across-spaces).
    func applyKeptOnTop(_ window: NSWindow, _ on: Bool) {
        window.level = on ? .floating : .normal
        window.collectionBehavior = on
            ? [.canJoinAllSpaces, .fullScreenAuxiliary]
            : [.managed]
    }

    /// Keep on top toggled for a session-less window (safety net): pure
    /// window level.
    func toggleKeptOnTop(_ controller: TerminalController) {
        guard let window = controller.window else { return }
        applyKeptOnTop(window, !isKeptOnTop(controller))
    }

    func isKeptOnTop(_ controller: TerminalController) -> Bool {
        controller.window?.level == .floating
    }

    /// Keep on top toggled for a SESSION by name, whatever its state. The
    /// intent is stored on the session (persisted) so it survives
    /// detach/quit/reboot, and a background session can be kept on top
    /// before it has a window; live windows get it applied immediately.
    func toggleKeptOnTop(workspace name: String) {
        guard workspaces[name] != nil else { return }
        workspaces[name]!.keptOnTop.toggle()
        let on = workspaces[name]!.keptOnTop
        for member in members(of: name) {
            if let window = member.window { applyKeptOnTop(window, on) }
        }
        persist()
    }

    /// First sync of a session window: freeze the default into the
    /// session (no persist; the next persist carries it).
    func stampSidebar(name: String, _ visible: Bool) {
        guard workspaces[name] != nil, workspaces[name]!.sidebar == nil else { return }
        workspaces[name]!.sidebar = visible
    }

    /// The window's sidebar visibility, stored on the session and synced
    /// to every member window of it.
    func setSidebar(name: String, _ visible: Bool) {
        guard workspaces[name] != nil else { return }
        workspaces[name]!.sidebar = visible
        persist()
    }

    // MARK: Pin

    /// Pins or unpins the workspace `name` (no `part`), the tab of its pane
    /// `anchor`, or that pane: stored in the registry, on the thing itself
    /// (it moves with it), where every sidebar, the phone and the hub's
    /// board read it (`Directory.pinned`). False when the workspace does not
    /// hold what is named.
    @discardableResult
    func setPinned(workspace name: String, anchor: String = "", part: Registry.Workspace.Part? = nil, _ on: Bool) -> Bool {
        guard let tabs = workspaces[name]?.tabs else { return false }
        switch part {
        case nil:
            workspaces[name]!.pinned = on
        case .tab?:
            guard let index = tabs.firstIndex(where: { $0.paneIds.contains(anchor) }) else { return false }
            workspaces[name]!.tabs[index].pinned = on ? true : nil
        case .pane?:
            guard tabs.contains(where: { $0.paneIds.contains(anchor) }), editPane(anchor, { $0.pinned = on ? true : nil }) else { return false }
        }
        sidebarLog.info(on ? "pinned" : "unpinned", ["workspace": name, "anchor": anchor, "part": part?.rawValue ?? "workspace"])
        persist()
        NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
        return true
    }

    /// Edit a pane where the registry holds it (a tab's split or its dock),
    /// in any workspace. False when nothing owns it.
    @discardableResult
    func editPane(_ pane: String, _ edit: (inout Registry.Pane) -> Void) -> Bool {
        var landed = false
        for (name, session) in workspaces {
            var tabs = session.tabs
            var hit = false
            for index in tabs.indices {
                for pindex in tabs[index].panes.indices where tabs[index].panes[pindex].id == pane {
                    edit(&tabs[index].panes[pindex])
                    hit = true
                }
                if var dock = tabs[index].dock {
                    for dindex in dock.panes.indices where dock.panes[dindex].id == pane {
                        edit(&dock.panes[dindex])
                        hit = true
                    }
                    tabs[index].dock = dock
                }
            }
            // Evaluate fully, THEN assign (the exclusivity rule).
            if hit {
                workspaces[name]?.tabs = tabs
                landed = true
            }
        }
        return landed
    }

    /// Whether a session is kept on top (its stored intent).
    func workspaceKeptOnTop(_ name: String) -> Bool {
        workspaces[name]?.keptOnTop ?? false
    }

    /// Keep on top toggled for the front window (menu + keybind entry point).
    func toggleKeptOnTopFront() {
        guard let controller = TerminalController.preferredParent else { return }
        if let name = workspaceName(of: controller) {
            toggleKeptOnTop(workspace: name)
        } else {
            toggleKeptOnTop(controller)
        }
        // Refresh the titlebar mark so the float icon reflects the new state
        // now, not on the next focus change.
        syncWindowMarks()
    }

}
