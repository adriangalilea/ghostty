import Ink
import SwiftUI
import VigilWire

extension Restart {
    /// Whether the person may also want to interrupt work instead of waiting.
    static func busy(_ state: AgentState?, _ background: PaneGlance.Background?) -> Bool {
        if let background, background.agents + background.shells + background.others > 0 { return true }
        return state == .working || state == .blocked || state == .interrupting
    }
}

/// The menu goes away on press. Its row host presents only a refusal or a
/// draft decision. Progress and the outcome stay on the broker's ticket.
struct RestartNotice {
    let message: String
    let proceed: (label: String, hasDraft: Bool, perform: () -> Void)?
    var title: String {
        guard let proceed else { return "Couldn’t restart" }
        return proceed.hasDraft ? "Unsent draft" : proceed.label + "?"
    }
}

extension View {
    func restartNotice(_ notice: Binding<RestartNotice?>) -> some View {
        alert(notice.wrappedValue?.title ?? "", isPresented: Binding(
            get: { notice.wrappedValue != nil }, set: { if !$0 { notice.wrappedValue = nil } }
        ), presenting: notice.wrappedValue) { item in
            if let proceed = item.proceed {
                Button(proceed.label, role: proceed.hasDraft ? .destructive : nil, action: proceed.perform)
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { item in Text(item.message) }
    }
}

struct PaneRestartMenu: View {
    let selection: Restart.Selection
    let busy: Bool
    @Binding var notice: RestartNotice?
    let request: (Restart.Intent) async throws -> Restart.Answer

    var body: some View {
        Button { send(.resume(selection)) } label: { Label("Restart", systemImage: "arrow.clockwise") }
        if busy {
            Button { send(.resumeNow(selection)) } label: { Label("Restart now", systemImage: "bolt") }
        }
    }

    private func send(_ intent: Restart.Intent) {
        Task { @MainActor in
            do {
                let answer = try await request(intent)
                guard answer.outcome == .refused else { return }
                let message = [answer.said, answer.draft].compactMap { $0 }.joined(separator: "\n\n")
                notice = RestartNotice(message: message, proceed: Restart(intent).confirmingDrop(answer).map { next in
                    (next.confirmationLabel(draft: answer.draft), answer.draft != nil, { send(next) })
                })
            } catch {
                notice = RestartNotice(message: error.localizedDescription, proceed: nil)
            }
        }
    }
}

/// Both placements show and send the same pick. The router ranks a fork
/// for its configured model, which may differ from the source pane's.
struct PaneForkMenu: View {
    let source: ConversationRef
    let mac: String?
    let current: String?
    let read: VigilAccountFacts.Ask
    @Binding var choosing: ForkPicker?
    let launch: @MainActor (Bool, Fork.Choice?) -> Void
    @ObservedObject private var store = VigilAccountFacts.shared

    var body: some View {
        let key = VigilAccountFacts.Key(mac: mac, agent: source.agent)
        let facts = store.reading(key)?.facts
        let route = facts?.route()
        let pick = (route?.pick).flatMap { facts?.account($0) }
        let choice = pick.map { Fork.Choice($0.name, login: $0.account) }
        ForEach([true, false], id: \.self) { beside in
            Button { launch(beside, choice) } label: {
                Label(beside ? "Fork Beside" : "Fork in New Tab", systemImage: beside ? "rectangle.split.2x1" : "plus.rectangle.on.rectangle")
                if let pick {
                    Text(["On " + pick.name, route?.deferral].compactMap { $0 }.joined(separator: " · "))
                }
            }
        }
        if source.agent == "claude" || source.agent == "codex" {
            Button {
                choosing = ForkPicker(key: key, current: current, read: read, launch: launch)
            } label: { Label("Fork As…", systemImage: "arrow.branch") }
            .task(id: key) { store.want(key, current: false, reread: true, ask: read) }
        }
    }
}

struct ForkPicker: View, Identifiable {
    let id = UUID()
    let key: VigilAccountFacts.Key
    let current: String?
    let read: VigilAccountFacts.Ask
    let launch: @MainActor (Bool, Fork.Choice?) -> Void
    @ObservedObject private var store = VigilAccountFacts.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: .inkBlock) {
            HStack {
                Text("Fork As").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: .inkBlock) {
                    switch store.reading(key) {
                    case .facts(let facts):
                        if let note = facts.route()?.deferral { Text(note).inkText(.detail) }
                        ForEach(PaneAccount.lines(facts, model: facts.model, switchingFrom: nil), id: \.account.name) { line in
                            Divider()
                            let account = line.account
                            AccountRow(account: account, current: account.name == current, pick: line.pick,
                                       spent: line.spent, router: ResumeLine.router(key.agent), now: Date(),
                                       cached: store.checking(key) || store.trouble(key) != nil, model: facts.model)
                            HStack {
                                Button("Beside") { fork(account, beside: true) }
                                Button("New Tab") { fork(account, beside: false) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(!line.usable)
                        }
                        if facts.accounts.isEmpty { Text("No accounts on this Mac.") }
                    case .failed(let reason): Text(reason)
                    case nil: ProgressView("Reading accounts…")
                    }
                    if let why = store.trouble(key) { Text(why).inkText(.detail) }
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 420, height: 510)
        #endif
        .onAppear { store.want(key, current: true, ask: read) }
    }

    private func fork(_ account: AgentAccounts.Account, beside: Bool) {
        dismiss()
        launch(beside, Fork.Choice(account.name, login: account.account))
    }
}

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

    var router: String { ResumeLine.router(agent) }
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
        if account.duplicates?.isEmpty == false || nearest(account, now: now) != nil { return .near }
        return .plain
    }

    /// The model the pane runs, as a person names it ("Opus 5.5" for
    /// `claude-opus-5-5`); nil until its agent said.
    var modelName: String? {
        guard let model = menu?.model else { return nil }
        guard model.hasPrefix("claude-") else { return model }
        let parts = model.dropFirst("claude-".count).split(separator: "-")
        guard let family = parts.first else { return model }
        let version = parts.dropFirst().joined(separator: ".")
        return family.prefix(1).uppercased() + family.dropFirst() + (version.isEmpty ? "" : " " + version)
    }

    /// Of the windows that stop a turn of the pane's model, the fullest:
    /// spent, or at `AccountRow.nearPercent` or more. A window of another
    /// model never colours this pane's label.
    private func nearest(_ account: AgentAccounts.Account, now: Date) -> (limit: AgentAccounts.Limit, used: Double)? {
        guard account.usage.error == nil else { return nil }
        return account.limits
            .filter { $0.gates(menu?.model) }
            .compactMap { limit in limit.percent(at: now).map { (limit: limit, used: $0) } }
            .filter { $0.limit.spent || $0.used >= AccountRow.nearPercent }
            .max { $0.used < $1.used }
    }

    /// Why the label wears its colour, in the card under the account: the
    /// one window that decided it, for this pane's model. nil when plain.
    func why(_ accounts: AgentAccounts?, now: Date) -> (said: String, tone: InkTone)? {
        guard block == nil, switching == nil, failed == nil,
              let accounts, let account = accounts.account(profile) else { return nil }
        if account.login.state == .loggedOut { return ("Signed out: no turn can run on it.", .bad) }
        let model = modelName ?? "this pane's model"
        let fullest = nearest(account, now: now)
        let window = fullest.map { limit in
            ": \(AccountRow.name(limit.limit)) at \(Int(limit.used.rounded()))%"
                + (limit.limit.resets.map { ", resets in " + AccountRow.span(from: now, to: $0) } ?? "")
        } ?? ""
        if accounts.route(for: menu?.model)?.spent.contains(profile) == true {
            return ("Spent for \(model)\(window). \(router) passes it over while another account is left.", .bad)
        }
        if fullest != nil { return ("Close to its limit for \(model)\(window).", .warn) }
        return nil
    }

    struct Line {
        let account: AgentAccounts.Account
        /// The router passes it over for the model while another is left.
        let spent: Bool
        /// A bare launch of the pane's model would start on it now.
        let pick: Bool
        let sameLogin: Bool
        var usable: Bool { !sameLogin && !spent && account.login.state != .loggedOut }
    }

    /// Every account as agent-hud's document weighs them for the model the
    /// pane runs: its route's order, then any account the route did not weigh.
    func lines(_ accounts: AgentAccounts?) -> [Line] {
        guard let accounts else { return [] }
        return Self.lines(accounts, model: menu?.model, switchingFrom: profile)
    }

    static func lines(_ accounts: AgentAccounts, model: String?, switchingFrom profile: String?) -> [Line] {
        let route = accounts.route(for: model)
        let ordered = (route?.order ?? []).compactMap { accounts.account($0) }
        let listed = ordered + accounts.accounts.filter { entry in !ordered.contains { $0.name == entry.name } }
        let current = profile.flatMap { accounts.account($0) }
        return listed.map { entry in
            let same = entry.name != profile && current?.sharesLogin(with: entry) == true
            return Line(account: entry, spent: route?.spent.contains(entry.name) ?? false,
                        pick: !same && route?.pick == entry.name, sameLogin: same)
        }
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
    let signIn: (String) -> Void
    @ObservedObject private var store = VigilAccountFacts.shared
    /// The last command sent from this card and what came of it.
    @State private var sent: (request: Restart, answer: Restart.Answer?)?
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
                           router: account.router, now: now, cached: cached,
                           model: account.menu?.model, modelName: account.modelName)
                loginWarning(mine.account)
                // The label's colour, said: which window, for which model.
                if let why = account.why(reading?.facts, now: now) {
                    Text(why.said).inkText(.caption).foregroundStyle(why.tone.color)
                }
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
            if account.switching == nil, let conversation = account.conversation,
               let selection = account.menu?.restart(conversation: conversation, account: account.profile) {
                Button("Restart here", systemImage: "arrow.clockwise") { send(.resume(selection)) }
                    .controlSize(.small)
            }
            switchState(lines)
            if account.menu != nil, account.switching == nil {
                let others = lines.filter { $0.account.name != account.profile }
                if !others.isEmpty {
                    Divider()
                    Text("Other profiles").inkText(.caption)
                    ForEach(others, id: \.account.name) { line in other(line, now: now, cached: cached) }
                }
            } else if account.menu == nil, account.switching == nil {
                Text("No conversation runs here to move.").inkText(.caption)
            }
            answerLine
        }
    }

    /// A switch under way or one that failed.
    @ViewBuilder private func switchState(_ lines: [PaneAccount.Line]) -> some View {
        if let switching = account.switching {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                if switching.phase == .waiting {
                    Text(switching.account == account.profile
                         ? "Restarts after this turn and background work finish."
                         : "Continues on \(switching.account) when its turn and background work end.").inkText(.detail)
                } else {
                    ProgressView().controlSize(.small)
                    Text(switching.phase == .ending ? "Ending \(account.agentName)…" : "Reopening on \(switching.account)…").inkText(.detail)
                }
            }
            if switching.phase.cancellable {
                HStack {
                    Spacer()
                    if confirming == switching.account {
                        Button(switching.account == account.profile ? "Restart now" : "End the turn and move now", role: .destructive) {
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
                if account.menu != nil, !lines.contains(where: { $0.account.name == failed.account && $0.sameLogin }) {
                    Button("Try again") { send(account.selection(failed.account).map { .resume($0) }) }
                }
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder private func loginWarning(_ profile: AgentAccounts.Account) -> some View {
        if let others = profile.duplicates, !others.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: .inkGap) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(InkTone.warn.color)
                Text("Signed into the same account as \(others.formatted()). To use another account here, sign in again.").inkText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                if let line = ResumeLine.signIn(account.agent, profile: profile.name) {
                    Button("Sign In…") {
                        PaneAccountCards.shared.open = nil
                        signIn(line)
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Use another account for \(profile.name) in a new pane")
                }
            }
        }
    }

    /// A sign-in belongs to its profile even when switching to it is unavailable.
    @ViewBuilder private func other(_ line: PaneAccount.Line, now: Date, cached: Bool) -> some View {
        let name = line.account.name
        AccountChoice(usable: line.usable, choose: {
            send(account.selection(name, login: line.account.account).map { .resume($0) })
        }) {
            AccountRow(account: line.account, current: false, pick: line.pick, spent: line.spent,
                       router: account.router, now: now, cached: cached,
                       model: account.menu?.model, modelName: account.modelName, compact: true)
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
        // Keep Sign In outside the row’s Continue button.
        loginWarning(line.account)
    }

    @ViewBuilder private var answerLine: some View {
        if let answer = sent?.answer {
            if let confirmed = sent?.request.confirmingDrop(answer) {
                let action = confirmed.confirmationLabel(draft: answer.draft)
                if let preview = answer.draft {
                    Text(answer.said).inkText(.caption)
                    Text(preview).textSelection(.enabled).lineLimit(5)
                    Button(action, role: .destructive) { send(confirmed) }
                    Button("Cancel") { sent = nil }
                } else {
                    HStack {
                        Text(answer.said).inkText(.caption)
                        Button(action) { send(confirmed) }.controlSize(.small)
                    }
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
        if let sent, sent.answer == nil, sent.request.kind == asked.kind { return }
        confirming = nil
        sent = (asked, nil)
        resumeLog.info("resume asked", ["row": account.row, "intent": asked.kind, "account": asked.account ?? ""])
        Task { @MainActor in
            let answer: Restart.Answer
            do { answer = try await request(intent) } catch { answer = .init(.refused, error.localizedDescription) }
            resumeLog.info("resume answered", ["row": account.row, "intent": asked.kind, "outcome": answer.outcome.rawValue, "said": answer.said])
            sent = (asked, answer)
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
    /// A card that goes is left by the pointer, whatever its own hover last
    /// said: a card dismissed under the pointer never says so, and a stale
    /// "in the card" kept every later card open for good.
    @Published var open: Open? { didSet { if open?.row != oldValue?.row { inCard = nil } } }
    /// The row whose label, and whose card, the pointer is over: by row, so
    /// the leaving of one label told after the arrival on the next is not
    /// taken for leaving the next.
    private var onLabel: String?
    private var inCard: String?
    /// The pointer's crossing from the label to the card's edge, over neither.
    private static let crossing: Duration = .milliseconds(250)
    /// How long the pointer rests on a label before its card opens: a
    /// pointer passing over the sidebar on its way elsewhere opens nothing.
    private static let rest: Duration = .milliseconds(350)

    func pointer(onLabel inside: Bool, row: String) {
        if inside {
            onLabel = row
            guard open?.row != row else { return }
            // One card already open under the hand: the next label takes it
            // at once, as a menu bar's menus do.
            if open?.hover == true { open = .init(row: row, hover: true); return }
            Task { @MainActor in
                try? await Task.sleep(for: Self.rest)
                if onLabel == row, open?.row != row, open?.hover != false { open = .init(row: row, hover: true) }
            }
        } else {
            if onLabel == row { onLabel = nil }
            closeHover(row)
        }
    }

    func pointer(inCard inside: Bool, row: String) {
        if inside { inCard = row } else if inCard == row { inCard = nil }
        if !inside { closeHover(row) }
    }

    private func closeHover(_ row: String) {
        guard open == .init(row: row, hover: true) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: Self.crossing)
            if onLabel != row, inCard != row, open == .init(row: row, hover: true) { open = nil }
        }
    }
}
