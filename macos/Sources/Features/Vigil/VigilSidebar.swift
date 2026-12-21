import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import VigilWire

/// The left bar: the session tree. Every session, wherever displayed,
/// → its tabs → their panes (splits AND dock tenants), each pane wearing
/// its program (argv truth from its daemon's tree file) and its continuous
/// AgentState; collapsed nodes roll state up (max by blocked > working >
/// done > idle). Click a row to land in it; arrows/enter/esc when the bar
/// holds the keyboard (click its background to give it the keyboard).
@MainActor
final class VigilSidebarHost: NSVisualEffectView {
    var widthConstraint: NSLayoutConstraint!
    let model = VigilSidebarModel()
    private weak var controller: TerminalController?

    init(controller: TerminalController) {
        self.controller = controller
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        material = .sidebar
        blendingMode = .behindWindow
        state = .followsWindowActiveState

        model.hostController = controller
        model.returnFocus = { [weak self] in
            guard let self, let controller = self.controller,
                  let surface = controller.focusedSurface else { return }
            self.window?.makeFirstResponder(surface)
        }

        let hosting = NSHostingView(rootView: VigilSidebarView(model: model))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)

        let handle = VigilDragHandle(
            base: { VigilBars.shared.sidebarWidth },
            apply: { VigilBars.shared.sidebarWidth = $0 },
            flip: false)
        handle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(handle)

        // The same divider every split wears: the sidebar is a pane too.
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            // Up to the divider: the drag handle lies over the tree's own
            // margin, so the tree's two sides are inset alike.
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
            handle.trailingAnchor.constraint(equalTo: trailingAnchor),
            handle.topAnchor.constraint(equalTo: topAnchor),
            handle.bottomAnchor.constraint(equalTo: bottomAnchor),
            handle.widthAnchor.constraint(equalToConstant: 5),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Control mode's visible affordance: the ring says "input is grabbed".
    func setControlActive(_ active: Bool) {
        wantsLayer = true
        layer?.borderWidth = active ? 2 : 0
        layer?.borderColor = NSColor.systemYellow.withAlphaComponent(0.55).cgColor
    }

    override var acceptsFirstResponder: Bool { true }

    /// The cursor (selection ring) exists only while the bar owns the
    /// keyboard: first-responder status IS the truth, so control mode,
    /// ⌘⇧B and a background click all light it, and landing anywhere
    /// (focus returns to the terminal) extinguishes it.
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            model.keyboardActive = true
            model.ensureSelection()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { model.keyboardActive = false }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    // Native View → font-size actions resolve through the first responder.
    // When the sidebar owns the keyboard, its text and hit areas zoom together.
    @IBAction func increaseFontSize(_ sender: Any) { VigilSidebarSize.change(by: 1) }
    @IBAction func decreaseFontSize(_ sender: Any) { VigilSidebarSize.change(by: -1) }
    @IBAction func resetFontSize(_ sender: Any) { VigilSidebarSize.reset() }

    override func keyDown(with event: NSEvent) {
        if model.hintMode {
            switch event.keyCode {
            case 53: // esc: out of hints, and out of control mode with them
                model.exitHintMode()
                model.onLeaveControl?()
            case 36: // return: commit the typed hint, else the selection
                if model.hintBuffer.isEmpty { model.activateSelection() } else { model.commitHint() }
            case 41: model.jumpAttention()  // ; = attention head
            case 126: model.move(-1)
            case 125: model.move(1)
            case 123: model.collapseSelection()
            case 124: model.expandSelection()
            default:
                if let chars = event.charactersIgnoringModifiers?.lowercased(),
                   chars.count == 1, chars.first!.isLetter {
                    model.hintType(chars)
                } else {
                    VigilSummon.cue(.knock)
                }
            }
            return
        }
        switch event.keyCode {
        case 126: model.move(-1)          // up
        case 125: model.move(1)           // down
        case 123: model.collapseSelection() // left
        case 124: model.expandSelection()   // right
        case 36: model.activateSelection()  // return
        case 3: model.enterHintMode()       // f = jump hints (helix gw)
        case 41: model.jumpAttention()      // ; = attention head
        case 53:                            // esc: back to the terminal
            model.returnFocus?()
            model.onLeaveControl?()
        default: super.keyDown(with: event)
        }
    }
}

/// Collapse state: ONE app-wide store, observed by every sidebar. Every
/// window (native tabs included - each tab IS a window) hosts its own
/// sidebar instance; per-model copies of this state diverge (each model
/// reading UserDefaults at ITS init and writing the whole set back, last
/// writer clobbering the rest), and landing in a sibling tab-window then
/// swaps in a sidebar with a different idea of what is collapsed.
@MainActor
final class VigilSidebarCollapse: ObservableObject {
    static let shared = VigilSidebarCollapse()
    @Published var sessions: Set<String> {
        didSet { UserDefaults.standard.set(Array(sessions), forKey: "vigil.sidebar.collapsed") }
    }
    @Published var tabs: Set<String> {
        didSet { UserDefaults.standard.set(Array(tabs), forKey: "vigil.sidebar.collapsedTabs") }
    }
    /// Each Mac's group, folded under its header: another Mac keyed by its
    /// tether root, this one by `here`.
    static let here = "here"
    @Published var hosts: Set<String> {
        didSet { UserDefaults.standard.set(Array(hosts), forKey: "vigil.sidebar.collapsedHosts") }
    }

    private init() {
        sessions = Set(UserDefaults.standard.stringArray(forKey: "vigil.sidebar.collapsed") ?? [])
        tabs = Set(UserDefaults.standard.stringArray(forKey: "vigil.sidebar.collapsedTabs") ?? [])
        hosts = Set(UserDefaults.standard.stringArray(forKey: "vigil.sidebar.collapsedHosts") ?? [])
    }
}

/// The sidebar's state: an immutable snapshot of the session tree plus the
/// UI-only bits (selection per window; collapse via the shared store).
@MainActor
final class VigilSidebarModel: ObservableObject {
    @Published private(set) var rows: [VigilWorkspaces.SidebarWorkspaceRow] = []
    /// This Mac's header, over its own rows: its name and its facts as its
    /// app last wrote them (`VigilMachine.here`).
    @Published private(set) var here = VigilWorkspaces.SidebarWorkspaceRow.HostHeader(name: VigilWorkspaces.thisMac)
    private(set) var conversationTitles: [String: String] = [:]
    private(set) var writerProblems: [ConversationRef: ConversationProblem] = [:]
    /// The keyboard CURSOR: the row enter/collapse/expand would hit. It is
    /// NOT "where you are" (that's the derived active chain in the rows);
    /// it renders only while the bar owns the keyboard (keyboardActive).
    @Published var selection: String?
    /// True while the bar is first responder (control mode, ⌘⇧B, or a
    /// background click): the only time the cursor ring is visible.
    @Published var keyboardActive = false
    /// Views into the shared collapse store: every sidebar reads and
    /// writes the same truth (the view observes the store for updates).
    var collapsedSessions: Set<String> {
        get { VigilSidebarCollapse.shared.sessions }
        set { VigilSidebarCollapse.shared.sessions = newValue }
    }
    var collapsedTabs: Set<String> {
        get { VigilSidebarCollapse.shared.tabs }
        set { VigilSidebarCollapse.shared.tabs = newValue }
    }
    var returnFocus: (() -> Void)?
    /// Set while control mode owns the keyboard: any landing (hint jump,
    /// click, enter, esc) calls it to hand input back to the terminal.
    var onLeaveControl: (() -> Void)?
    /// The window this sidebar lives in: the viewport that shapeshifts.
    weak var hostController: TerminalController?

    init() {
        builtRows = VigilSidebarSnapshots.shared.$built.sink { [weak self] built in
            MainActor.assumeIsolated { self?.apply(built) }
        }
        // SwiftUI builds a row's menu again whenever the row draws, which
        // closes any submenu open in it: while a menu tracks, the bar holds
        // what it draws, and takes the latest the moment the menu closes.
        let center = NotificationCenter.default
        menuWatches = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.menusTracking += 1
                    if self.menusTracking == 1 { self.menuOpening.revision += 1 }
                }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.menusTracking = max(0, self.menusTracking - 1)
                    if self.menusTracking == 0 { self.refresh(immediate: true, reason: "menu closed") }
                }
            },
        ]
        refresh()
    }

    /// Menus tracking now (a submenu tracks inside its menu: both count).
    final class MenuOpening: ObservableObject {
        @Published var revision: UInt64 = 0
    }

    let menuOpening = MenuOpening()
    private var menusTracking = 0
    private var menuWatches: [NSObjectProtocol] = []

    private var builtRows: AnyCancellable?
    /// The built rows this bar shows (`SidebarBuilt.revision`); 0 when its
    /// rows are not built ones (a drag's preview reordered them).
    private var appliedRevision: UInt64 = 0
    /// The built rows last said to be held back by a drag or a menu.
    private var heldRevision: UInt64 = 0
    /// A committed drag's preview stands until rows read after the commit
    /// land (`VigilSidebarSnapshots.captures` at the commit).
    private var previewUntil: UInt64?

    // MARK: Sections (the switch at the bar's top)

    /// What the bar lists: the workspace tree, or every chat. Per window:
    /// switching one window's bar never moves another's.
    enum Section: String { case workspaces, messages }
    @Published var section: Section = .workspaces
    /// The chat chosen in Messages (`ChatID.raw`).
    @Published private(set) var chat: String?

    /// Choosing a chat opens it: beside its agent's pane in this window, or
    /// in the Messages window (`VigilMessagesPanel.open`).
    func choose(chat: String?) {
        self.chat = chat
        guard let chat else { return }
        guard let controller = hostController else {
            return messagesLog.warn("chat chosen in a bar with no window", ["chat": chat])
        }
        VigilMessagesPanel.open(chat: chat, in: controller)
    }

    /// Where a pane sits in this bar's tree.
    struct Place {
        let row: VigilWorkspaces.SidebarWorkspaceRow
        let tab: VigilWorkspaces.SidebarTab
        let pane: VigilWorkspaces.SidebarPane
        /// Its tab is a row of its own (a workspace of one unnamed tab has none).
        var tabShown: Bool { row.soleTab == nil }
        var paneRow: String { "\(tab.id)#\(pane.id)" }
    }

    /// A pane of this Mac among the rows, by its daemon id.
    func place(ofPane id: String) -> Place? {
        for row in rows {
            for tab in row.tabs {
                if let pane = tab.panes.first(where: { $0.paneId == id }) { return Place(row: row, tab: tab, pane: pane) }
            }
        }
        return nil
    }

    enum Level { case workspace, tab, pane }

    /// A pane's chat's header pressed: the bar shows the workspaces with
    /// the place unfolded, and the window goes there as a press on that row
    /// does.
    func go(to level: Level, of place: Place) {
        section = .workspaces
        VigilSidebarCollapse.shared.hosts.remove(VigilSidebarCollapse.here)
        collapsedSessions.remove(place.row.id)
        if level == .pane { collapsedTabs.remove(place.tab.id) }
        switch level {
        case .workspace:
            activate(.init(id: place.row.id, kind: .session(place.row.id)))
        case .tab:
            activate(.init(id: place.tab.id, kind: .tab(name: place.row.id, anchor: place.tab.anchor, id: place.tab.id)))
        case .pane:
            activate(.init(id: place.paneRow, kind: .pane(name: place.row.id, paneId: place.pane.navigationId)))
        }
        messagesLog.info("chat head pressed", ["to": "\(level)", "pane": place.pane.id])
    }

    /// Where you are: its own instant channel (see ActiveChain).
    @Published private(set) var focus: VigilWorkspaces.ActiveChain?

    func refreshFocus() {
        guard VigilSidebarSnapshots.shared.visible else { return }
        let fresh = VigilWorkspaces.shared.activeChain(in: hostController)
        if fresh != focus { focus = fresh }
    }

    func isFront(_ row: VigilWorkspaces.SidebarWorkspaceRow) -> Bool { focus?.session == row.id }
    func isFront(_ tab: VigilWorkspaces.SidebarTab) -> Bool { focus?.tab == tab.id }
    func isFocused(_ pane: VigilWorkspaces.SidebarPane) -> Bool {
        pane.navigationId != nil && focus?.pane == pane.navigationId
    }

    private var lastRefresh: Date = .distantPast
    private var refreshQueued = false
    private var stormWindowStart: Date = .distantPast
    private var stormCount = 0
    private var stormSources: [String: Int] = [:]

    /// Coalesced + throttled: any number of triggers (ticker, state
    /// notifications, bar syncs) collapse into at most ~4 snapshots/s.
    /// The rows are built off the main thread (`VigilSidebarSnapshots`) and
    /// land through `apply`; an unthrottled storm of reads would still
    /// saturate the main thread and starve the runloop so hard that launch
    /// restore never runs. `immediate` bypasses the
    /// throttle for human-rate triggers (a key-window or focus change):
    /// the tree must repaint with the click, never a tick later.
    func refresh(immediate: Bool = false, reason: String = "action") {
        guard VigilSidebarSnapshots.shared.visible, menusTracking == 0 else { return }
        // Storm tripwire on RATE, not lifetime count: the cumulative
        // version screamed !! every ~17 min of NORMAL use, training the
        // marker to be ignored. The real storm was hundreds of calls/s.
        let now = Date()
        if now.timeIntervalSince(stormWindowStart) > 10 {
            stormWindowStart = now
            stormCount = 0
            stormSources.removeAll(keepingCapacity: true)
        }
        stormCount += 1
        stormSources[reason, default: 0] += 1
        if stormCount == 200 {
            sidebarLog.error("refresh storm", ["calls": 200, "window": Duration.seconds(10), "sources": stormSources])
        }
        guard immediate || now.timeIntervalSince(lastRefresh) >= 0.25 else {
            if !refreshQueued {
                refreshQueued = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self else { return }
                    self.refreshQueued = false
                    self.refresh(reason: "coalesced")
                }
            }
            return
        }
        lastRefresh = now
        let began = ContinuousClock.now
        // Focus re-derives under the same gate: the INSTANT focus channel
        // is refresh(immediate:) from focusDidChange/didBecomeKey; the
        // throttled path must not re-walk windows 20×/s under a rename
        // storm.
        refreshFocus()
        // A live drag owns the row order; built rows would clobber the
        // preview. Staleness guard: a drag cancelled OUTSIDE the bar (no
        // delegate fires) un-dims and reverts within a tick or two.
        if draggingItem != nil {
            if Date().timeIntervalSince(dragStarted) > 3 {
                draggingItem = nil
            } else {
                return
            }
        }
        let snapshots = VigilSidebarSnapshots.shared
        snapshots.request()
        apply(snapshots.built)
        let freshHere = VigilWorkspaces.SidebarWorkspaceRow.HostHeader(
            name: VigilWorkspaces.thisMac, machine: VigilMachine.here)
        if freshHere != here { here = freshHere }
        let histories = VigilWorkspaces.shared.savedMoveHistories.values.filter { !$0.pending.isEmpty }.sorted { $0.id.uuidString < $1.id.uuidString }
        if histories != moveHistories { moveHistories = histories }
        let warnings = VigilWorkspaces.shared.pendingMoveWarnings
        if warnings != moveWarnings { moveWarnings = warnings }
        let freshBurials = VigilWorkspaces.shared.sidebarBurials()
        if freshBurials != burials { burials = freshBurials }
        let hint = VigilWorkspaces.shared.nextAskHint()
        if hint != followHint { followHint = hint }
        let took = ContinuousClock.now - began
        if took > .milliseconds(2) {
            sidebarLog.info("refresh slow", ["took": took, "reason": reason])
        }
    }

    /// Built rows land (`VigilSidebarSnapshots`): this bar shows them,
    /// unless a drag owns the order.
    private func apply(_ built: SidebarBuilt) {
        guard VigilSidebarSnapshots.shared.visible else { return }
        guard draggingItem == nil, menusTracking == 0 else {
            // This bar keeps what it draws while a drag or a menu holds it:
            // said once per build it did not take, so a dot that stands
            // while its state moved names the hold.
            if built.revision != appliedRevision, built.revision != heldRevision {
                heldRevision = built.revision
                sidebarLog.info("rows held", ["window": hostController?.window?.windowNumber, "revision": built.revision,
                                               "drag": draggingItem != nil, "menus": menusTracking])
            }
            return
        }
        if let held = previewUntil {
            guard built.capture > held else { return }
            previewUntil = nil
        } else if built.revision == appliedRevision {
            return
        }
        appliedRevision = built.revision
        let fresh = built.rows
        // Each dot that moves, as this sidebar draws it: with the facts'
        // own "state taken" line, a dot that lags its file names the
        // step it lagged in (2026-10-30, two dots stale for minutes).
        // Every window has a bar of its own: `window` says which one drew
        // it, `capture` the read its rows were built from.
        let before = Dictionary(rows.flatMap(\.tabs).flatMap(\.panes).map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        for pane in fresh.flatMap(\.tabs).flatMap(\.panes) where before[pane.id].map({ $0 != pane.state }) ?? false {
            sidebarLog.info("dot", ["pane": pane.id, "was": before[pane.id]??.rawValue ?? "none",
                                     "now": pane.state?.rawValue ?? "none",
                                     "window": hostController?.window?.windowNumber, "capture": built.capture])
        }
        conversationTitles = built.conversationTitles
        writerProblems = built.writerProblems
        rows = fresh
    }

    /// The ⌘⇧J affordance (auto-follow off): the queue's head, re-derived
    /// on every refresh, so visiting it rolls the hint to the next.
    @Published private(set) var followHint: VigilWorkspaces.AskHint?

    /// The sticky bottom tray: killed sessions living out their grace.
    @Published private(set) var moveHistories: [SavedMoveHistory] = []
    @Published private(set) var moveWarnings: [String] = []
    @Published private(set) var burials: [VigilWorkspaces.SidebarBurial] = []

    /// The tray's per-second countdown, and nothing else: re-derive the
    /// burial rows without paying a tree snapshot.
    func refreshBurials() {
        guard menusTracking == 0 else { return }
        let fresh = VigilWorkspaces.shared.sidebarBurials()
        if fresh != burials { burials = fresh }
    }

    /// Keyboard entry (⌘⇧B lands here): something must be selected. A
    /// dead or missing cursor snaps to where you ARE (the active session),
    /// so navigation always starts from the room you're standing in.
    func ensureSelection() {
        if selection == nil || !visibleItems.contains(where: { $0.id == selection }) {
            selection = focus?.session ?? visibleItems.first?.id
        }
    }

    // MARK: Jump hints (helix gw for the tree)

    /// Positional labels, PLAIN alphabetical in list order (first session
    /// `a`, second `b`), assigned to the actual JUMP TARGETS: leaves.
    /// Non-branching chains collapse (a session with one pane is just
    /// `a`), so the label set is prefix-free by construction and typing
    /// never needs timers: the moment the input matches exactly ONE
    /// candidate, even mid-label, it fires. Nothing auto-selects while
    /// ambiguity remains; an invalid letter beeps and is ignored.
    @Published var hintMode = false
    @Published var hintBuffer = ""
    @Published private(set) var hintLabels: [String: String] = [:]

    private static let hintAlphabet = Array("abcdefghijklmnopqrstuvwxyz")

    private static func hintLetter(_ index: Int) -> String {
        index < hintAlphabet.count ? String(hintAlphabet[index]) : "z"
    }

    func enterHintMode() {
        rebuildHintLabels()
        hintBuffer = ""
        hintMode = true
    }

    /// EVERY row wears its letter, parents included (session `a`, tab
    /// `ab`, pane `abc`, plain alphabetical in list order). Collapsed
    /// parents hide their children's labels until opened.
    private func rebuildHintLabels() {
        var labels: [String: String] = [:]
        for (i, row) in rows.enumerated() {
            let s = Self.hintLetter(i)
            labels[row.id] = s
            guard !collapsedSessions.contains(row.id) else { continue }
            if let tab = row.soleTab {
                for (k, pane) in tab.panes.enumerated() {
                    labels["\(tab.id)#\(pane.id)"] = s + Self.hintLetter(k)
                }
                continue
            }
            for (j, tab) in row.tabs.enumerated() {
                let t = s + Self.hintLetter(j)
                labels[tab.id] = t
                guard !collapsedTabs.contains(tab.id) else { continue }
                for (k, pane) in tab.panes.enumerated() {
                    labels["\(tab.id)#\(pane.id)"] = t + Self.hintLetter(k)
                }
            }
        }
        hintLabels = labels
    }

    func exitHintMode() {
        hintMode = false
        hintBuffer = ""
        hintLabels = [:]
    }

    func hintType(_ char: String) {
        let candidate = hintBuffer + char
        guard hintLabels.contains(where: { $0.value.hasPrefix(candidate) }) else {
            VigilSummon.cue(.knock) // invalid letter: ignored, buffer stands
            return
        }
        hintBuffer = candidate
        resolveHintBuffer()
    }

    /// The buffer's meaning, in order: a COLLAPSED parent's letter OPENS
    /// it (children get labels, typing continues); an expanded parent
    /// with ONE labeled descendant fires that descendant (a lone claude
    /// is one letter away); with several, their letters disambiguate and
    /// return commits the parent itself; a unique match always fires.
    private func resolveHintBuffer() {
        let matches = hintLabels.filter { $0.value.hasPrefix(hintBuffer) }
        if let exact = matches.first(where: { $0.value == hintBuffer }) {
            let id = exact.key
            if collapsedSessions.contains(id) {
                collapsedSessions.remove(id)
                rebuildHintLabels()
                return
            }
            if collapsedTabs.contains(id) {
                collapsedTabs.remove(id)
                rebuildHintLabels()
                return
            }
            let descendants = matches.filter { $0.value != hintBuffer }
            if descendants.isEmpty {
                activateHint(id)
            } else if descendants.count == 1, let only = descendants.first {
                activateHint(only.key)
            }
            return
        }
        if matches.count == 1, let only = matches.first {
            activateHint(only.key)
        }
    }

    func commitHint() {
        if let exact = hintLabels.first(where: { $0.value == hintBuffer }) {
            activateHint(exact.key)
        } else {
            VigilSummon.cue(.knock)
        }
    }

    private func activateHint(_ id: String) {
        exitHintMode()
        guard let item = visibleItems.first(where: { $0.id == id }) else { return }
        activate(item)
    }

    /// Direct access to the attention FIFO's head: the most urgent session
    /// shapeshifts into this window.
    func jumpAttention() {
        exitHintMode()
        guard let name = VigilWorkspaces.shared.mostUrgentName else {
            VigilSummon.cue(.knock)
            return
        }
        selection = name
        VigilWorkspaces.shared.follow(name, in: hostController)
        onLeaveControl?()
    }

    // MARK: The geometry map (one source of truth for hover, click, drop)

    /// Row frames in the "vigilTree" space, written DIRECTLY by each row's
    /// onGeometryChange (no preference reduce — see the view's reportHit).
    /// Deliberately not @Published: geometry answers pointer questions, it
    /// must never re-render the tree. All pointer questions resolve here:
    /// hover highlight, click dispatch and drop targeting share this ONE
    /// lookup, so they cannot disagree with each other or with the pixels.
    private var hitRows: [String: VigilHitRow] = [:]

    func reportHit(_ row: VigilHitRow) {
        hitRows[row.id] = row
    }

    /// A view withdraws only its own report. SwiftUI does not order a dying
    /// twin's onDisappear against the incoming same-id view's first
    /// geometry report: the frame in the map is the newcomer's whichever
    /// came first, and the twin's withdrawal finds another owner there.
    func dropHit(_ id: String, owner: UUID) {
        guard hitRows[id]?.owner == owner else { return }
        hitRows[id] = nil
    }

    func row(at point: CGPoint) -> VigilHitRow? {
        // Deterministic under transient overlap (drag-reorder animation):
        // topmost-leftmost wins, never dictionary order.
        hitRows.values.filter { $0.frame.contains(point) }
            .min { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
    }

    /// True when the point is below every row: the tail, where a dragged
    /// session lands LAST.
    private func isPastEnd(_ point: CGPoint) -> Bool {
        guard let maxY = hitRows.values.map(\.frame.maxY).max() else { return false }
        return point.y > maxY
    }

    /// The tap's receipt: the point, the row it resolved to (or none, with
    /// the map's size) and the window's occupant. A click that "does
    /// nothing" must say whether it missed the map or was refused later.
    func tapped(at point: CGPoint) {
        let manager = VigilWorkspaces.shared
        let occupant = hostController.map { manager.mirroredWorkspace(of: $0) ?? manager.workspaceName(of: $0) ?? "stray" } ?? "no window"
        guard let row = row(at: point) else {
            sidebarLog.info("tap hit no row", ["x": Int(point.x), "y": Int(point.y), "rows": hitRows.count, "window": occupant])
            return
        }
        sidebarLog.info("tap", ["x": Int(point.x), "y": Int(point.y), "row": row.id, "window": occupant])
        clicked(row)
    }

    /// Click dispatch by row kind (the tap gesture resolves the row and
    /// hands it here).
    func clicked(_ row: VigilHitRow) {
        switch row.kind {
        case .session(let name):
            holderClicked(.init(id: row.id, kind: .session(name)), folded: \.collapsedSessions)
        case .tab(let session, let anchor):
            holderClicked(
                .init(id: row.id, kind: .tab(name: session, anchor: anchor, id: row.id)), folded: \.collapsedTabs)
        case .pane(let session, _, let paneId):
            activate(.init(id: row.id, kind: .pane(name: session, paneId: paneId)))
        }
    }

    // MARK: Drag (sessions reorder; panes/tabs MOVE between sessions)

    enum DragItem: Equatable {
        case session(String)
        case tab(session: String, anchor: String)
        case pane(session: String, paneId: String, isDock: Bool)
    }

    @Published var draggingItem: DragItem?
    /// The row currently under a move-drag: it wears the accent ring.
    @Published var dropTarget: String?
    private var dragStarted: Date = .distantPast

    func beginDrag(_ item: DragItem) {
        draggingItem = item
        dragStarted = Date()
    }

    func endDrag() {
        draggingItem = nil
        dropTarget = nil
        refresh()
    }

    /// Live preview: the dragged row follows the cursor through the list.
    func moveSession(_ dragged: String, over target: String) {
        guard dragged != target,
              let from = rows.firstIndex(where: { $0.id == dragged }),
              let to = rows.firstIndex(where: { $0.id == target }) else { return }
        let row = rows.remove(at: from)
        rows.insert(row, at: to)
        appliedRevision = 0
    }

    /// The tail zone's preview: dragged past the last row = last place.
    func moveSessionToEnd() {
        guard case .session(let dragged) = draggingItem,
              let from = rows.firstIndex(where: { $0.id == dragged }),
              from != rows.count - 1 else { return }
        let row = rows.remove(at: from)
        rows.append(row)
        appliedRevision = 0
    }

    // Session-drag handling shared by EVERY drop surface in the bar
    // (session rows, tab rows, pane rows, the tail): territory decides
    // the target, so no surface refuses a drag (a refusal cancels it with
    // the row left dimmed until the staleness timer).

    func sessionDragEntered(over target: String) {
        guard case .session(let dragging) = draggingItem else { return }
        moveSession(dragging, over: target)
        if NSEvent.modifierFlags.contains(.option) { dropTarget = target }
    }

    func sessionDragUpdated(over target: String) -> DropProposal {
        if NSEvent.modifierFlags.contains(.option) {
            dropTarget = target
            return DropProposal(operation: .copy) // the merge badge
        }
        dropTarget = nil
        return DropProposal(operation: .move)
    }

    func sessionDragPerform(target: String) {
        guard case .session(let source) = draggingItem else { return }
        if NSEvent.modifierFlags.contains(.option), source != target,
           rows.contains(where: { $0.id == target }) { // gap/tail pass "": commit-only
            endDrag()
            DispatchQueue.main.async {
                VigilWorkspaces.shared.mergeWorkspace(source, into: target)
            }
        } else {
            commitOrder()
            dropTarget = nil
        }
    }

    /// Drop: the preview order becomes THE order (persisted; the overview
    /// cycles in the same order).
    func commitOrder() {
        let manager = VigilWorkspaces.shared
        for (index, row) in rows.enumerated() {
            manager.setOrder(name: row.id, order: index)
        }
        draggingItem = nil
        // The preview stands until rows read after the new order land.
        let snapshots = VigilSidebarSnapshots.shared
        previewUntil = snapshots.captures
        snapshots.request()
    }

    // MARK: Geometry-resolved drop (the whole tree is ONE drop surface)

    /// Continuous retarget while a drag travels the bar: the row under the
    /// point decides the semantics. There is no unhandled territory - the
    /// delegate covers the entire tree, so the "refusing row cancels the
    /// drag into a stuck dim" class is structurally gone.
    func dragMoved(to point: CGPoint) -> DropProposal {
        let row = row(at: point)
        switch draggingItem {
        case .session:
            if let session = row?.sessionName {
                sessionDragEntered(over: session)
                return sessionDragUpdated(over: session)
            }
            if isPastEnd(point) { moveSessionToEnd() }
            dropTarget = nil
            return DropProposal(operation: .move)
        case .tab(let from, _):
            // Over its own workspace: the tab under the point is the place
            // it takes. Over another workspace: that workspace.
            if row?.sessionName == from, let anchor = row?.tabAnchor {
                dropTarget = "tab-\(anchor)"
            } else {
                dropTarget = row?.sessionName
            }
            return DropProposal(operation: .move)
        case .pane:
            // A tab-bearing row targets that tab; a session row targets
            // the session (lands as its own captured tab).
            if let anchor = row?.tabAnchor {
                dropTarget = "tab-\(anchor)"
            } else {
                dropTarget = row?.sessionName
            }
            return DropProposal(operation: .move)
        case nil:
            return DropProposal(operation: .move)
        }
    }

    /// The drop itself. Mutations DEFER out of the drag callback stack:
    /// tearing down/creating windows inside a live NSDraggingSession is
    /// asking AppKit for trouble.
    func dragPerform(at point: CGPoint) {
        let manager = VigilWorkspaces.shared
        let row = row(at: point)
        switch draggingItem {
        case .session:
            // Gap/tail pass "": commit the preview as shown.
            sessionDragPerform(target: row?.sessionName ?? "")
        case .tab(let from, let anchor):
            endDrag()
            if let to = row?.sessionName {
                sidebarLog.info("tab dropped", ["tab": anchor, "workspace": from, "row": row?.id])
                if to == from {
                    let onto = row?.tabAnchor
                    DispatchQueue.main.async { manager.reorderTab(anchor: anchor, in: from, onto: onto) }
                } else {
                    DispatchQueue.main.async { manager.moveTab(anchor: anchor, from: from, to: to) }
                }
            } else {
                sidebarLog.info("tab dropped on no row", ["tab": anchor, "workspace": from])
            }
        case .pane(let from, let paneId, let isDock):
            endDrag()
            sidebarLog.info("pane dropped", ["pane": paneId, "workspace": from, "row": row?.id])
            if let row, let session = row.sessionName {
                if let tabAnchor = row.tabAnchor {
                    DispatchQueue.main.async {
                        manager.movePane(
                            paneId: paneId, from: from,
                            intoTabAnchoredBy: tabAnchor, of: session)
                    }
                } else {
                    DispatchQueue.main.async {
                        manager.movePane(paneId: paneId, from: from, to: session, isDock: isDock)
                    }
                }
            }
        case nil:
            break
        }
        dropTarget = nil
    }

    // MARK: Navigation items (the flattened, currently-visible tree)

    struct NavItem: Equatable {
        enum Kind: Equatable {
            case session(String)
            case tab(name: String, anchor: String?, id: String)
            case pane(name: String, paneId: String?)
        }
        let id: String
        let kind: Kind
    }

    /// Single-tab sessions skip the tab level: their panes hang directly
    /// off the session row (a tab row would be pure noise).
    var visibleItems: [NavItem] {
        var out: [NavItem] = []
        for row in rows {
            out.append(NavItem(id: row.id, kind: .session(row.id)))
            guard !collapsedSessions.contains(row.id) else { continue }
            if let tab = row.soleTab {
                for pane in tab.panes {
                    out.append(NavItem(
                        id: "\(tab.id)#\(pane.id)",
                        kind: .pane(name: row.id, paneId: pane.navigationId)))
                }
                continue
            }
            for tab in row.tabs {
                out.append(NavItem(
                    id: tab.id,
                    kind: .tab(name: row.id, anchor: tab.anchor, id: tab.id)))
                guard !collapsedTabs.contains(tab.id) else { continue }
                for pane in tab.panes {
                    out.append(NavItem(
                        id: "\(tab.id)#\(pane.id)",
                        kind: .pane(name: row.id, paneId: pane.navigationId)))
                }
            }
        }
        return out
    }

    func move(_ delta: Int) {
        let items = visibleItems
        guard !items.isEmpty else { return }
        let current = items.firstIndex { $0.id == selection } ?? -1
        let next = min(max(current + delta, 0), items.count - 1)
        selection = items[next].id
    }

    func activateSelection() {
        guard let item = visibleItems.first(where: { $0.id == selection }) else { return }
        activate(item)
    }

    /// The click semantic is SHAPESHIFT: this window swaps to show the
    /// chosen session (live sessions keep their home window and get
    /// focused there instead).
    func activate(_ item: NavItem) {
        selection = item.id
        let manager = VigilWorkspaces.shared
        switch item.kind {
        case .session(let name):
            if let host = hostController {
                manager.shapeshift(in: host, to: name)
            } else {
                manager.open(name: name)
            }
        // A pane whose conversation was written on two Macs asks which copy
        // goes on before its opening resumes one of them (Not Now: it stays
        // closed).
        case .tab(let name, let anchor, _):
            let panes = manager.workspaces[name]?.tabs.first { tab in anchor.map(tab.paneIds.contains) == true }?.paneIds ?? []
            if let asks = manager.conflictToAsk(among: panes), !manager.conflictSheet(pane: asks) { return }
            manager.activateTab(name: name, anchor: anchor, in: hostController)
        case .pane(let name, let paneId):
            if let asks = manager.conflictToAsk(among: paneId.map { [$0] } ?? []), !manager.conflictSheet(pane: asks) { return }
            manager.activatePane(name: name, paneId: paneId, in: hostController)
        }
        onLeaveControl?() // landing hands the keyboard back
    }

    /// A press on a row that holds others, a workspace or a tab, one rule
    /// (Adrian 2026-11-16): it folds the row when open and opens it when
    /// folded, and goes nowhere. A folded row has no other way to open, so
    /// the same press closes it: one gesture, both ways. Going somewhere is
    /// a press on what is gone to, a pane; a row that holds panes is not a
    /// place the keyboard can be. Its thread line folds it too. `folded` is
    /// the set the row's kind folds in.
    func holderClicked(_ item: NavItem, folded: ReferenceWritableKeyPath<VigilSidebarModel, Set<String>>) {
        if self[keyPath: folded].contains(item.id) {
            self[keyPath: folded].remove(item.id)
        } else {
            self[keyPath: folded].insert(item.id)
        }
        selection = item.id
    }

    func collapseSelection() {
        guard let item = visibleItems.first(where: { $0.id == selection }) else { return }
        switch item.kind {
        case .session(let name): collapsedSessions.insert(name)
        case .tab(_, _, let id): collapsedTabs.insert(id)
        case .pane: break
        }
    }

    func expandSelection() {
        guard let item = visibleItems.first(where: { $0.id == selection }) else { return }
        switch item.kind {
        case .session(let name): collapsedSessions.remove(name)
        case .tab(_, _, let id): collapsedTabs.remove(id)
        case .pane: break
        }
    }
}

/// One row of the geometry map: identity + semantics + frame in the
/// "vigilTree" space. Reported by every row's background on layout,
/// consumed by hover, click dispatch and the drop delegate alike.
struct VigilHitRow: Equatable {
    enum Kind: Equatable {
        case session(String)
        case tab(session: String, anchor: String?)
        case pane(session: String, tabAnchor: String?, paneId: String?)
    }

    let id: String
    let kind: Kind
    var frame: CGRect = .zero
    /// The view instance that reported it. A row keeps its id when it moves
    /// in the tree (a lone tab's pane gaining a tab row above it), so two
    /// views report one id for a moment: only the one whose frame stands in
    /// the map may withdraw it.
    var owner = UUID()

    /// The session this row belongs to, whatever its depth: territory
    /// decides drop targets.
    var sessionName: String? {
        switch kind {
        case .session(let name): return name
        case .tab(let session, _): return session
        case .pane(let session, _, _): return session
        }
    }

    /// The tab a dragged pane would land in when dropped on this row.
    var tabAnchor: String? {
        switch kind {
        case .session: return nil
        case .tab(_, let anchor): return anchor
        case .pane(_, let tabAnchor, _): return tabAnchor
        }
    }
}

/// THE drop delegate: attached once to the whole tree, resolving targets
/// through the geometry map. No other drop surface exists in the bar, so
/// no drag can ever land on a refusing delegate (a cancelled drag left the
/// bar dimmed) or on a gap nobody claimed.
struct VigilTreeDrop: DropDelegate {
    let model: VigilSidebarModel

    func dropUpdated(info: DropInfo) -> DropProposal? {
        MainActor.assumeIsolated { model.dragMoved(to: info.location) }
    }

    func dropExited(info: DropInfo) {
        MainActor.assumeIsolated { model.dropTarget = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { model.dragPerform(at: info.location) }
        return true
    }
}

/// Independent of terminal fonts: moving between panes or fitting a remote grid
/// must never change the sidebar's geometry. All windows share this preference.
enum VigilSidebarSize {
    static let key = "vigil.sidebar.fontSize"
    static let compact: Double = 12
    static let range: ClosedRange<Double> = 12...20

    static func bounded(_ value: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : compact
    }

    static func change(by delta: Double) {
        let stored = UserDefaults.standard.object(forKey: key) as? Double ?? compact
        UserDefaults.standard.set(bounded(bounded(stored) + delta), forKey: key)
    }

    static func reset() { UserDefaults.standard.removeObject(forKey: key) }
}
