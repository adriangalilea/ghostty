import Combine
import Ink
import SwiftUI
import UIKit
import TetherKit
import VigilLink
import VigilWire

/// Each paired host's chats as the phone draws them: one store per host
/// (`VigilChats`, the Mac app's own), drawn by the Mac's own views
/// (`VigilChat`, `VigilPaneChat`, `MessagesMark`).
///
/// Nothing carries a host's chats to the phone yet, so every host stands
/// out of reach and says so: "can't reach this host's chats yet" is drawn
/// apart from a host that answers and has none. What follows a host feeds
/// its store (`VigilChats.take`), and nothing else here changes then.
@MainActor
final class VigilPhoneMessages: ObservableObject {
    static let shared = VigilPhoneMessages()

    /// Each paired host's chats, by its tether root.
    @Published private(set) var hosts: [String: VigilChats] = [:]
    /// The questions this phone can answer, and the hosts that ask them.
    @Published private(set) var answerable: [Asks.Standing] = []
    var asking: [String] { hosts.keys.filter { hosts[$0]?.asks.contains(where: \.standalone) == true }.sorted() }
    private var pairings: [String: String] = [:]
    private var suspended = false
    private var followers: [String: Task<Void, Never>] = [:]
    /// What the tree's rows and the tab's badge draw, apart from the chats:
    /// only a changed count repaints them.
    let marks = Marks()

    @MainActor
    final class Marks: ObservableObject {
        @Published fileprivate(set) var unreadByPane: [String: [String: Int]] = [:]
        @Published fileprivate(set) var waitingByPane: [String: [String: Set<String>]] = [:]
        /// What the person has not read, on every host.
        @Published fileprivate(set) var unread = 0

        func unread(root: String, pane: String) -> Int { unreadByPane[root]?[pane] ?? 0 }
        func waiting(root: String, pane: String) -> Set<String> { waitingByPane[root]?[pane] ?? [] }
    }

    private static let notCarried = "Its chats are not sent to the phone yet."
    private struct Failed: Error, CustomStringConvertible { let description: String }

    private init() {}

    /// One store per enrollment. Re-pairing the same root retires its cards
    /// and every press closure made under its previous enrollment.
    func macs(_ current: [String: String], node: TetherNode) {
        var next = hosts
        for (root, previous) in pairings where current[root] != previous {
            followers.removeValue(forKey: root)?.cancel()
            next.removeValue(forKey: root)?.asked([])
        }
        pairings = current
        for (root, pairing) in current where next[root] == nil {
            let chats = VigilChats(host: VigilChatHost(
                page: { _, _, _ in throw Failed(description: Self.notCarried) },
                post: { _ in throw Failed(description: Self.notCarried) },
                act: { _ in throw Failed(description: Self.notCarried) },
                withdrawWait: { _ in throw Failed(description: Self.notCarried) },
                answer: { press in
                    let live = try await VigilPhone.shared.linked()
                    guard try VigilLink.macs(live).first(where: { $0.root == root })?.pairing == pairing else {
                        throw Failed(description: "This Mac's pairing has changed.")
                    }
                    return try await VigilLink.answer(live, device: root, press)
                },
                open: { pane in Self.open(root: root, pane: pane) },
                mention: { _, _ in throw Failed(description: Self.notCarried) }))
            chats.unreachable(Self.notCarried)
            chats.changed = { [weak self] in self?.remark() }
            next[root] = chats
        }
        if next.count != hosts.count || next.contains(where: { hosts[$0.key] !== $0.value }) {
            hosts = next
            remark()
        }
        reconnect(node)
    }

    func background() {
        suspended = true
        for task in followers.values { task.cancel() }
        followers.removeAll()
        for chats in hosts.values { chats.asked([]) }
    }

    func foreground() { suspended = false }

    /// Tether retries a connection loss itself. A subscription that ended
    /// completely is reopened on the next contact or peer-list read.
    var needsContact: Bool { !suspended && followers.count < hosts.count }

    private func reconnect(_ node: TetherNode) {
        guard !suspended else { return }
        for (root, chats) in hosts where followers[root] == nil {
            followers[root] = Task { [weak self] in
                for await asks in VigilLink.asks(node, device: root, pane: nil) {
                    guard !Task.isCancelled, self?.hosts[root] === chats else { return }
                    chats.asked(asks)
                }
                guard !Task.isCancelled, self?.hosts[root] === chats else { return }
                chats.asked([])
                self?.followers[root] = nil
            }
        }
    }

    func chats(_ root: String) -> VigilChats? { hosts[root] }

    private func remark() {
        let answerable = asking.flatMap { hosts[$0]?.asks.filter(\.standalone) ?? [] }
        if answerable != self.answerable { self.answerable = answerable }
        let unreadByPane = hosts.mapValues(\.marks.unread), waitingByPane = hosts.mapValues(\.marks.waiting)
        let unread = hosts.values.reduce(0) { $0 + $1.unread }
        if unreadByPane != marks.unreadByPane { marks.unreadByPane = unreadByPane }
        if waitingByPane != marks.waitingByPane { marks.waitingByPane = waitingByPane }
        if unread != marks.unread { marks.unread = unread }
    }

    /// A pane of the host `root` as its row names it (`Directory.title(of:)`):
    /// what a chat and a watch call it. Its id while no directory lists it.
    static func title(root: String, pane: String) -> String {
        guard let directory = VigilPhone.shared.directories[root], let place = directory.place(of: pane) else { return pane }
        return directory.title(of: place.pane)
    }

    /// Go to a pane from a chat or a watch: the pane screen, over whatever shows.
    static func open(root: String, pane: String, from scope: String = "messages") {
        let phone = VigilPhone.shared
        let mac = phone.hosts.first { $0.id == root }?.name ?? ""
        if let node = phone.node(for: PaneRef(host: .init(id: root, name: mac), pane: pane, title: "")), let ref = node.pane {
            phone.opening = ref
        } else {
            phone.openPane(pane)
        }
        phone.receipts.info(scope, "went to a pane", ["pane": pane])
    }
}

/// One line above either phone tab while a question can be answered here,
/// its cards a tap away: they never take the screen from what the person
/// is doing. One Authz carries is Authz's to show, never repeated here.
struct PhonePendingQuestions: View {
    @ObservedObject private var store = VigilPhoneMessages.shared
    @ObservedObject private var phone = VigilPhone.shared
    @State private var open = false

    var body: some View {
        if let first = store.answerable.first {
            Button { open = true } label: {
                InkInline(.gap(.sm)) {
                    Image(systemName: "eye.fill").ink(.size(.sm).ink(.color(.needsYou)))
                    Text(first.ask.request.asks.first?.question ?? "A question for you").ink().lineLimit(1)
                    Spacer(minLength: 0)
                    if store.answerable.count > 1 {
                        Text("1 of \(store.answerable.count)").ink(.detail).lineLimit(1).fixedSize()
                    }
                    Image(systemName: "chevron.right").ink(.caption.ink(.muted))
                }
                .ink(.pad(.horizontal, .md).pad(.vertical, .sm))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(.bar)
            .accessibilityHint("Shows what waits for your answer")
            .sheet(isPresented: $open) { PhoneQuestionsSheet() }
        }
    }
}

/// Every question that can be answered here, of every Mac.
private struct PhoneQuestionsSheet: View {
    @ObservedObject private var store = VigilPhoneMessages.shared
    @ObservedObject private var phone = VigilPhone.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                InkStack(.page) {
                    ForEach(store.asking, id: \.self) { root in
                        if let chats = store.hosts[root], let host = phone.hosts.first(where: { $0.id == root }) {
                            VigilQuestions(chats: chats, mac: host.name, relayed: false) { request in
                                phone.receipts.info("asks", "question appeared", ["request": request, "mac": host.name])
                            }
                        }
                    }
                }
            }
            .navigationTitle("Questions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Later") { dismiss() } } }
        }
    }
}

/// Every paired host's chats: the Messages tab. One host: its chats. More:
/// each host with how it stands, its chats a press away.
struct PhoneMessagesScreen: View {
    @ObservedObject private var store = VigilPhoneMessages.shared
    @ObservedObject private var phone = VigilPhone.shared

    var body: some View {
        let hosts = phone.hosts.filter { store.hosts[$0.id] != nil }
        Group {
            if hosts.count == 1, let chats = store.hosts[hosts[0].id] {
                PhoneHostChats(chats: chats)
            } else if hosts.isEmpty {
                InkEmpty("No host is paired with this phone", symbol: "envelope")
            } else {
                InkScreen {
                    InkStack(.rows) {
                        ForEach(hosts, id: \.id) { host in
                            if let chats = store.hosts[host.id] {
                                NavigationLink {
                                    PhoneHostChats(chats: chats).navigationTitle(host.name).toolbarTitleDisplayMode(.inline)
                                } label: {
                                    PhoneHostRow(name: host.name, chats: chats)
                                }
                                .buttonStyle(.row)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Messages")
        .toolbarTitleDisplayMode(.inline)
    }
}

private struct PhoneHostChats: View {
    @ObservedObject var chats: VigilChats
    @State private var chosen: String?

    var body: some View { VigilChat(chats: chats, chosen: $chosen) }
}

/// A host in the list of hosts: its name, and whether its chats are
/// reached, none, or how many are unread.
private struct PhoneHostRow: View {
    let name: String
    @ObservedObject var chats: VigilChats

    var body: some View { InkRow(name, detail: standing, opens: true) }

    private var standing: String {
        switch chats.reach {
        case .unreachable(let why): "Can't reach this host's chats yet. \(why)"
        case .waiting: "Reaching its chats…"
        case .reached: chats.rows.isEmpty ? "You have no chats" : "\(chats.rows.count) chats, \(chats.unread) unread"
        }
    }
}

/// A pane's agent's chat, the pane screen's Messages mode. The pane
/// screen's bar names the pane; the column says which chat it shows.
struct PaneMessages: View {
    let root: String
    let pane: String
    @ObservedObject private var store = VigilPhoneMessages.shared

    var body: some View {
        if let chats = store.hosts[root] {
            VigilPaneChat(pane: pane, chats: chats, waiting: chats.marks.waiting(pane: pane))
        } else {
            InkEmpty("That host is not paired with this phone", symbol: "envelope")
        }
    }
}

/// A row's marks for its pane's chats, or a folded row's panes'.
struct PhoneMessagesMark: View {
    let refs: [PaneRef]
    let sizes: PaneMarkSizes
    @ObservedObject private var marks = VigilPhoneMessages.shared.marks

    var body: some View {
        // What waits on your answer first, each once across the folded
        // panes; then what you have not read.
        WaitingMark(
            messages: refs.reduce(into: Set<String>()) { $0.formUnion(marks.waiting(root: $1.host.id, pane: $1.pane)) }, sizes: sizes)
        MessagesMark(unread: refs.reduce(0) { $0 + marks.unread(root: $1.host.id, pane: $1.pane) }, sizes: sizes)
    }
}
