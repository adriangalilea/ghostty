import Attentions
import Foundation
import GhosttyKit
import Log
import TetherObjects
import VigilActivity
import VigilLink
import VigilWire

/// One receipt as the in-app list shows it: the event's time, scope,
/// level, message and fields rendered `key=value`.
struct Receipt: Identifiable {
    enum Level { case info, warn, error }
    let id: Int
    let time: Date
    let scope: String
    let level: Level
    let message: String
    let fields: String

    var line: String {
        let mark = level == .error ? "!! " : level == .warn ? "! " : ""
        let stamp = time.formatted(date: .omitted, time: .standard)
        return "\(stamp) \(mark)[\(scope)] \(message)" + (fields.isEmpty ? "" : " \(fields)")
    }
}

/// Every receipt of this app, observed by the settings sheet ALONE. A
/// receipt is a `Log` event (scope, message, fields): the unified log,
/// stderr (`devicectl … launch --console` over the cable) and the app's
/// record (`Library/Logs/vigil-phone.jsonl`, `Record`, shipped to the Macs
/// where `authz trace` reads it), and the same values make the list's row.
@MainActor
final class VigilReceipts: ObservableObject {
    @Published private(set) var all: [Receipt] = []
    private var count = 0

    func info(_ scope: String, _ message: String, _ fields: LogFields = [:]) {
        Log.log.scope(scope).info(message, fields)
        show(scope, .info, message, fields)
    }
    func warn(_ scope: String, _ message: String, _ fields: LogFields = [:]) {
        Log.log.scope(scope).warn(message, fields)
        show(scope, .warn, message, fields)
    }
    func error(_ scope: String, _ message: String, _ fields: LogFields = [:]) {
        Log.log.scope(scope).error(message, fields)
        show(scope, .error, message, fields)
    }

    /// In the list only: an event another component records itself.
    func show(_ scope: String, _ level: Receipt.Level, _ message: String, _ fields: LogFields) {
        count += 1
        let rendered = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\(Self.text($0.value))" }
        all.append(Receipt(id: count, time: Date(), scope: scope, level: level, message: message,
                           fields: rendered.joined(separator: " ")))
        if all.count > 400 { all.removeFirst(all.count - 400) }
    }

    private static func text(_ value: any Sendable) -> String {
        switch value {
        case let error as any Error: VigilLink.reason(error)
        case let date as Date: date.formatted(date: .omitted, time: .standard)
        case let duration as Duration: duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))
        case let list as [String]: list.joined(separator: ",")
        default: "\(value)"
        }
    }
}

/// A pane on a Mac, the navigation value the tree hands to the pane screen.
struct PaneRef: Hashable {
    let host: VigilPhone.Host
    let pane: String
    let title: String

    /// Identity is the Mac and the pane; the title is display.
    static func == (a: PaneRef, b: PaneRef) -> Bool { a.host.id == b.host.id && a.pane == b.pane }
    func hash(into h: inout Hasher) { h.combine(host.id); h.combine(pane) }
}

/// The phone's model: the Macs it reaches (paired devices running vigil,
/// over tether's `vigil/1`, on the node vigil's authz endpoint runs), each
/// Mac's directory (the `dir` stream, the same document the Mac's own
/// remote sidebar reads) rendered as the sidebar's tree, and the attach
/// path (a pane's `proxy` streams, each handed to its terminal). Nothing
/// here owns a workspace: the phone is a viewport, every fact stays on the Mac.
@MainActor
final class VigilPhone: ObservableObject {
    static let shared = VigilPhone()

    /// A Mac: a paired device running vigil, named by its tether root.
    struct Host: Identifiable, Hashable {
        let id: String
        var name: String
        var pairing: String?
    }

    /// The paired Macs running vigil, from tether (never typed in).
    @Published private(set) var hosts: [Host] = [] { didSet { rebuildTree() } }
    /// Directories and errors publish; the TREE is derived once per change
    /// (never in a body), and receipts live in their own object so a log
    /// line can never re-render the tree (a receipt re-rendering every row
    /// kills taps mid-update).
    private(set) var directories: [String: Directory] = [:] {
        didSet {
            // A screen hash alone (a working pane repaints several times a
            // second) changes no row: the tree is rebuilt only for what rows draw.
            if !rowsUnmoved, Self.rows(oldValue) != Self.rows(directories) { rebuildTree() }
            checkScreens()
            let waiting = directoryWaiters
            directoryWaiters = []
            waiting.forEach { $0.resume() }
        }
    }
    private var directoryWaiters: [Waiter] = []
    /// Set around a write of `directories` known to move nothing a row
    /// draws (a change of screen receipts alone), which is then not compared.
    private var rowsUnmoved = false

    /// Returns when the next directory arrives, or after `seconds` (a link
    /// to a pane born a moment ago waits for the document that lists it).
    private func nextDirectory(within seconds: TimeInterval) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = Waiter(continuation)
            directoryWaiters.append(waiter)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                self?.directoryWaiters.removeAll { $0 === waiter }
                waiter.resume()
            }
        }
    }

    /// A continuation resumed once, by whichever comes first.
    private final class Waiter {
        private var continuation: CheckedContinuation<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// Every Mac's directory as its rows draw it: without content receipts.
    private static func rows(_ directories: [String: Directory]) -> [String: Directory] {
        directories.mapValues(\.unscreened)
    }

    /// The content receipt (the Mac's `checkScreen`, same rule): every
    /// live surface hashes its viewport like the daemon does; a difference
    /// while the daemon's hash held still across two directory reads is a
    /// desync: logged, then re-synced with a dump.
    private func checkScreens() {
        for (pane, view) in surfaces {
            guard let truth = directories.values.first(where: { $0.panes[pane] != nil })?.panes[pane],
                  let daemon = truth.screen, !daemon.isEmpty else { continue }
            let mine = view.screenHash
            let stable = daemon == view.screenSeen
            view.screenSeen = daemon
            if mine == daemon {
                view.screenStrikes = 0
                if !view.screenProven { view.screenProven = true; receipts.info("screen", "in sync", ["pane": pane, "hash": mine]) }
                continue
            }
            guard stable else { continue }
            view.screenStrikes += 1
            if view.screenStrikes == 2 {
                view.screenResyncs += 1
                if view.screenResyncs <= 2 {
                    receipts.error("screen", "mismatch; re-syncing", [
                        "pane": pane, "daemon": daemon, "view": mine, "resync": view.screenResyncs,
                    ])
                    view.refreshFromDaemon()
                } else if view.screenResyncs == 3 {
                    receipts.error("screen", "mismatch persists after 2 re-syncs; silenced", ["pane": pane])
                }
                view.screenStrikes = -3
            }
        }
    }
    /// A Mac this phone is not following right now: since when, why, and
    /// how many attempts failed. What is on screen for it is that old, and
    /// its row says so.
    struct Down: Equatable {
        var since: Date
        var reason: String
        var attempts: Int
        var withheld = false
    }
    private(set) var down: [String: Down] = [:] { didSet { rebuildTree() } }

    // MARK: A Mac that is away is still listed (`KeptDirectory`)

    /// Where each Mac's last directory is kept: this app's own folder.
    private static let away = URL.applicationSupportDirectory.appendingPathComponent("away")
    /// Macs whose directory moved since it was last written.
    private var unkept = Set<String>()
    private var keeping: Task<Void, Never>?

    /// Written when its Mac goes out of reach, when the app leaves the
    /// screen, and otherwise half a minute after its first unwritten change:
    /// a live directory moves several times a second.
    private func keepSoon(_ device: String) {
        unkept.insert(device)
        guard keeping == nil else { return }
        keeping = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self else { return }
            self.keeping = nil
            self.keepAll()
        }
    }

    /// Every unwritten directory, now (the app leaving the screen calls it).
    func keepAll() {
        for device in unkept { keep(device, heard: down[device]?.since ?? Date()) }
    }

    private func keep(_ device: String, heard: Date) {
        guard unkept.remove(device) != nil, let directory = directories[device],
              let host = hosts.first(where: { $0.id == device }), let pairing = host.pairing else { return }
        let name = host.name
        let kept = KeptDirectory(device: device, pairing: pairing, name: name, received: heard.timeIntervalSince1970, directory: directory.projected)
        do { try kept.write(in: Self.away) } catch {
            receipts.error("dir", "not kept: this Mac will not be listed once away, after a relaunch", ["mac": name, "err": "\(error)"])
        }
    }

    /// A Mac with nothing on screen yet, drawn from what was kept of it
    /// until its own directory arrives.
    private func readKept(_ host: Host) {
        guard directories[host.id] == nil else { return }
        do {
            guard let pairing = host.pairing, let kept = try KeptDirectory.read(host.id, in: Self.away),
                  kept.pairing == pairing else { return }
            down[host.id] = Down(since: Date(timeIntervalSince1970: kept.received), reason: "not heard yet", attempts: 0)
            directories[host.id] = kept.directory
            receipts.info("dir", "kept directory read", [
                "mac": host.name, "received": kept.received, "workspaces": kept.directory.workspaces.count, "panes": kept.directory.panes.count,
            ])
        } catch {
            receipts.error("dir", "kept directory unreadable: the Mac is listed empty until it answers", ["mac": host.name, "err": "\(error)"])
        }
    }

    /// "away since 9 Nov 02:05", today's as the hour alone.
    static func awaySince(_ date: Date) -> String {
        "away since " + (Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
    }

    @Published private(set) var nodes: [Node] = []
    private(set) var writerProblems: [ConversationRef: ConversationProblem] = [:]
    /// Nothing happens in this app without a receipt here.
    let receipts = VigilReceipts()
    /// vigil's tether node (the one its authz endpoint runs), once up.
    private var node: TetherNode?
    /// What this phone changes on a Mac (a pane seen, where its
    /// activity is reached), kept intents until that Mac answers
    /// (`VigilIntents`).
    private(set) var intents: VigilIntents?
    /// Each seen mark sent and not answered yet, by intent id: what its row
    /// showed before, put back when the Mac does not take it.
    private var seenSent: [String: (ref: PaneRef, revision: String, before: Double?)] = [:]
    /// Why vigil has no tether node (it could not start one): the home
    /// screen says so instead of an empty list.
    @Published private(set) var unlinked: String?
    /// Each Mac's directory stream, open, being dialed or pausing to dial again.
    private var watches: [String: Task<Void, Never>] = [:]
    /// Each Mac's moves as their destination publishes them (`Open.moves`),
    /// drawn on the moving workspace's row (`Move.note`).
    private var movesWatches: [String: Task<Void, Never>] = [:]
    private(set) var moves: [String: [Move.Ticket]] = [:] { didSet { rebuildTree() } }

    private init() {
        TerminalSurface.report = { [weak self] message, fields in
            Task { @MainActor in self?.receipts.info("surface", message, fields) }
        }
    }

    // MARK: Macs (paired devices serving vigil/1)

    /// vigil's node is up (VigilAuthz started it): the Macs are the paired
    /// devices serving vigil (tether's offers), read again whenever
    /// tether says who is paired or what a device serves changed.
    func attach(node: TetherNode) {
        guard self.node == nil else { return }
        self.node = node
        unlinked = nil
        let receipts = receipts
        let intents = VigilIntents(objects: node.objects) { what, facts in
            Task { @MainActor in receipts.info("intent", what, facts) }
        }
        self.intents = intents
        Task {
            await intents.run { [weak self] answer in await self?.heard(answer) }
        }
        receipts.info("tether", "node up", ["root": String(node.root().prefix(10))])
        VigilPhoneWatches.shared.attach(node: node)
        VigilAgents.begin()
        readPeers()
        Task { [weak self] in
            for await event in node.events {
                switch event {
                case .paired, .revoked, .offersChanged: self?.readPeers()
                // Events were missed: any of them may have changed the Macs.
                case .lagged:
                    self?.receipts.warn("tether", "events missed; reading the Macs again", ["event": "\(event)"])
                    self?.readPeers()
                // How this phone reaches anything: its network, its relay,
                // each connection's start, end and path, each Mac met. The
                // night the phone left home Wi-Fi and reached nothing for
                // hours, none of this was on the phone.
                // In the in-app list only: tether's own record has each.
                case .connected, .met:
                    if VigilPhoneMessages.shared.needsContact { self?.readPeers() }
                    self?.receipts.show("tether", .info, "event", ["event": "\(event)"])
                case .network, .relay, .localNetwork, .disconnected, .path:
                    self?.receipts.show("tether", .info, "event", ["event": "\(event)"])
                default: break
                }
            }
        }
    }

    private func readPeers() {
        guard let node else { return }
        let next: [Host]
        do { next = try VigilLink.macs(node).map { Host(id: $0.root, name: $0.name, pairing: $0.pairing) } } catch {
            // Who the Macs are could not be read: the list stays as it was
            // and says why, never an empty "no Macs".
            return receipts.error("macs", "paired devices not readable", ["err": error])
        }
        let pairings = Dictionary(uniqueKeysWithValues: next.compactMap { host in host.pairing.map { (host.id, $0) } })
        let previous = UserDefaults.standard.dictionary(forKey: "vigil.phone.pairings") as? [String: String] ?? [:]
        let continuing = Set(pairings.filter { previous[$0.key] == $0.value }.keys)
        VigilAgents.pairings(pairings, continuing: continuing)
        if previous != pairings { UserDefaults.standard.set(pairings, forKey: "vigil.phone.pairings") }
        if next != hosts {
            let lost = Set(hosts.map(\.id)).subtracting(continuing)
            for id in lost {
                for pane in directories[id]?.panes.keys.map({ $0 }) ?? [] { endSurface(pane) }
            }
            hosts = next
            receipts.info("macs", "paired macs changed", ["macs": next.map(\.name)])
            directories = directories.filter { continuing.contains($0.key) }
            down = down.filter { continuing.contains($0.key) }
            for (id, task) in watches where !continuing.contains(id) {
                task.cancel()
                watches[id] = nil
            }
            VigilPhoneWatches.shared.macs(continuing)
            for (id, task) in movesWatches where !continuing.contains(id) {
                task.cancel()
                movesWatches[id] = nil
            }
            moves = moves.filter { continuing.contains($0.key) }
        }
        for host in hosts {
            readKept(host)
            watch(host)
        }
        // Each Mac's mailbox, followed as its directory is.
        VigilPhoneMessages.shared.macs(pairings, node: node)
        // And each Mac's watches.
        VigilPhoneWatches.shared.macs(Set(hosts.map(\.id)))
        // Each Mac learns where this phone's agents activity is reached.
        VigilAgents.macs(Set(hosts.filter { $0.pairing != nil }.map(\.id)))
    }

    /// vigil could not start its tether node: nothing reaches a Mac.
    func unlinked(_ why: String) {
        unlinked = why
        receipts.error("tether", "no node", ["why": why])
    }

    /// vigil's node, or why there is none yet.
    func linked() throws -> TetherNode {
        guard let node else { throw WireError.refused("vigil is not connected to tether yet") }
        return node
    }

    // MARK: Directory (followed per Mac: every change as it happens)

    /// Follows a Mac's directory (`VigilLink.directory`: kept alive by
    /// tether, reopened the moment the Mac may be back or the app returns
    /// to the screen); each document is the Mac's whole directory.
    private func watch(_ host: Host) {
        if movesWatches[host.id] == nil, let node {
            let lines = VigilLink.movesLines(node, device: host.id)
            movesWatches[host.id] = Task { [weak self] in
                for await line in lines {
                    guard case .line(let raw) = line else { continue }
                    guard let tickets = try? JSONDecoder().decode([Move.Ticket].self, from: raw) else {
                        self?.receipts.warn("move", "tickets unreadable", ["mac": host.name])
                        continue
                    }
                    if self?.moves[host.id] != tickets { self?.moves[host.id] = tickets }
                }
                guard !Task.isCancelled else { return }
                self?.movesWatches[host.id] = nil
            }
        }
        guard watches[host.id] == nil, let node else { return }
        let steps = VigilLink.directory(node, device: host.id)
        watches[host.id] = Task { [weak self] in
            for await step in steps {
                guard let self, !Task.isCancelled, self.hosts.contains(where: { $0.id == host.id && $0.pairing == host.pairing }) else { return }
                switch step.step {
                case .open:
                    if let was = self.down[host.id] {
                        self.receipts.info("dir", "following again", [
                            "mac": host.name, "attempts": was.attempts, "down_since": was.since,
                        ])
                    } else {
                        self.receipts.info("dir", "following", ["mac": host.name])
                    }
                    self.down[host.id] = nil
                    for view in self.surfaces.values { view.askForStream() }
                    VigilAgents.learnNoteKey(of: host.id, node: node)
                case .current:
                    self.down[host.id] = nil
                case .directory, .changes:
                    // The panes that moved apply onto the directory held (a
                    // follower always gets a whole document first).
                    // Only the panes a change names are compared: when
                    // nothing a row draws moved, no directory is compared whole.
                    var screensOnly = false
                    let dir: Directory
                    if let whole = step.directory {
                        dir = whole
                    } else if let changes = step.changes, var held = self.directories[host.id] {
                        screensOnly = !held.take(changes)
                        dir = held
                    } else {
                        continue
                    }
                    if self.directories[host.id] == nil {
                        self.receipts.info("dir", "first directory", [
                            "mac": host.name, "host": dir.host, "workspaces": dir.workspaces.count, "panes": dir.panes.count,
                        ])
                    }
                    self.down[host.id] = nil
                    // A glance that did not travel or did not read: said
                    // once per reason; its row is the terminal meanwhile.
                    for (pane, facts) in dir.panes
                    where facts.glanceError != nil && facts.glanceError != self.directories[host.id]?.panes[pane]?.glanceError {
                        self.receipts.warn("dir", "glance not read; its row shows the terminal", [
                            "mac": host.name, "pane": pane, "err": facts.glanceError ?? "",
                        ])
                    }
                    self.rowsUnmoved = screensOnly
                    self.directories[host.id] = dir
                    self.rowsUnmoved = false
                    self.keepSoon(host.id)
                case .withheld:
                    let why = step.reason ?? "Waiting for approval"
                    self.down[host.id] = Down(since: Date(), reason: why, attempts: 0, withheld: true)
                    self.receipts.info("dir", "connected, directory withheld", ["mac": host.name, "why": why])
                case .waiting:
                    // Every attempt is a receipt: a repeat is evidence (how
                    // long, how often), never noise to fold away.
                    let why = step.reason ?? "out of reach"
                    let wentAway = self.down[host.id] == nil
                    var now = self.down[host.id] ?? Down(since: Date(), reason: why, attempts: 0)
                    now.withheld = false
                    now.attempts += 1
                    now.reason = why
                    self.down[host.id] = now
                    // Reachable until now: kept as away since this moment.
                    if wentAway, self.directories[host.id] != nil {
                        self.unkept.insert(host.id)
                        self.keep(host.id, heard: now.since)
                    }
                    self.receipts.warn("dir", "attempt failed", [
                        "mac": host.name, "attempt": now.attempts, "why": why, "down_since": now.since,
                    ])
                }
            }
            // Only the node closing ends a follow: said, and the Mac followed
            // afresh the next time its peers are read.
            guard !Task.isCancelled, let self else { return }
            self.receipts.warn("dir", "follow ended", ["mac": host.name])
            self.watches[host.id] = nil
        }
    }

    static func clock(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// The home tree: Macs → workspaces → tabs → panes, one collapsible
    /// tree with the sidebar's rollup semantics (a collapsed node wears
    /// its descendants' state cluster: distinct active states, blocked
    /// first, capped at 4; idle only when idle is all there is).
    struct Node: Identifiable, Equatable {
        enum Kind: Equatable { case host, workspace, tab, pane }
        let id: String
        let kind: Kind
        let title: String
        var subtitle: String?
        var emoji: String?
        /// A pane's own state as shown; nodes above carry the cluster.
        var state: AgentState?
        /// A pane row's dots (`PaneDot`, the rule the Mac's sidebar draws
        /// by): a dot per agent no subagent row below shows, then its main
        /// agent's.
        var dots: [PaneDot] = []
        /// A pane's dots with its subagent rows hidden (a folded node's
        /// cluster): every agent of it.
        var foldedDots: [PaneDot] = []
        /// Why a pane waits, when it waits.
        var flavor: BlockFlavor?
        var alive: Bool = true
        /// Its program ended badly and nobody opened it yet (`PaneEnd`, the
        /// Mac sidebar's red mark): it stays listed until opened or closed
        /// on its Mac.
        var ended: PaneEnd?
        /// Its conversation was written on its Mac and on another, and
        /// nobody has said which copy goes on (`PaneConflict`, the Mac
        /// sidebar's mark): settled on its Mac.
        var conflict: PaneConflict?
        var continuation: Registry.OfflineContinuation?
        /// An agent (Claude, Codex) runs in the pane: it has a conversation
        /// to draw, and its screen opens on it.
        var agent: Bool = false
        /// What its row wears before its name (VigilWire's `PaneFace`: its
        /// emoji, else its agent's mark, the Mac sidebar's rule).
        var face: PaneFace = .plain
        /// What its agent means right now (its Mac's `PaneGlance`, believed
        /// only while that agent is the pane's program): its row draws it
        /// instead of a live terminal. nil: a shell, a command, a Mac whose
        /// broker publishes none; its row is the terminal, as ever.
        var glance: PaneGlance?
        var liveProblems: [ConversationProblem] = []
        var restartRecovery: PaneGlance?
        /// A pane's state in the words every surface uses.
        var words: String {
            if let status = glance?.parking { return status.phase == .parked ? "Parked" : status.said }
            return alive ? (state ?? .idle).words(flavor) : ended.map { "Ended, \($0.how)" } ?? "Not running" }
        var pane: PaneRef?
        /// The owner's grid, for the row's live preview.
        var rows: Int = 0
        var cols: Int = 0
        var sizeOwner: String = ""
        /// A pane's place in words that tell it apart from every other pane
        /// on its Mac (`Directory.path`, the one rule): what a row outside the
        /// tree (Pinned, Switch to, the pane screen) calls it.
        var path: String?
        /// The label of the workspace a pane is in.
        var workspace: String?
        /// A pane open on another Mac right now.
        var onAnotherMac: Bool = false
        /// A pane row's pane, by its id on its Mac.
        var paneId: String?
        /// Pinned itself, as its Mac's registry says (a workspace, a tab or
        /// a pane): what it holds is pinned with it (`Directory.pinned`).
        var pinned: Bool = false
        /// How a pin of this row is named to its Mac
        /// (`WorkspaceCommand.Request.pin`); nil for a Mac's own row.
        var pin: PinTarget?
        var tabID: String?
        /// The pane a new tab or split made from this row stands beside (a
        /// workspace's: its last tab's first pane, so a new tab goes last;
        /// a tab's: its first pane; a pane's: itself). nil for a dock
        /// tenant, which anchors neither, and for a Mac.
        var anchor: String?
        var children: [Node] = []

        /// The Mac's tether root (every id below a Mac starts with it).
        var root: String { String(id.prefix { $0 != "/" }) }
        /// This node and every node under it.
        var all: [Node] { [self] + children.flatMap(\.all) }

        /// The dots this node shows when collapsed (`PaneDot.cluster`, the
        /// Mac sidebar's rule), its own dot for a pane.
        var cluster: [PaneDot] {
            PaneDot.cluster(leaves.filter { $0.alive || $0.glance?.parking != nil }.flatMap { $0.foldedDots.isEmpty ? [.state(.idle)] : $0.foldedDots })
        }

        /// Every pane node under this one.
        var leaves: [Node] {
            if kind == .pane { return [self] }
            return children.flatMap { $0.leaves }
        }
    }

    /// Collapse state, persisted: node ids the user folded.
    @Published var collapsed: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "vigil.collapsed") ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsed), forKey: "vigil.collapsed") }
    }

    /// Agent panes the person turned to their conversation, by
    /// `<Mac root>/<pane>`; every other pane opens on its terminal. Pane ids
    /// are never reused, so a key outliving its pane names nothing.
    @Published private(set) var conversationsShown: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "vigil.paneFaces.conversation") ?? []) {
        didSet { UserDefaults.standard.set(Array(conversationsShown).sorted(), forKey: "vigil.paneFaces.conversation") }
    }

    func showsConversation(_ ref: PaneRef) -> Bool { conversationsShown.contains("\(ref.host.id)/\(ref.pane)") }

    func showConversation(_ shown: Bool, _ ref: PaneRef) {
        let key = "\(ref.host.id)/\(ref.pane)"
        if shown { conversationsShown.insert(key) } else { conversationsShown.remove(key) }
    }

    func tree() -> [Node] { nodes }

    // MARK: Pinned: what is marked as important, on any Mac

    /// A workspace of a Mac (no `anchor`), the tab of its pane `anchor`, or
    /// that pane, as a pin command names it.
    struct PinTarget: Equatable {
        let workspace: String
        var anchor: String = ""
        var part: Registry.Workspace.Part?
    }

    /// Everything pinned on every Mac, each thing once (a workspace, a tab,
    /// a pane), in tree order: the home's Pinned list. Read from the tree,
    /// which is each Mac's directory: a pin is its home's fact, whoever made
    /// it.
    var pinnedNodes: [Node] { nodes.flatMap(\.all).filter(\.pinned) }

    /// Where the person's work is, whatever Mac or folded row it sits in:
    /// the agents whose conversation moved in the last day, those that wait
    /// or work first, then the latest to move. As many as a screen's top
    /// half shows. A pinned pane is already above.
    var recentNodes: [Node] {
        let day = Date().timeIntervalSince1970 - 86400
        func rank(_ node: Node) -> Int { node.state == .blocked ? 0 : node.state == .working ? 1 : 2 }
        return nodes.flatMap(\.leaves)
            .filter { !$0.pinned && $0.pane != nil && $0.glance?.parking == nil && ($0.glance?.movedAt ?? 0) > day }
            .sorted { (rank($0), -($0.glance?.movedAt ?? 0)) < (rank($1), -($1.glance?.movedAt ?? 0)) }
            .prefix(6).map { $0 }
    }

    /// Pins a workspace, a tab or a pane, or takes its pin away: asked of
    /// its Mac, whose registry holds it. Its panes ride the top of that
    /// Mac's agents activity whatever their state, and their moments ring
    /// here. The tree draws it when the Mac's directory says so.
    func pin(_ node: Node, _ on: Bool) {
        guard let target = node.pin, let host = host(of: node) else { return }
        if on { VigilAgents.allowNotifications() }
        Task {
            do {
                let outcome = try await command(.pin(target.workspace, anchor: target.anchor, part: target.part, on), on: host.id)
                guard outcome.ok else { throw CreateError.refused(outcome.message) }
                receipts.info("pin", on ? "pinned" : "unpinned", ["mac": host.name, "title": node.title])
            } catch {
                receipts.warn("pin", on ? "not pinned" : "not unpinned", ["mac": host.name, "title": node.title, "err": error])
                failure = .init(title: on ? "Not pinned" : "Not unpinned", message: "\(host.name): \(VigilLink.reason(error))")
            }
        }
    }

    /// A closed tab, pane or workspace resting on its Mac (vigil.json lists
    /// it with its deadline and where it stood): Undo puts it back there,
    /// End lets it die now, both sent to that Mac.
    struct Burial: Identifiable, Equatable {
        var id: String { host.id + "/" + name }
        let host: Host
        let name: String
        let label: String
        let emoji: String?
        /// Where it goes back ("finances › tab 3"); nil for a workspace.
        let from: String?
        let until: Date
        let conflict: Bool
    }
    @Published private(set) var burials: [Burial] = []

    private func deriveBurials() -> [Burial] {
        let now = Date()
        return hosts.flatMap { host -> [Burial] in
            let listed = directories[host.id]?.workspaces ?? []
            let conflicts = Registry.conflictingPanes(in: listed.map { Set($0.paneIds) })
            return listed.compactMap { workspace in
                // A burial whose close began is no undo: not
                // offered in "Recently closed".
                let conflict = !conflicts.isDisjoint(with: workspace.paneIds)
                guard let until = workspace.buriedUntil, conflict || (until > now && workspace.undoable) else { return nil }
                let from = workspace.buriedFrom.map { origin in
                    "\(listed.first { $0.name == origin.workspace }?.label ?? origin.workspace) › tab \(origin.tab + 1)"
                }
                return Burial(host: host, name: workspace.name, label: workspace.label, emoji: workspace.emoji, from: from, until: until, conflict: conflict)
            }
        }
        .sorted { $0.until < $1.until }
    }

    /// Undo (`exhume`) or End (`reap`) on the burial's Mac; what happened
    /// is a receipt, and a refusal is said on the row's section.
    func settle(_ burial: Burial, undo: Bool) {
        guard !burial.conflict else { return }
        let operation = undo ? "exhume" : "reap"
        Task {
            do {
                let request = WorkspaceCommand.Request.burial(burial.name, operation)
                let outcome = try await command(request, on: burial.host.id)
                let fields: LogFields = ["op": operation, "mac": burial.host.name, "workspace": burial.name]
                if outcome.ok {
                    receipts.info("burial", "committed", fields)
                } else {
                    receipts.warn("burial", "refused", fields.merging(["why": outcome.message]) { a, _ in a })
                }
                burialError = outcome.ok ? nil : outcome.message
            } catch {
                receipts.error("burial", "failed", ["op": operation, "mac": burial.host.name, "workspace": burial.name, "err": error])
                burialError = VigilLink.reason(error)
            }
        }
    }
    @Published private(set) var burialError: String?

    // MARK: Creating: a workspace, a tab or a pane, on its Mac

    /// What to create. A workspace is the receiving Mac's (`create`: its
    /// folder, its program, its label); a tab or a split is the anchor's
    /// workspace's, in the anchor's folder (`new_tab`, `split`). `command`
    /// is the new pane's program (nil: a shell), shown before it is sent.
    enum Birth: Equatable {
        case workspace(cwd: String, command: String?, label: String?)
        case tab(beside: String, command: String?)
        case split(beside: String, direction: String, command: String?)
        /// A fork of the conversation the pane `of` holds (VigilWire's
        /// `Fork`): a split beside it (`direction`), or a tab of its own.
        /// Its Mac starts it from its own record; nothing is named here.
        case fork(of: String, direction: String?, source: ConversationRef, choice: Fork.Choice?)
        /// A workspace whose pane resumes a conversation: its Mac builds the
        /// line from where it holds the transcript; nothing is named here.
        case resume(ConversationRef, folder: String, label: String?)

        var command: String? {
            switch self {
            case .workspace(_, let command, _), .tab(_, let command), .split(_, _, let command): command
            case .fork, .resume: nil
            }
        }

        /// What it is, in the words a receipt and the progress line use.
        var noun: String {
            switch self {
            case .workspace, .resume: "workspace"
            case .tab: "tab"
            case .split: "pane"
            case .fork: "fork"
            }
        }
    }

    /// Why a creation did not happen, in the words the screen shows.
    enum CreateError: Error, CustomStringConvertible {
        /// The home said no (its own words).
        case refused(String)
        /// The anchor is in no workspace its Mac lists, or that Mac's vigil
        /// publishes no revision to edit against.
        case unplaced(String)
        /// The home committed it; its directory has not listed the pane yet.
        case unlisted(mac: String)
        /// It may or may not have happened (the call failed on the way).
        case unknown(String, id: UUID)

        var description: String {
            switch self {
            case .refused(let why): why
            case .unplaced(let why): why
            case .unlisted(let mac): "Created on \(mac), but it isn't listed yet. It appears in the list once it is."
            case .unknown(let why, let id): "\(why). It may have been created: check the list before trying again (command \(id.uuidString.prefix(8)))."
            }
        }
    }

    /// The creation in flight (one at a time: the home compares revisions,
    /// and a second edit against the same one would be refused anyway).
    @Published private(set) var creating: Birth?

    /// Creates `birth` on `host` and returns the new pane once its Mac's
    /// directory lists it (the screen then opens it, keyboard up). Never
    /// retried: an identical command could only be its own receipt, and a
    /// new one could make a second workspace.
    func create(_ birth: Birth, on host: Host) async throws -> PaneRef {
        precondition(creating == nil, "one creation at a time")
        let request: WorkspaceCommand.Request
        switch birth {
        case .workspace(let cwd, let command, let label):
            request = .create(cwd: cwd, command: command, label: label)
        case .resume(let ref, let folder, let label):
            request = .create(resuming: ref, folder: folder, label: label)
        case .tab(let anchor, _), .split(let anchor, _, _), .fork(let anchor, _, _, _):
            guard let place = directories[host.id]?.place(of: anchor) else {
                throw CreateError.unplaced("That pane is no longer in a workspace on \(host.name).")
            }
            let revision = place.workspace.layoutRevision
            switch birth {
            case .fork(_, let direction, let source, let choice):
                request = .fork(in: place.workspace.name, revision: revision, anchor: anchor, split: direction,
                                expecting: choice == nil ? nil : source, choice: choice)
            case .split(_, let direction, let command):
                request = .birth(in: place.workspace.name, revision: revision, anchor: anchor, split: direction, command: command)
            default:
                request = .birth(in: place.workspace.name, revision: revision, anchor: anchor, split: nil, command: birth.command)
            }
        }
        creating = birth
        defer { creating = nil }
        let fields: LogFields = ["id": request.id.uuidString, "what": birth.noun, "mac": host.name,
                              "command": birth.command ?? (request.operation == "fork" ? "fork" : "shell"), "anchor": request.anchor]
        receipts.info("create", "sent", fields)
        // Not connected is nothing sent: said as a refusal, never "may have".
        let outcome: WorkspaceCommand.Outcome
        do {
            outcome = try await command(request, on: host.id)
        } catch let refusal as CreateError {
            throw refusal
        } catch {
            receipts.error("create", "outcome unknown", fields.merging(["err": error]) { a, _ in a })
            throw CreateError.unknown(VigilLink.reason(error), id: request.id)
        }
        guard outcome.ok, let pane = outcome.pane else {
            receipts.warn("create", "refused", fields.merging(["code": outcome.code, "why": outcome.message]) { a, _ in a })
            throw CreateError.refused(outcome.message)
        }
        receipts.info("create", "committed", fields.merging(["pane": pane, "workspace": outcome.session ?? request.session]) { a, _ in a })
        guard let ref = await listed(pane, within: 10) else {
            receipts.warn("create", "not listed in time", ["pane": pane, "mac": host.name])
            throw CreateError.unlisted(mac: host.name)
        }
        return ref
    }

    /// The folders `host` works in, most recently active first: every
    /// folder its live panes started in, by the latest state change of a
    /// pane there. What a new workspace is most likely to want.
    func recentFolders(on host: Host) -> [String] {
        guard let dir = directories[host.id] else { return [] }
        var latest: [String: Double] = [:]
        for workspace in dir.live {
            for pane in (workspace.tabs ?? []).flatMap(\.members) {
                latest[pane.cwd] = max(latest[pane.cwd] ?? 0, dir.panes[pane.id]?.since ?? 0)
            }
        }
        return latest.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }

    /// The programs `host`'s panes were born to run (`Pane.command`), most
    /// used first: offered beside a shell when creating.
    func knownCommands(on host: Host) -> [String] {
        guard let dir = directories[host.id] else { return [] }
        let counts = dir.live.flatMap { ($0.tabs ?? []).flatMap(\.members) }.compactMap(\.command)
            .reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        return counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }

    /// Whether `host` can take a creation now (its directory followed).
    func reachable(_ host: Host) -> Bool { directories[host.id] != nil && down[host.id] == nil }

    /// A structural edit is sent once, to the home the directory identified.
    func command(_ request: WorkspaceCommand.Request, on device: String) async throws -> WorkspaceCommand.Outcome {
        if let link = down[device] { throw CreateError.refused(link.reason) }
        let node: TetherNode
        do { node = try linked() } catch { throw CreateError.refused(VigilLink.reason(error)) }
        let data = try await VigilLink.command(node, device: device, try request.line)
        let outcome = try JSONDecoder().decode(WorkspaceCommand.Outcome.self, from: data)
        guard outcome.id == request.id else { throw WireError.invalid("The reply did not match this workspace command.") }
        return outcome
    }

    /// The Mac a new workspace goes to without asking: the only one that
    /// can take it. With several, which one is yours to choose.
    var onlyReachable: Host? {
        let reachable = hosts.filter(reachable)
        return reachable.count == 1 ? reachable[0] : nil
    }

    /// Creates `birth` on `host` from a gesture: `landed` gets the new pane
    /// (the caller opens it), a failure is said once (`failure`), whichever
    /// screen asked.
    func begin(_ birth: Birth, on host: Host, landed: @escaping @MainActor (PaneRef) -> Void) {
        guard creating == nil else {
            failure = .init(title: "Not created", message: "Still creating the last one. Wait for it to open.")
            return
        }
        Task {
            do { landed(try await create(birth, on: host)) } catch {
                failure = .init(title: "Not created", message: "\(error)")
            }
        }
    }

    /// Why the last edit (a creation, a close) did not happen, until it
    /// is read: the new-workspace sheet says it while it is up, the root's
    /// alert anywhere else.
    struct Failure: Equatable {
        let title: String
        let message: String
    }
    struct ParkConfirmation {
        let action: PaneParking.Action
        let pane: PaneRef
        let status: PaneParking.Status
        let copy: ParkConfirmationText
    }
    @Published var parkConfirmation: ParkConfirmation?
    @Published var failure: Failure?

    // MARK: Closing: a pane or a tab, on its Mac

    /// A close waiting for your answer: something runs there (`Facts.busy`,
    /// the Mac's one close rule), and closing kills it.
    struct Closing: Identifiable {
        let id = UUID()
        let host: Host
        let request: WorkspaceCommand.Request
        let tab: Bool
        let busy: [String]
        let done: @MainActor () -> Void
    }
    @Published var closing: Closing?

    /// Closes the pane `anchor` (or its whole tab) on its Mac, which buries
    /// it: it waits in Recently closed, undoable, like a close made there.
    /// Asked first only when something runs in it; `done` once its Mac
    /// committed it.
    private func parkCall(_ ref: PaneRef, _ open: Open) async throws -> Data {
        guard let pairing = ref.host.pairing, hosts.contains(where: { $0.id == ref.host.id && $0.pairing == pairing }) else {
            throw WireError.unpaired
        }
        do { return try await VigilLink.call(linked(), device: ref.host.id, open) }
        catch TetherError.Offline { throw WireError.offline }
        catch TetherError.NotServed { throw WireError.refused("Vigil is not running on the pane’s Mac.") }
        catch TetherError.Refused(let why), TetherError.Failed(let why) { throw WireError.refused(why) }
    }

    func park(_ ref: PaneRef, action: PaneParking.Action, expecting: PaneParking.Status? = nil) async throws -> PaneParking.Status {
        let data = try await parkCall(ref, .park(ref.pane, request: .init(action, expecting: expecting)))
        return try JSONDecoder().decode(PaneParking.Status.self, from: data)
    }

    func parkGroup(_ action: PaneParking.Group.Action, host: Host, node: Node) {
        let title = action == .park ? "Park all" : "Wake all"
        guard let target = node.pin, node.kind == .workspace || node.kind == .tab && node.tabID != nil else {
            failure = .init(title: title, message: "This tab is no longer available.")
            return
        }
        let open = Open.parkGroup(.init(workspace: target.workspace, tab: node.tabID, action: action))
        Task {
            do {
                guard let pairing = host.pairing, hosts.contains(where: { $0.id == host.id && $0.pairing == pairing }) else {
                    throw WireError.unpaired
                }
                let data = try await VigilLink.call(linked(), device: host.id, open)
                failure = .init(title: title, message: String(decoding: data, as: UTF8.self))
            } catch { failure = .init(title: title, message: VigilLink.reason(error)) }
        }
    }

    func choosePark(_ action: PaneParking.Action, ref: PaneRef, expecting: PaneParking.Status?, conversation: ConversationRef?, instance: String?) {
        Task {
            do {
                let current = try await park(ref, action: .status)
                try ParkChoice.reviewed(current, expecting: expecting, conversation: conversation, instance: instance)
                if let copy = ParkConfirmationText(action, status: current) {
                    parkConfirmation = .init(action: action, pane: ref, status: current, copy: copy)
                } else {
                    _ = try await park(ref, action: action, expecting: current)
                }
            } catch { failure = .init(title: "Park", message: ParkChoice.reason(error)) }
        }
    }

    /// Keep each ticket's draft when navigation or a later ticket replaces
    /// the editor. A re-pairing gets its own drafts, just as its stream does.
    @Published private(set) var parkDrafts: [String: [VigilParkDraft]] = [:]
    func draftKey(_ ref: PaneRef) -> String { [ref.host.id, ref.host.pairing ?? "", ref.pane].joined(separator: "/") }

    func refreshParkDrafts(_ ref: PaneRef) {
        let paired = ref.host.pairing != nil && hosts.contains { $0.id == ref.host.id && $0.pairing == ref.host.pairing }
        let facts = paired ? directories[ref.host.id]?.panes[ref.pane] : nil
        let key = draftKey(ref)
        var held = parkDrafts[key] ?? []
        if let status = facts?.glance?.parking, let ticket = status.ticket, !held.contains(where: { $0.id.ticket == ticket }),
           let draft = VigilParkDraft(status, pairing: ref.host.pairing, control: { [weak self] action, expecting in
               guard let self else { throw WireError.refused("The pane is unavailable.") }
               _ = try await self.park(ref, action: action, expecting: expecting)
           }, send: { [weak self] post in
               guard let self else { throw WireError.refused("The pane is unavailable.") }
               _ = try await self.parkCall(ref, .parkDraft(ref.pane, post))
           }, refresh: { [weak self] in self?.refreshParkDrafts(ref) }) { held.append(draft) }
        for draft in held { draft.observe(facts, reachable: reachable(ref.host)) }
        held.removeAll { $0.finished }
        if held.map(\.id) != (parkDrafts[key] ?? []).map(\.id) {
            parkDrafts[key] = held.isEmpty ? nil : held
        }
    }

    func restart(_ ref: PaneRef, request: Restart) async throws -> Restart.Answer {
        let data = try await VigilLink.call(linked(), device: ref.host.id, .restart(ref.pane, request: request))
        return try JSONDecoder().decode(Restart.Answer.self, from: data)
    }

    /// The accounts of the pane's Mac as its router knows them
    /// (`Open.accounts`), for its Resume as panel: the document as kept, or
    /// brought up to date first (`current`).
    func accounts(_ ref: PaneRef, agent: String, current: Bool) async throws -> Data {
        try await VigilLink.call(linked(), device: ref.host.id, .accounts(agent, current: current))
    }

    func settle(_ choice: ConflictSettle, on device: String) async throws -> ConflictSettle.Outcome {
        let data = try await VigilLink.call(linked(), device: device, .settleConflict(choice))
        return try JSONDecoder().decode(ConflictSettle.Outcome.self, from: data)
    }

    func bury(_ anchor: String, tab: Bool, on host: Host, done: @escaping @MainActor () -> Void = {}) {
        guard let dir = directories[host.id], let place = dir.place(of: anchor) else {
            failure = .init(title: "Not closed", message: "That pane is no longer in a workspace on \(host.name).")
            return
        }
        let busy = place.tab.closingPanes(anchor, tab: tab).flatMap { dir.panes[$0]?.closingPrograms ?? [] }
        let request = WorkspaceCommand.Request(session: place.workspace.name, revision: place.workspace.layoutRevision,
                                               operation: tab ? "close_tab" : "close_pane", anchor: anchor)
        let closing = Closing(host: host, request: request, tab: tab || place.tab.closesWithPane(anchor), busy: busy, done: done)
        if busy.isEmpty { confirm(closing) } else { self.closing = closing }
    }

    /// The person's Open pane on an abnormal end uses the home's normal
    /// lifecycle command. A stale sheet cannot reopen a different end.
    func openEnded(_ ref: PaneRef, end: PaneEnd) async {
        guard let dir = directories[ref.host.id], reachable(ref.host), dir.panes[ref.pane]?.abnormalEnd == end,
              dir.panes[ref.pane]?.alive == false, let place = dir.place(of: ref.pane) else {
            failure = .init(title: "Pane changed", message: "Check the current pane on " + ref.host.name + ".")
            return
        }
        let request = WorkspaceCommand.Request(session: place.workspace.name, revision: place.workspace.layoutRevision, operation: "open_pane", anchor: ref.pane)
        do {
            let answer = try await command(request, on: ref.host.id)
            guard answer.ok else { throw CreateError.refused(answer.message) }
            opening = ref
        } catch {
            failure = .init(title: "Open pane", message: VigilLink.reason(error) + ". Check the list before trying again.")
        }
    }

    /// Sends a close (asked, or nothing to ask).
    func confirm(_ closing: Closing) {
        let host = closing.host
        let request = closing.request
        let fields: LogFields = ["id": request.id.uuidString, "op": request.operation, "mac": host.name, "anchor": request.anchor]
        receipts.info("close", "sent", fields)
        Task {
            do {
                let outcome = try await command(request, on: host.id)
                guard outcome.ok else {
                    receipts.warn("close", "refused", fields.merging(["code": outcome.code, "why": outcome.message]) { a, _ in a })
                    failure = .init(title: "Not closed", message: outcome.message)
                    return
                }
                receipts.info("close", "committed", fields)
                closing.done()
            } catch {
                receipts.error("close", "outcome unknown", fields.merging(["err": error]) { a, _ in a })
                failure = .init(title: "Not closed",
                                message: "\(VigilLink.reason(error)). It may have closed: check the list before trying again.")
            }
        }
    }

    /// The new-workspace sheet, when it is up: on which Mac and in which
    /// folder it starts (the pane you were in, else the Mac you last used).
    struct Compose: Identifiable {
        let id = UUID()
        var host: Host?
        var folder: String?
    }
    @Published var composing: Compose?

    /// Whether closing `pane` closes its whole tab, dock and all: it is the
    /// tab's only pane (the home's rule for `close_pane`).
    func closesTab(_ pane: String, on host: Host) -> Bool {
        directories[host.id]?.place(of: pane)?.tab.closesWithPane(pane) == true
    }

    /// The folder a pane started in, as its Mac lists it.
    func folder(of pane: String, on host: Host) -> String? { directories[host.id]?.place(of: pane)?.pane.cwd }

    /// The Mac a tree row belongs to.
    func host(of node: Node) -> Host? {
        let root = node.kind == .host ? String(node.id.dropFirst("host:".count)) : node.root
        return hosts.first { $0.id == root }
    }

    private func rebuildTree() {
        let closed = deriveBurials()
        if closed != burials { burials = closed }
        let fresh = deriveTree()
        guard fresh != nodes else { return }
        writerProblems = ConversationCards.writerProblems(fresh.flatMap(\.leaves).compactMap { node in
            guard let ref = node.pane, reachable(ref.host), node.alive,
                  let glance = node.glance, let id = glance.conversation else { return nil }
            return (ConversationRef(agent: glance.agent, id: id), ref.host.name, ref.pane)
        })
        nodes = fresh
        indexTree()
        let leaves = fresh.flatMap(\.leaves)
        let gridded = leaves.filter { $0.pane != nil && $0.rows > 0 }.count
        let folded = collapsed.count
        // How each pane row draws, so "why is this row a terminal" is a read
        // of this line: its agent's glance, or the terminal (no glance: a
        // shell, a command, a broker that publishes none, one that did not
        // read; `glance_unread` names those).
        let glanced = leaves.filter { $0.glance != nil }
        let unread = leaves.filter { $0.glance == nil && $0.agent }.compactMap { leaf -> String? in
            guard let pane = leaf.paneId, let host = host(of: leaf) else { return nil }
            return directories[host.id]?.panes[pane]?.glanceError.map { _ in pane }
        }
        receipts.info("tree", "rebuilt", [
            "panes": leaves.count, "previewable": gridded, "folded": folded,
            "glance_rows": glanced.count, "terminal_rows": leaves.count - glanced.count,
            "agents_without_glance": leaves.filter { $0.glance == nil && $0.agent }.map { $0.paneId ?? $0.id },
            "glance_unread": unread,
        ])
    }

    private func deriveTree() -> [Node] {
        hosts.map { host in
            let dir = directories[host.id]
            // Out of reach with a directory on screen: that directory is as
            // old as the outage, and the row says from when.
            let subtitle: String? = down[host.id].map { d in
                if d.withheld { return d.reason }
                let attempt = "attempt \(d.attempts)"
                return dir == nil ? "\(d.reason) · \(attempt)" : "\(Self.awaySince(d.since)) · \(d.reason) · \(attempt)"
            } ?? (dir == nil ? "connecting…" : nil)
            var node = Node(id: "host:\(host.id)", kind: .host,
                            title: dir?.host ?? host.name,
                            subtitle: subtitle)
            guard let dir else { return node }
            // An away Mac's workspaces by what last mattered.
            node.children = (down[host.id] == nil ? dir.ordered : dir.byLastActivity).map { s in
                let tabs = s.tabs ?? []
                let sid = "\(host.id)/\(s.name)"
                var sess = Node(id: sid, kind: .workspace, title: s.label, emoji: s.emoji,
                                pinned: s.pinned == true, pin: PinTarget(workspace: s.name),
                                anchor: tabs.last?.panes.first?.id)
                // A move of it being decided or done, its destination's word.
                sess.subtitle = Move.note(workspace: s.name, source: host.id,
                                          destinations: hosts.map { (name: $0.name, tickets: moves[$0.id] ?? []) })
                let docked = Set(tabs.flatMap { $0.dock?.panes.map(\.id) ?? [] })
                func paneNode(_ p: Registry.Pane) -> Node {
                    let truth = dir.panes[p.id]
                    // The one rule every surface names a pane by (VigilWire's `title`).
                    let title = dir.title(of: p)
                    let alive = truth?.alive ?? false
                    let parking = truth?.glance?.parking
                    let path = dir.path(of: p.id) ?? title
                    return Node(id: "\(sid)/\(p.id)", kind: .pane, title: title, emoji: p.emoji,
                                state: truth?.shown,
                                dots: truth?.dots ?? [],
                                foldedDots: truth?.foldedDots ?? [],
                                flavor: truth?.shown == .blocked ? truth?.token?.flavor : nil,
                                alive: alive,
                                ended: alive ? nil : truth?.abnormalEnd,
                                conflict: truth?.conflict,
                                continuation: s.offlineContinuations?[p.id],
                                agent: truth?.displayedConversation?.conversation != nil || alive && Program.runsAgent(truth?.tree ?? []),
                                face: PaneFace.of(emoji: p.emoji, program: truth?.displayedConversation?.agent ?? (alive ? Program.agent(in: truth?.tree ?? []) : nil)),
                                glance: parking != nil ? truth?.glance : (alive ? truth?.meaning : nil),
                                liveProblems: truth?.liveProblems ?? [],
                                restartRecovery: truth?.glance?.isRestartRecovery == true ? truth?.glance : nil,
                                pane: alive || parking != nil ? PaneRef(host: host, pane: p.id, title: path) : nil,
                                rows: truth?.grid?.rows ?? 0, cols: truth?.grid?.cols ?? 0,
                                sizeOwner: truth?.owner ?? "",
                                path: path, workspace: s.label,
                                onAnotherMac: truth?.lookers.contains(.mac) ?? false,
                                paneId: p.id,
                                pinned: p.pinned == true, pin: PinTarget(workspace: s.name, anchor: p.id, part: .pane),
                                anchor: docked.contains(p.id) ? nil : p.id)
                }
                for (ti, t) in tabs.enumerated() {
                    let all = t.members
                    // A pinned tab has a row of its own, as a named one does:
                    // its pin sits there.
                    let showTab = tabs.count > 1 || t.label != nil || t.emoji != nil || t.pinned == true
                    if showTab {
                        let first = all.first?.id
                        var tab = Node(id: "\(sid)/\(t.id)", kind: .tab, title: dir.title(of: t), emoji: t.emoji,
                                       pinned: t.pinned == true,
                                       pin: first.map { PinTarget(workspace: s.name, anchor: $0, part: .tab) },
                                       tabID: t.id,
                                       anchor: t.panes.first?.id)
                        tab.children = all.map(paneNode)
                        sess.children.append(tab)
                    } else {
                        sess.children.append(contentsOf: all.map(paneNode))
                    }
                }
                return sess
            }
            return node
        }
    }

    // MARK: URLs (vigil://pane/<id>)

    /// `vigil://pane/<id>` (a request's Go there, from Authz): the pane is
    /// found by its daemon id on whichever Mac lists it (ids embed a random
    /// session name, unique across Macs). Directories stream, so a pane
    /// born a moment ago arrives with its Mac's next document: up to five
    /// seconds of them are awaited.
    func resolve(url: URL) async -> PaneRef? {
        let ref = VigilRef(url: url)
        guard ref?.kind == .pane || (url.scheme == "vigil" && url.host == "pane" && url.pathComponents.count == 2) else {
            receipts.warn("url", "not a pane link", ["url": url.absoluteString]); return nil
        }
        let id = url.lastPathComponent
        guard Open.validPane(id) else { receipts.warn("url", "names no pane", ["url": url.absoluteString]); return nil }
        guard let ref = await listed(id, within: 5, on: ref?.home) else {
            receipts.warn("url", "no mac lists the pane", ["pane": id])
            return nil
        }
        receipts.info("url", "pane found", ["pane": id, "mac": ref.host.name])
        return ref
    }

    /// The live pane `id` once a Mac's directory lists it, awaiting the
    /// documents that arrive within `seconds` (a pane born a moment ago
    /// arrives with its Mac's next one).
    private func listed(_ id: String, within seconds: TimeInterval, on home: String? = nil) async -> PaneRef? {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let refs = nodes.flatMap(\.leaves).compactMap(\.pane).filter { $0.pane == id && (home == nil || $0.host.id == home) }
            if refs.count == 1 { return refs[0] }
            if refs.count > 1 {
                receipts.warn("url", "several Macs list this pane", ["pane": id])
                return nil
            }
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return nil }
            await nextDirectory(within: left)
        }
    }

    /// A pane to show now (a tapped question): the root view navigates to
    /// it and clears it.
    @Published var opening: PaneRef?

    /// A pane to open with the terminal's keyboard up (an activity's
    /// Reply): the pane screen takes it once it shows that pane.
    @Published var typeInto: PaneRef?

    /// The move being looked at (`VigilPhoneMove`): the shared dialog in a
    /// sheet over the tree, until it is closed.
    @Published var moving: MoveDialogModel?

    /// `keyboard`: with the terminal's own keyboard up (an activity's Reply).
    func openPane(_ id: String, keyboard: Bool = false) {
        Task {
            guard let url = URL(string: "vigil://pane/\(id)"), let ref = await resolve(url: url) else { return }
            if keyboard { typeInto = ref }
            opening = ref
        }
    }

    // MARK: Attach

    /// A live stream to one pane (`proxy`), as an fd for the Attach backend:
    /// one end of a socketpair, the other bridged to the tether stream.
    ///
    /// Opened only while a scene is active: a pane's stream says someone is
    /// looking at it (its Mac marks it viewed from the phone), and a wake
    /// in the background (a push, a notification's reply) has nobody
    /// looking. Every caller comes through here, so the rule is here alone.
    private func attach(_ host: Host, pane: String) async throws -> Int32 {
        guard active else {
            receipts.info("stream", "not opened: no scene is active", ["mac": host.name, "pane": pane])
            throw WireError.refused("vigil is not on screen")
        }
        let stream = try await VigilLink.stream(linked(), device: host.id, .proxy(pane))
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            try? await stream.finish()
            throw WireError.refused("socketpair: \(String(cString: strerror(errno)))")
        }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let ours = fds[1]
        Task.detached { [weak self] in
            let how = await VigilLink.bridge(stream, read: ours, write: ours)
            close(ours)
            await self?.receipts.info("stream", "ended", ["mac": host.name, "pane": pane, "how": "\(how)"])
        }
        receipts.info("stream", "attached", ["mac": host.name, "pane": pane, "fd": fds[0]])
        return fds[0]
    }

    // MARK: Conversation: an agent pane's feed and its replies

    /// A pane's conversation feed (`VigilLink.feed`), followed until the
    /// caller stops iterating; why it could not be followed, as a step.
    func feed(_ ref: PaneRef) -> AsyncStream<VigilLink.FeedStep> {
        guard let node else {
            return AsyncStream { $0.yield(.waiting("vigil is not connected to tether yet")); $0.finish() }
        }
        receipts.info("feed", "following", ["mac": ref.host.name, "pane": ref.pane])
        return VigilLink.feed(node, device: ref.host.id, pane: ref.pane)
    }

    /// The page before `before`, the oldest entry the conversation holds.
    func feedEarlier(_ ref: PaneRef, _ request: FeedEarlier) async throws -> FeedPage {
        try await VigilLink.feedEarlier(linked(), device: ref.host.id, pane: ref.pane, request)
    }

    /// Types `text` into the pane as one message (`send`: one paste, one
    /// Enter), as a reply typed at its keyboard would be.
    /// A `Git.Source` call on a pane's repository, answered by its Mac with
    /// GitKit's own value, encoded (harness/GIT-VIEW.md).

    func git(_ call: GitCall, in ref: PaneRef) async throws -> Data {
        let data = try await VigilLink.call(linked(), device: ref.host.id, .git(ref.pane, call))
        receipts.info("git", "answered", ["mac": ref.host.name, "pane": ref.pane, "kind": call.kind.rawValue, "bytes": data.count])
        return data
    }

    /// A repository of the pane's Mac watched while a viewer reads it
    /// (`VigilLink.gitChanges`): one element per change.
    nonisolated func gitChanges(_ repo: String, in ref: PaneRef) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                guard let node = await self.node else { return continuation.finish() }
                for await _ in VigilLink.gitChanges(node, device: ref.host.id, pane: ref.pane, repo: repo) {
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func progressChanges(_ ref: ConversationRef, at host: Host) throws -> AsyncStream<Local.ProgressStep> {
        VigilLink.progressChanges(try linked(), device: host.id, ref: ref)
    }

    /// One ask about a pane’s documents, answered by its Mac (harness/DOCUMENTS.md).
    func documents(_ call: DocumentCall, in ref: PaneRef) async throws -> Data {
        let data = try await VigilLink.call(linked(), device: ref.host.id, .documents(ref.pane, call))
        receipts.info("documents", "answered", ["mac": ref.host.name, "pane": ref.pane, "kind": call.kind.rawValue, "bytes": data.count])
        return data
    }

    /// The pane's documents watched on its Mac while a viewer reads them.
    nonisolated func documentChanges(in ref: PaneRef) -> AsyncStream<DocumentChange> {
        AsyncStream { continuation in
            let task = Task {
                guard let node = await self.node else { return continuation.finish() }
                for await change in VigilLink.documentChanges(node, device: ref.host.id, pane: ref.pane) {
                    continuation.yield(change)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The ask of `request` as the pane's Mac's surface holds it, now and at
    /// each change (nil: not there, or the Mac out of reach).
    func ask(_ request: String, in ref: PaneRef) -> AsyncStream<Asks.Standing?> {
        guard let node else { return AsyncStream { $0.yield(nil); $0.finish() } }
        let lists = VigilLink.asks(node, device: ref.host.id, pane: ref.pane)
        return AsyncStream { continuation in
            let task = Task {
                var last: Asks.Standing??
                for await list in lists {
                    let held = list.first { $0.id == request }
                    guard last != .some(held) else { continue }
                    last = .some(held)
                    continuation.yield(held)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The person's answer to a pane's ask, taken by its Mac as its own
    /// app's press is; that Mac's words for what came of it.
    func answer(_ press: Asks.Press, in ref: PaneRef) async throws -> String {
        let said = try await VigilLink.answer(linked(), device: ref.host.id, press)
        receipts.info("feed", "answered", ["mac": ref.host.name, "pane": ref.pane, "request": String(press.shown.request.prefix(8)),
                                          "answer": press.answer.id])
        return said
    }

    /// Only a standalone question with the exact binding the button
    /// showed can take this tap. A revision needs another look.
    func answerFromActivity(device: String, request: String, action: String, shown: String) async {
        let fields: LogFields = ["request": String(request.prefix(8)), "answer": action]
        let offline = "Vigil couldn’t reach the Mac. Open the pane to check the question."
        let changed = "The question changed or ended. Open the pane to see what’s current."
        guard let node = node ?? VigilAuthz.shared.runtime.node else {
            receipts.warn("activity", "not connected to tether", fields)
            return await activityFailure("Answer not sent", offline)
        }
        let lists = VigilLink.asks(node, device: device, pane: nil, emptyWhenOffline: false)
        let snapshot = await withTaskGroup(of: [Asks.Standing]?.self) { group in
            group.addTask {
                var iterator = lists.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let snapshot else {
            receipts.warn("activity", "no question list from Mac", fields)
            return await activityFailure("Answer not sent", offline)
        }
        guard let found = snapshot.first(where: { $0.id == request }),
              let press = found.activityPress(action, preview: shown) else {
            receipts.info("activity", "question changed or ended, tap ignored", fields)
            return await activityFailure("Answer not sent", changed)
        }
        do {
            let said = try await VigilLink.answer(node, device: device, press)
            receipts.info("activity", "answered", fields.merging(["said": said]) { a, _ in a })
        } catch WireError.refused(let why) {
            receipts.warn("activity", "answer refused", fields.merging(["why": why]) { a, _ in a })
            await activityFailure("Answer not accepted", why == Asks.notTaken ? changed : "Open the pane to review the question on the Mac.")
        } catch {
            // The request may have arrived even though its receipt did not.
            receipts.error("activity", "answer unconfirmed", fields.merging(["why": VigilLink.reason(error)]) { a, _ in a })
            await activityFailure("Answer not confirmed", "The Mac didn’t confirm your answer. Check the pane before trying again.")
        }
    }

    /// Presses one of the agent's keys in its pane; the Mac's account of
    /// what it did (it checks each step against the transcript).
    func press(_ key: PaneKey, in ref: PaneRef) async throws -> String {
        // Lossy on purpose: a bad byte reads as U+FFFD, the rest still reads.
        // swiftlint:disable:next optional_data_string_conversion
        let said = String(decoding: try await VigilLink.call(linked(), device: ref.host.id, .key(ref.pane, key)), as: UTF8.self)
        receipts.info("feed", "key pressed", ["mac": ref.host.name, "pane": ref.pane, "key": key.rawValue, "said": said])
        return said
    }

    /// A reply under a notification, to a pane named by its Mac and its id
    /// alone (the app may hold no directory yet). The person's own words
    /// go as `say`: a message for the pane's agent where its Mac hands one,
    /// typed otherwise. A canned answer (Continue, Yes) is a key the person
    /// chose by name, typed at the prompt as it was asked (`send`).
    func reply(_ text: String, pane: String, mac: String, canned: Bool) async throws {
        guard Open.validPane(pane), Open.validText(text) else { throw WireError.refused("not a line a pane takes") }
        let answer = try await VigilLink.call(linked(), device: mac, canned ? .send(pane, text: text) : .say(pane, text: text))
        receipts.info("feed", "reply sent", ["mac": String(mac.prefix(10)), "pane": pane, "bytes": text.utf8.count, "from": "notification",
                                             "how": canned ? "typed, canned" : Self.said(answer)])
    }

    /// The person's words for the pane (the reply box, Documents' Tell):
    /// its Mac decides between a message and typing (`Open.say`). Answers
    /// what it did, in words.
    @discardableResult
    func say(_ text: String, to ref: PaneRef) async throws -> String {
        let said = Self.said(try await VigilLink.call(linked(), device: ref.host.id, .say(ref.pane, text: text)))
        receipts.info("feed", "reply sent", ["mac": ref.host.name, "pane": ref.pane, "bytes": text.utf8.count, "how": said])
        return said
    }

    private static func said(_ answer: Data) -> String {
        (try? JSONDecoder().decode(Said.self, from: answer))?.words ?? "sent"
    }

    // MARK: Surfaces: the model owns every live stream

    /// One surface per pane, owned HERE (never by a view's @State): a
    /// surface is a stream to a daemon, an identity the screens borrow.
    /// A row's preview and the pane screen show the SAME surface; hosting
    /// (which container holds the UIView right now) is the representable's
    /// business (`SurfaceHost`), lifetime is this table's.
    private(set) var surfaces: [String: TerminalSurface] = [:]
    /// The pane the screen shows, ONE fact: rows read it to know their
    /// view is borrowed, the occlusion policy reads it to idle the rest.
    @Published private(set) var presenting: PaneRef?

    // MARK: Previews follow the viewport
    //
    // The tree realizes a whole host at once (a host is one nested VStack
    // in the LazyVStack), so "realized" says nothing about "visible". Rows
    // report their frame in the tree's space, the tree reports its size,
    // and the cap's slots go to the rows actually in view, nearest the
    // centre first. Frames are written into non-observed storage per
    // scroll frame; only a CHANGE of the previewed set publishes.

    /// Every realized preview row's frame in the tree's coordinate space.
    private var rowFrames: [String: CGRect] = [:]
    private var treeViewport: CGSize = .zero
    /// The panes whose rows show a live preview right now.
    @Published private(set) var previewed = Set<String>()

    func rowFrame(_ ref: PaneRef, _ frame: CGRect) {
        if rowFrames[ref.pane] == nil {
            receipts.info("tree", "row reported", ["pane": ref.pane, "top": Int(frame.minY), "bottom": Int(frame.maxY)])
        }
        rowFrames[ref.pane] = frame
        allocatePreviews()
    }

    func treeSize(_ size: CGSize) {
        treeViewport = size
        receipts.info("tree", "viewport", ["width": Int(size.width), "height": Int(size.height)])
        allocatePreviews()
    }

    /// A preview row left the tree (scrolled out of the realized range,
    /// or the tree itself is hidden under a pushed screen). The surface
    /// stays while the screen shows it; `present(nil)` sweeps on return.
    func rowDisappeared(_ ref: PaneRef) {
        rowFrames[ref.pane] = nil
        allocatePreviews()
    }

    private func allocatePreviews() {
        // Slots are handed out only while a scene is active (`attach` opens
        // nothing otherwise): rows that report frames during a wake in the
        // background get none, and ask when the app is back in front.
        guard active else { return }
        let viewport = CGRect(origin: .zero, size: treeViewport)
        let wanted = rowFrames
            .filter { $0.value.intersects(viewport) }
            .sorted { abs($0.value.midY - viewport.midY) < abs($1.value.midY - viewport.midY) }
            .prefix(Self.surfaceCap)
            .map(\.key)
        let set = Set(wanted)
        guard set != previewed else { return }
        previewed = set
        receipts.info("tree", "previews", [
            "panes": Array(wanted), "rows": rowFrames.count,
            "width": Int(treeViewport.width), "height": Int(treeViewport.height),
        ])
        if presenting == nil { sweepUnwanted() }
    }

    /// Ends every surface no previewed row holds, ONE turn later: rows
    /// report frames one at a time within a layout pass, and a sweep at
    /// each report would end a preview the next report wants back. Under
    /// a pushed screen nothing ends (the presented surface is borrowed);
    /// the return schedules its own, later sweep.
    private var sweepScheduled = false
    private func sweepUnwanted(after delay: TimeInterval = 0) {
        guard !sweepScheduled else { return }
        sweepScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.sweepScheduled = false
            guard self.presenting == nil else { return }
            for pane in self.surfaces.keys where !self.previewed.contains(pane) { self.endSurface(pane) }
        }
    }

    /// Every live surface is a full Metal renderer and a stream: seven
    /// focused full-grid renderers ran the phone hot, so six at most, the
    /// screen's included.
    static let surfaceCap = 6

    /// The surface for a pane, made if there is none; its stream comes on
    /// its own (`connect`). `nil` when the cap is reached (rows show a
    /// placeholder; the screen always gets one: it evicts an idle row's
    /// surface) or the core made none.
    func surface(for ref: PaneRef, app: ghostty_app_t, screen: Bool) -> TerminalSurface? {
        if let existing = surfaces[ref.pane] {
            // Shown again: a Mac that said no is asked again too.
            existing.askForStream()
            return existing
        }
        if surfaces.count >= Self.surfaceCap {
            guard screen, let victim = surfaces.keys.first(where: { $0 != ref.pane && $0 != presenting?.pane }) else {
                receipts.info("surface", "cap reached; not shown", ["pane": ref.pane, "cap": Self.surfaceCap])
                return nil
            }
            receipts.info("surface", "cap reached; evicted for the screen", ["pane": victim, "for": ref.pane])
            endSurface(victim)
        }
        let view = TerminalSurface(app, pane: ref.pane)
        guard view.surface != nil else { return nil }
        view.onStreamWanted = { [weak self] in self?.connect(ref) }
        surfaces[ref.pane] = view
        return view
    }

    /// The one loop that gets a terminal its stream, the first and every one
    /// after a loss: dialed until its Mac answers, for as long as the
    /// terminal stands, wants one and someone is looking. One per pane.
    /// Anything that may have changed the answer calls it: the terminal
    /// itself, the app back in front, its Mac followed again.
    private var connecting: [String: Task<Void, Never>] = [:]

    private func connect(_ ref: PaneRef) {
        guard active, connecting[ref.pane] == nil,
              let view = surfaces[ref.pane], view.wantsStream else { return }
        connecting[ref.pane] = Task { [weak self] in
            await self?.dial(ref, for: view)
            guard let self, !Task.isCancelled else { return }
            self.connecting[ref.pane] = nil
        }
    }

    private func dial(_ ref: PaneRef, for view: TerminalSurface) async {
        var pause = Duration.milliseconds(200)
        // A stream lost as soon as it was given is no answer: without the
        // pause, a Mac that takes and drops them would be dialed in a spin.
        if let taken = view.streamTaken, taken.duration(to: .now) < .seconds(2) {
            pause = .seconds(2)
            try? await Task.sleep(for: pause)
        }
        while !Task.isCancelled, active, view.wantsStream {
            do {
                let fd = try await attach(ref.host, pane: ref.pane)
                // A terminal ended meanwhile closes it.
                view.take(stream: fd)
                return
            } catch WireError.refused(let why) {
                // Left the screen during the dial: asked again when back.
                guard active, !Task.isCancelled else { return }
                receipts.error("surface", "its Mac refused the stream", ["pane": ref.pane, "why": why])
                view.refused(why)
                return
            } catch {
                receipts.warn("surface", "not reached; dialing again", [
                    "pane": ref.pane, "mac": ref.host.name, "err": error, "pause": "\(pause)",
                ])
            }
            // Nothing on the phone says when its network carries again.
            try? await Task.sleep(for: pause)
            pause = min(pause * 2, .seconds(2))
        }
    }

    func endSurface(_ pane: String) {
        connecting.removeValue(forKey: pane)?.cancel()
        guard let view = surfaces.removeValue(forKey: pane) else { return }
        view.detach()
        receipts.info("surface", "ended", ["pane": pane, "live": surfaces.count])
    }

    /// The pane screen is showing `ref` (nil = the tree). Occlusion
    /// follows: only the presented surface renders while a screen is up;
    /// with the tree up, every row's surface renders.
    func present(_ ref: PaneRef?) {
        guard presenting != ref else { return }
        presenting = ref
        receipts.info("pane", "present", ["pane": ref?.pane ?? "tree"])
        for (pane, view) in surfaces {
            view.visible = ref == nil || pane == ref?.pane
        }
        if let ref { markSeen(ref) }
        // Back on the tree: rows re-report their frames within a frame
        // (the stack's pop lays the list out after this); a surface no
        // visible row wants by then ends. Deferred, never at the pop
        // itself, so a return never re-dials what the rows still show.
        if ref == nil { sweepUnwanted(after: 0.5) }
    }

    /// The screen showing `ref` went away. Only that screen's presentation
    /// ends: a screen replacing it (a pane just created, opened over this
    /// one) may already present its own, and a late disappearance must
    /// not take it back to the tree (whose sweep would end its surface).
    func dismissed(_ ref: PaneRef) {
        guard presenting == ref else {
            receipts.info("pane", "dismissed after another took the screen", ["pane": ref.pane])
            return
        }
        present(nil)
    }

    /// The app is in front (its scene active): what it presents is in front
    /// of you, and only then does a pane's stream open (`attach`).
    private var active = false

    /// `background`: the app left the screen (not merely covered: the app
    /// switcher, a system sheet). Its connections close (`VigilAuthz.leave`)
    /// and every preview slot is taken back, so no row dials again when its
    /// stream ends or a directory arrives during a wake; active again, the
    /// rows in view get their slots and dial.
    func scene(active: Bool, background: Bool) {
        if background { VigilPhoneMessages.shared.background() }
        if active {
            VigilPhoneMessages.shared.foreground()
            readPeers()
        }
        if background, !previewed.isEmpty {
            previewed = []
            receipts.info("tree", "previews", ["panes": [String](), "why": "the app left the screen"])
        }
        guard self.active != active else { return }
        self.active = active
        receipts.info("scene", active ? "active" : "not active")
        if active {
            allocatePreviews()
            for view in surfaces.values { view.askForStream() }
        }
    }

    /// A pane shown full screen here was seen: the fact belongs to ITS Mac
    /// (`vigild seen`, PROTOCOL.md), written only on a seen-flip (an
    /// outcome not yet seen), the directory updated optimistically so the
    /// row decays with the glance and the Mac's next document confirms it.
    private func markSeen(_ ref: PaneRef) {
        guard let truth = directories[ref.host.id]?.panes[ref.pane], let revision = truth.unseenRevision else { return }
        directories[ref.host.id]?.panes[ref.pane]?.seen = truth.since
        do {
            guard let intents else { throw WireError.refused("vigil is not connected to tether yet") }
            // Kept until the Mac answers (a newer state there by then refuses
            // it, as it should): `heard` says how it landed.
            let id = try intents.send(device: ref.host.id, .seen(ref.pane, revision: revision))
            seenSent[id] = (ref, revision, truth.seen)
            receipts.info("seen", "sent", ["pane": ref.pane, "mac": ref.host.name, "id": String(id.prefix(8))])
        } catch {
            unsee(ref, revision: revision, before: truth.seen)
            receipts.error("seen", "not marked", ["pane": ref.pane, "mac": ref.host.name, "err": error])
        }
    }

    /// A seen mark the Mac did not take: the row shows what it showed before,
    /// unless the Mac has moved on since.
    private func unsee(_ ref: PaneRef, revision: String, before: Double?) {
        if directories[ref.host.id]?.panes[ref.pane]?.stateRevision == revision {
            directories[ref.host.id]?.panes[ref.pane]?.seen = before
        }
    }

    /// An answer to one of this phone's intents (every one, also those sent
    /// before a restart): a seen mark's, or the agents activity's.
    private func heard(_ answer: VigilIntents.Answer) {
        let mac = hosts.first { $0.id == answer.device }?.name ?? String(answer.device.prefix(10))
        guard answer.key?.hasPrefix("seen ") == true else { return VigilAgents.heard(answer, mac: mac) }
        let sent = seenSent.removeValue(forKey: answer.id)
        let fields: LogFields = ["pane": sent?.ref.pane ?? String(answer.key?.dropFirst(5) ?? ""), "mac": mac]
        switch answer.heard {
        case .applied:
            receipts.info("seen", "marked", fields)
        case .refused(let why, _), .dropped(let why), .lost(let why):
            // A seen mark is let go: the Mac's directory says what holds.
            if let sent { unsee(sent.ref, revision: sent.revision, before: sent.before) }
            receipts.warn("seen", "not marked", fields.merging(["why": why]) { a, _ in a })
        }
    }

    // MARK: Index (derived with the tree, never walked in a body)

    private(set) var paneNodes: [PaneRef: Node] = [:]

    func node(for ref: PaneRef) -> Node? { paneNodes[ref] }

    /// Every live pane on a Mac, in the tree's order (each named by its
    /// `path`).
    func livePanes(on host: Host) -> [Node] {
        nodes.first { $0.id == "host:\(host.id)" }?.leaves.filter { $0.pane != nil } ?? []
    }

    private func indexTree() {
        var panes: [PaneRef: Node] = [:]
        for leaf in nodes.flatMap(\.leaves) {
            guard let ref = leaf.pane else { continue }
            panes[ref] = leaf
        }
        paneNodes = panes
    }
}
