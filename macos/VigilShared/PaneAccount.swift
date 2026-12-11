import Ink
import SwiftUI
import VigilWire

/// A pane's account and every move of its conversation to another, as its
/// row knows them: the one model behind the account label and its card, on
/// the Mac and the phone. The accounts themselves are agent-hud's document
/// (`VigilAccountFacts`); the switch is its broker's (`Restart.Status`).
struct PaneAccount: Equatable {
    let row: String
    /// The account the agent runs on now.
    let profile: String
    /// `claude`, `codex`.
    let agent: String
    /// Where the pane's Mac reads its accounts.
    let key: VigilAccountFacts.Key
    /// What a switch is chosen over; nil while no conversation runs there.
    let menu: PaneGlance.ResumeMenu?
    let conversation: String?
    let resume: Restart.Status?
    /// The agent said its account cannot take a turn.
    let block: AccountBlock?
    /// A turn runs: a switch waits for its end unless asked for now.
    let busy: Bool

    var router: String { agent == "codex" ? "cx" : "c" }
    var agentName: String { Restart.agentName(agent) }
    /// A switch under way: kept for the turn's end, ending, reopening.
    var switching: Restart.Status? { resume.flatMap { $0.phase.over ? nil : $0 } }
    /// A switch that ended other than asked.
    var failed: Restart.Status? { resume.flatMap { $0.phase.needsPerson ? $0 : nil } }

    /// What the label says at a glance, one cue at a time, the most urgent first.
    enum Cue: Equatable {
        case plain
        /// A limit is close to spent.
        case near
        /// No turn can run on it: spent, signed out, or the agent said so.
        case out
        case switching(to: String, waiting: Bool)
        case failed
    }

    func cue(_ accounts: AgentAccounts?, now: Date) -> Cue {
        if failed != nil { return .failed }
        if let switching { return .switching(to: switching.account, waiting: switching.phase == .waiting) }
        if block != nil { return .out }
        guard let accounts, let account = accounts.account(profile) else { return .plain }
        if account.login.state == .loggedOut || accounts.route(for: menu?.model)?.spent.contains(profile) == true { return .out }
        if account.usage.error == nil, account.limits.contains(where: { $0.spent || ($0.percent(at: now) ?? 0) >= 80 }) { return .near }
        return .plain
    }

    struct Line {
        let account: AgentAccounts.Account
        /// The router passes it over for the model while another is left.
        let spent: Bool
        /// A bare launch of the pane's model would start on it now.
        let pick: Bool
        var usable: Bool { !spent && account.login.state != .loggedOut }
    }

    /// Every account as agent-hud's document weighs them for the model the
    /// pane runs: its route's order, then any account the route did not weigh.
    func lines(_ accounts: AgentAccounts?) -> [Line] {
        guard let accounts else { return [] }
        let route = accounts.route(for: menu?.model)
        let ordered = (route?.order ?? []).compactMap { accounts.account($0) }
        let listed = ordered + accounts.accounts.filter { entry in !ordered.contains { $0.name == entry.name } }
        return listed.map { Line(account: $0, spent: route?.spent.contains($0.name) ?? false, pick: route?.pick == $0.name) }
    }

    /// A switch to `account`, chosen over what the row shows now.
    func selection(_ account: String, login: String? = nil, over: UUID? = nil) -> Restart.Selection? {
        guard let menu, let conversation else { return nil }
        return Restart.Selection(instance: menu.instance, revision: menu.revision, conversation: conversation,
                                 account: account, login: login, over: over ?? menu.scheduled)
    }
}

/// The account's name on a pane row, in its state's colour, with what a
/// switch is doing: the one place a row says anything of its account.
struct PaneAccountLabel<Card: View>: View {
    let account: PaneAccount
    let read: VigilAccountFacts.Ask
    /// The card it opens, hung from the label itself.
    @ViewBuilder let card: () -> Card
    @ObservedObject private var store = VigilAccountFacts.shared
    @ObservedObject private var cards = PaneAccountCards.shared
    @State private var hovered = false

    private var open: Bool { cards.open?.row == account.row }

    var body: some View {
        cued
            .padding(.horizontal, .inkTight)
            // Under the hand it reads as what it is: something to press.
            .background((hovered || open) ? Color.inkRowHover : .clear, in: Capsule())
            .contentShape(Capsule())
            #if os(macOS)
            .pointerStyle(.link)
            #endif
            .inkHover { inside in
                hovered = inside
                cards.pointer(onLabel: inside, row: account.row)
            }
            .onTapGesture { cards.open = .init(row: account.row, hover: false) }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { cards.open = .init(row: account.row, hover: false) }
            .inkPopover(isPresented: Binding(get: { open }, set: { shown in
                if !shown, open { cards.open = nil }
            }), attachment: .arrow()) {
                card().inkHover { inside in cards.pointer(inCard: inside, row: account.row) }
            }
            // Its colour needs the accounts as last kept: read once when the
            // row first shows, never asked of a provider for it.
            .task(id: account.key) { store.want(account.key, current: false, ask: read) }
    }

    private var cued: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            let cue = account.cue(store.reading(account.key)?.facts, now: clock.date)
            HStack(spacing: 2) {
                switch cue {
                case .switching(let to, let waiting):
                    if to != account.profile { Text(account.profile + " → " + to) } else { Text(to) }
                    Image(systemName: waiting ? "clock" : "arrow.triangle.2.circlepath")
                        .symbolEffect(.rotate, options: .repeating, isActive: !waiting)
                case .failed:
                    Text(account.profile)
                    Image(systemName: "exclamationmark.circle.fill")
                default:
                    Text(account.profile)
                }
            }
            .foregroundStyle(PaneAccount.tint(cue))
            .lineLimit(1)
        }
    }
}

/// Between agents (the one that ended, the one not yet speaking) a pane has
/// no account of its own to read, only its switch: the label says that
/// alone, so the row never goes blank while a switch runs or after it
/// failed.
struct PaneSwitchLabel: View {
    let status: Restart.Status

    var body: some View {
        let failed = status.phase.needsPerson
        HStack(spacing: 2) {
            Text("→ " + status.account)
            if failed {
                Image(systemName: "exclamationmark.circle.fill")
            } else {
                Image(systemName: status.phase == .waiting ? "clock" : "arrow.triangle.2.circlepath")
                    .symbolEffect(.rotate, options: .repeating, isActive: status.phase != .waiting)
            }
        }
        .foregroundStyle(failed ? InkTone.bad.color : .secondary)
        .padding(.horizontal, .inkTight)
        .lineLimit(1)
    }

    /// A switch the row must still say: under way, or ended other than asked.
    static func shows(_ status: Restart.Status?) -> Restart.Status? {
        status.flatMap { !$0.phase.over || $0.phase.needsPerson ? $0 : nil }
    }
}

extension PaneAccount {
    static func tint(_ cue: Cue) -> Color {
        switch cue {
        case .plain, .switching: .secondary
        case .near: InkTone.warn.color
        case .out, .failed: InkTone.bad.color
        }
    }
}

/// The account's card: this pane's account, its limits, and every other
/// account to continue the conversation on, with a switch's progress and
/// its failure in the same place. It draws what is held at once and
/// brings it up to date in place.
struct PaneAccountCard: View {
    let account: PaneAccount
    let read: VigilAccountFacts.Ask
    let request: (Restart.Intent) async throws -> Restart.Answer
    let openPane: (() -> Void)?
    @ObservedObject private var store = VigilAccountFacts.shared
    /// The last command sent from this card and what came of it.
    @State private var sent: (kind: String, answer: Restart.Answer?)?
    /// The account a "now" waits to be confirmed for: it ends the turn.
    @State private var confirming: String?

    var body: some View {
        // The popover sets the width; what it holds pads itself, once.
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            content(now: clock.date)
        }
        .padding(.inkBlock)
        .task(id: account.key) { store.want(account.key, current: true, ask: read) }
    }

    @ViewBuilder private func content(now: Date) -> some View {
        let reading = store.reading(account.key)
        let lines = account.lines(reading?.facts)
        let cached = store.checking(account.key) || store.trouble(account.key) != nil
        VStack(alignment: .leading, spacing: .inkBlock) {
            if let mine = lines.first(where: { $0.account.name == account.profile }) {
                AccountRow(account: mine.account, current: true, pick: mine.pick, spent: mine.spent,
                           router: account.router, now: now, cached: cached)
            } else {
                switch reading {
                case .failed(let why): Text(why).inkText(.detail)
                case .facts: Text("\(account.router) lists no account \(account.profile)").inkText(.detail)
                case nil: Text("Reading \(account.profile)…").inkText(.detail)
                }
            }
            if let block = account.block {
                Text(block.said).inkText(.caption).foregroundStyle(InkTone.bad.color)
            }
            if let trouble = store.trouble(account.key) {
                Text("Not brought up to date: \(trouble)").inkText(.caption).foregroundStyle(InkTone.warn.color)
            }
            switchState
            if account.menu != nil, account.switching == nil {
                let others = lines.filter { $0.account.name != account.profile }
                if !others.isEmpty {
                    Divider()
                    Text("Continue this conversation on").inkText(.caption)
                    ForEach(others, id: \.account.name) { line in other(line, now: now, cached: cached) }
                }
            } else if account.menu == nil, account.switching == nil {
                Text("No conversation runs here to move.").inkText(.caption)
            }
            answerLine
        }
    }

    /// A switch under way or one that failed.
    @ViewBuilder private var switchState: some View {
        if let switching = account.switching {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                if switching.phase == .waiting {
                    Text("Continues on \(switching.account) when its turn and background work end.").inkText(.detail)
                } else {
                    ProgressView().controlSize(.small)
                    Text(switching.phase == .ending ? "Ending \(account.agentName)…" : "Reopening on \(switching.account)…").inkText(.detail)
                }
            }
            if switching.phase.cancellable {
                HStack {
                    Spacer()
                    if confirming == switching.account {
                        Button("End the turn and move now", role: .destructive) {
                            send(account.selection(switching.account, over: switching.ticket).map { .resumeNow($0) })
                        }
                    } else {
                        Button("Now…") { confirming = switching.account }
                    }
                    Button("Cancel") { send(.cancel(switching.ticket)) }
                }
                .controlSize(.small)
            }
        } else if let failed = account.failed {
            Divider()
            Text(failed.said ?? "The move to \(failed.account) \(failed.phase.words).")
                .inkText(.detail).foregroundStyle(InkTone.bad.color)
            HStack {
                Spacer()
                if let openPane { Button("Open pane", action: openPane) }
                if account.menu != nil {
                    Button("Try again") { send(account.selection(failed.account).map { .resume($0) }) }
                }
            }
            .controlSize(.small)
        }
    }

    /// Another account: the whole row is the press that continues there.
    /// One that cannot take a turn stays readable, its state saying why,
    /// and offers nothing to press.
    private func other(_ line: PaneAccount.Line, now: Date, cached: Bool) -> some View {
        let name = line.account.name
        return AccountChoice(usable: line.usable, choose: {
            send(account.selection(name, login: line.account.account).map { .resume($0) })
        }) {
            AccountRow(account: line.account, current: false, pick: line.pick, spent: line.spent,
                       router: account.router, now: now, cached: cached, compact: true)
            if line.usable {
                HStack(alignment: .firstTextBaseline) {
                    Text(account.busy ? "Continue here after this turn" : "Continue here")
                        .inkText(.caption).foregroundStyle(Color.accentColor)
                    Spacer()
                    if account.busy {
                        if confirming == name {
                            Button("End the turn and continue now", role: .destructive) {
                                send(account.selection(name, login: line.account.account).map { .resumeNow($0) })
                            }
                        } else {
                            Button("Now…") { confirming = name }
                        }
                    }
                }
                .controlSize(.small)
            }
        }
    }

    /// What the pane's Mac answered, when it is something the label does not
    /// already show: a refusal, or the line to run by hand.
    @ViewBuilder private var answerLine: some View {
        if let answer = sent?.answer {
            if let command = answer.manualCommand {
                Text(answer.said).inkText(.caption)
                HStack {
                    Text(command).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                    Spacer()
                    Button("Copy") { VigilPasteboard.copy(command) }.controlSize(.small)
                }
            } else if answer.outcome == .refused {
                Text("Not done: " + answer.said).inkText(.caption).foregroundStyle(InkTone.bad.color)
            }
        } else if sent != nil {
            Text("Asking the pane’s Mac…").inkText(.caption)
        }
    }

    private func send(_ intent: Restart.Intent?) {
        guard let intent else { return }
        let asked = Restart(intent)
        // One press is one request: a second while the first is unanswered
        // would come back refused in its place.
        if let sent, sent.answer == nil, sent.kind == asked.kind { return }
        confirming = nil
        sent = (asked.kind, nil)
        resumeLog.info("resume asked", ["row": account.row, "intent": asked.kind, "account": asked.account ?? ""])
        Task { @MainActor in
            let answer: Restart.Answer
            do { answer = try await request(intent) } catch { answer = .init(.refused, error.localizedDescription) }
            resumeLog.info("resume answered", ["row": account.row, "intent": asked.kind, "outcome": answer.outcome.rawValue, "said": answer.said])
            sent = (asked.kind, answer)
        }
    }
}

/// An account to choose in the card: the whole row lit under the hand and
/// pressed as one, when it can take a turn.
private struct AccountChoice<Content: View>: View {
    let usable: Bool
    let choose: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        let rows = VStack(alignment: .leading, spacing: .inkGap) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.inkGap)
            .background(usable && hovered ? Color.inkRowHover : .clear, in: RoundedRectangle(cornerRadius: .inkGap))
            .contentShape(Rectangle())
        if usable {
            Button(action: choose) { rows }
                .buttonStyle(.plain)
                .inkHover { hovered = $0 }
        } else {
            rows
        }
    }
}

/// Which row's account card is open, for every label at once: one is open
/// at a time, opened by the pointer (it closes when the pointer has left
/// both the label and the card) or by a click, a tap or the row's menu (it
/// stays until dismissed). Held here, not in the sidebar's state, so opening
/// one redraws the labels and not the whole tree.
@MainActor final class PaneAccountCards: ObservableObject {
    static let shared = PaneAccountCards()
    struct Open: Equatable {
        let row: String
        var hover: Bool
    }
    @Published var open: Open?
    private var onLabel = false
    private var inCard = false
    /// The pointer's crossing from the label to the card's edge, over neither.
    private static let crossing: Duration = .milliseconds(250)

    func pointer(onLabel inside: Bool, row: String) {
        onLabel = inside
        if inside {
            if open?.row != row { open = .init(row: row, hover: true) }
        } else {
            closeHover(row)
        }
    }

    func pointer(inCard inside: Bool, row: String) {
        inCard = inside
        if !inside { closeHover(row) }
    }

    private func closeHover(_ row: String) {
        guard open == .init(row: row, hover: true) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: Self.crossing)
            if !onLabel, !inCard, open == .init(row: row, hover: true) { open = nil }
        }
    }
}
