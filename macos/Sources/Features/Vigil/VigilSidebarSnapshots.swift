import AppKit
import Combine
import Foundation
import VigilWire

/// The left bar's rows, one set for every window's bar: read on the main
/// thread in one pass (`VigilWorkspaces.sidebarInputs`: values only), built
/// on a queue of their own (`SidebarBuilder`), published back on main, where
/// each bar takes them (`VigilSidebarModel.apply`). Built on the main thread
/// by every bar, once per window, they took 25-35 ms of it about 13 times a
/// minute on a Mac with 30 panes in 20 workspaces: 3-4 frames each at 120 Hz.
@MainActor
final class VigilSidebarSnapshots {
    static let shared = VigilSidebarSnapshots()

    /// Only the presentation sleeps. The directory, attention, the status
    /// item and phone activity continue to follow their own inputs.
    @Published private(set) var visible = false
    @Published private(set) var onScreen: Set<String> = []

    private func readPresence() {
        var ids = Set<String>()
        for controller in TerminalController.all where controller.window?.isVisible == true {
            ids.formUnion(VigilBars.shared.panesOnScreen(in: controller))
        }
        if ids != onScreen { onScreen = ids }
    }

    private var asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
    private var checking = false
    private var firstCheck = true
    private var discardedThrough: UInt64 = 0

    private init() {
        VigilWorkspaces.onPresenceInputs { [weak self] in self?.checkVisibility() }
        let center = NSWorkspace.shared.notificationCenter
        for (name, sleeping) in [(NSWorkspace.screensDidSleepNotification, true),
                                 (NSWorkspace.screensDidWakeNotification, false)] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.asleep = sleeping
                    self?.checkVisibility()
                }
            }
        }
        checkVisibility()
    }

    private var hasReader: Bool {
        !asleep && !NSApp.isHidden && NSApp.windows.contains { window in
            (window.windowController is TerminalController || window === VigilMessagesPanel.shown)
                && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }
    }

    // Window notifications can precede the change they announce. Check
    // once next turn, even when several windows move together.
    private func checkVisibility() {
        guard !checking else { return }
        checking = true
        DispatchQueue.main.async { [self] in
            checking = false
            let seen = hasReader
            if firstCheck || seen != visible {
                firstCheck = false
                sidebarLog.info("visibility", ["hasReader": seen, "asleep": asleep])
            }
            if seen { readPresence() }
            if seen != visible {
                visible = seen
                if !seen {
                    discardedThrough = captures
                    again = false
                    return
                }
                request()
            }
        }
    }

    /// The rows last built; capture 0 until the first build lands.
    @Published private(set) var built = SidebarBuilt()

    /// Reads taken so far. A bar that changed its rows by hand (a drag's
    /// preview, committed) waits for rows read after the commit.
    private(set) var captures: UInt64 = 0
    private var scheduled = false
    private var building = false
    private var again = false
    private var revision: UInt64 = 0
    private let queue = DispatchQueue(label: "vigil.sidebar.rows", qos: .userInitiated)
    /// Used on `queue` alone.
    private let builder = SidebarBuilder()

    /// Rows read from how things stand once this turn is over: every ask
    /// within a turn (each window's bar hears the same notification) is one
    /// read, and asks while a build runs are one read after it.
    func request() {
        guard visible, !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [self] in
            scheduled = false
            guard visible, hasReader else { return }
            if building {
                again = true
            } else {
                start()
            }
        }
    }

    private func start() {
        let began = ContinuousClock.now
        let inputs = VigilWorkspaces.shared.sidebarInputs()
        let read = ContinuousClock.now - began
        if read > .milliseconds(2) {
            sidebarLog.info("snapshot read slow", ["took": read])
        }
        captures += 1
        let capture = captures
        building = true
        let builder = builder
        let last = built.rows
        queue.async {
            let began = ContinuousClock.now
            let rows = builder.build(inputs)
            let changed = rows != last
            let writers = changed ? ConversationCards.writerProblems(rows.flatMap { row in
                row.tabs.flatMap(\.panes).compactMap { pane in
                    pane.liveConversation.map { ($0, row.host?.name ?? "this Mac", pane.paneId ?? VigilRemote.split(pane.id)?.name ?? pane.id) }
                }
            }) : [:]
            let took = ContinuousClock.now - began
            if took > .milliseconds(100) {
                sidebarLog.info("snapshot built slow", ["took": took])
            }
            DispatchQueue.main.async { [self] in
                finish(capture: capture, rows: changed ? rows : nil, writers: writers)
            }
        }
    }

    /// `rows`: nil when they are the same as the last built.
    private func finish(capture: UInt64, rows: [VigilWorkspaces.SidebarWorkspaceRow]?, writers: [ConversationRef: ConversationProblem]) {
        building = false
        defer {
            if again {
                again = false
                request()
            }
        }
        guard visible, capture > discardedThrough, hasReader else { return }
        var next = built
        next.capture = capture
        if let rows {
            revision += 1
            next.revision = revision
            sidebarLog.info("rows revision", ["revision": revision, "workspaces": rows.count])
            readPresence()
            next.rows = rows
            next.conversationTitles = [:]
            for row in rows {
                for tab in row.tabs {
                    for pane in tab.panes {
                        if let id = pane.conversation, next.conversationTitles[id] == nil {
                            next.conversationTitles[id] = pane.title
                        }
                    }
                }
            }
            next.writerProblems = writers
            // Messages names its panes from these very rows.
            VigilMessageStore.shared.rows(rows)
        }
        built = next
    }
}
