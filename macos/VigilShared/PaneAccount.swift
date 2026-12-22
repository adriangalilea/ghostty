import Ink
import SwiftUI
import VigilWire

/// The one question a restart asks, and only when something would be lost by
/// it: the broker's answer to a press, naming what.
struct RestartQuestion {
    let choice: Restart.Selection
    let answer: Restart.Answer
    /// The account the agent runs on: another one is a move, said as such.
    let current: String?

    /// nil unless the answer to `intent` asks.
    init?(_ intent: Restart.Intent, answer: Restart.Answer, current: String?) {
        guard answer.outcome == .asks else { return nil }
        switch intent {
        case .press(let choice), .resume(let choice), .resumeNow(let choice): self.choice = choice
        case .cancel: return nil
        }
        self.answer = answer
        self.current = current
    }

    var title: String {
        choice.account.isEmpty || choice.account == current ? "Restart now?" : "Restart on \(choice.account) now?"
    }
    var work: [Restart.Work] { answer.work ?? [] }
    var message: String {
        ([answer.said, work.map { "• " + $0.words }.joined(separator: "\n"), answer.draft]
            .compactMap { $0 }).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    var now: Restart.Intent { .resumeNow(choice.dropping(answer)) }
    /// Once what runs has ended; nil when only a draft would be lost.
    var later: Restart.Intent? { work.isEmpty ? nil : .resume(choice.dropping(answer)) }
    static let nowLabel = "Restart now"
    static let laterLabel = "When it’s done"
}

/// What a row's menu leaves behind: the menu goes away on press, so its row
/// presents the question, or why nothing was done. Progress and the outcome
/// are the broker's, on the row's account label.
struct RestartNotice {
    enum Kind {
        case failed(String)
        case question(RestartQuestion, send: (Restart.Intent) -> Void)
    }
    let kind: Kind
    var title: String {
        switch kind {
        case .failed: "Not restarted"
        case .question(let question, _): question.title
        }
    }
    var message: String {
        switch kind {
        case .failed(let why): why
        case .question(let question, _): question.message
        }
    }
}

extension View {
    func restartNotice(_ notice: Binding<RestartNotice?>) -> some View {
        alert(notice.wrappedValue?.title ?? "", isPresented: Binding(
            get: { notice.wrappedValue != nil }, set: { if !$0 { notice.wrappedValue = nil } }
        ), presenting: notice.wrappedValue) { item in
            switch item.kind {
            case .question(let question, let send):
                Button(RestartQuestion.nowLabel, role: .destructive) { send(question.now) }
                if let later = question.later { Button(RestartQuestion.laterLabel) { send(later) } }
                Button("Cancel", role: .cancel) {}
            case .failed:
                Button("OK", role: .cancel) {}
            }
        } message: { item in Text(item.message) }
    }
}

/// A row menu's restart: one press, or, while one is kept, what it waits
/// for with its two ways out.
struct PaneRestartMenu: View {
    let selection: Restart.Selection
    let status: Restart.Status?
    @Binding var notice: RestartNotice?
    let request: (Restart.Intent) async throws -> Restart.Answer

    var body: some View {
        if let status, status.phase == .waiting {
            Text(status.waitingWords(current: selection.account))
            Button { send(.resumeNow(kept(status))) } label: { Label(RestartQuestion.nowLabel, systemImage: "bolt") }
            Button { send(.cancel(status.ticket)) } label: { Label("Cancel Restart", systemImage: "xmark") }
        } else {
            Button { send(.press(selection)) } label: { Label("Restart", systemImage: "arrow.clockwise") }
        }
    }

    private func kept(_ status: Restart.Status) -> Restart.Selection {
        var choice = selection
        choice.account = status.account
        return choice
    }

    private func send(_ intent: Restart.Intent) {
        Task { @MainActor in
            do {
                let answer = try await request(intent)
                if let question = RestartQuestion(intent, answer: answer, current: selection.account) {
                    notice = RestartNotice(kind: .question(question, send: send))
                } else if answer.outcome == .refused {
                    notice = RestartNotice(kind: .failed(answer.said))
                }
            } catch { notice = RestartNotice(kind: .failed(error.localizedDescription)) }
        }
    }
}

extension Restart.Status {
    /// "Restarts after its turn", "Continues on work after its turn".
    func waitingWords(current: String?) -> String {
        (account == current || account.isEmpty ? "Restarts" : "Continues on \(account)") + " after " + Restart.Work.short(work ?? [])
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
        /// `waits`: what a kept one waits for, in words; nil once it runs.
        case switching(to: String, waits: String?)
        case failed
    }

    func cue(_ accounts: AgentAccounts?, now: Date) -> Cue {
        if failed != nil { return .failed }
        if let switching {
            return .switching(to: switching.account, waits: switching.phase == .waiting ? switching.waitingWords(current: profile) : nil)
        }
        if block != nil { return .out }
        guard let accounts, let account = accounts.account(profile) else { return .plain }
        if account.login.state == .loggedOut || accounts.route(for: menu?.model)?.spent.contains(profile) == true { return .out }
        if account.duplicates?.isEmpty == false || nearest(account, now: now) != nil { return .near }
        return .plain
    }

    /// The selected model, as a person names it ("Opus 5.5" for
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

    /// The conversation reopened on `account`.
    func selection(_ account: String, login: String? = nil) -> Restart.Selection? {
        guard let menu, let conversation else { return nil }
        return Restart.Selection(instance: menu.instance, revision: menu.revision, conversation: conversation,
                                 account: account, login: login)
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
                case .switching(_, let waits?):
                    Image(systemName: "clock")
                    Text(waits)
                case .switching(let to, nil):
                    Text(to != account.profile ? account.profile + " → " + to : "Restarting")
                    Image(systemName: "arrow.triangle.2.circlepath").symbolEffect(.rotate, options: .repeating)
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
    @State private var sending = false
    @State private var question: RestartQuestion?
    @State private var receipt: Restart.Answer?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            content(now: clock.date).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.inkBlock)
        .task(id: account.key) { store.want(account.key, current: true, ask: read) }
        // Another run of the agent: what was asked of the one before is over.
        .onChange(of: account.menu?.instance) { question = nil; receipt = nil }
    }

    /// A press was taken and its switch is not on the pane yet.
    private var awaited: Bool {
        guard let ticket = receipt?.scheduleID else { return false }
        return ticket != account.resume?.ticket
    }

    @ViewBuilder private func content(now: Date) -> some View {
        let reading = store.reading(account.key)
        let lines = account.lines(reading?.facts)
        let cached = store.checking(account.key) || store.trouble(account.key) != nil
        VStack(alignment: .leading, spacing: .inkBlock) {
            if sending || awaited {
                working("Restarting…")
            } else if let question {
                ask(question)
            } else if let status = account.switching, status.phase != .waiting {
                working(status.phase == .ending ? "Ending \(account.agentName)…"
                        : status.account == account.profile ? "Reopening…" : "Reopening on \(status.account)…")
            } else {
                if let status = account.switching { waiting(status) }
                if let failed = account.failed {
                    Text(failed.said ?? "The move to \(failed.account) \(failed.phase.words).")
                        .inkText(.detail).foregroundStyle(InkTone.bad.color)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if let again = account.selection(failed.account) { Button("Try again") { send(.press(again)) } }
                        if let openPane { Button("Open pane", action: openPane) }
                    }
                }
                if let receipt, receipt.outcome == .refused || receipt.outcome == .relayUpdated {
                    Text(receipt.said).inkText(.caption)
                        .foregroundStyle(receipt.outcome == .refused ? InkTone.bad.color : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let mine = lines.first(where: { $0.account.name == account.profile }) {
                    AccountRow(account: mine.account, current: true, pick: mine.pick, spent: mine.spent,
                               router: account.router, now: now, cached: cached,
                               model: account.menu?.model, modelName: account.modelName)
                    loginWarning(mine.account)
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
                if let model = account.menu?.reroutedTo {
                    Text("Codex rerouted this turn to \(model).")
                        .inkText(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let block = account.block {
                    Text(block.said).inkText(.caption).foregroundStyle(InkTone.bad.color)
                }
                if let trouble = store.trouble(account.key) {
                    Text("Not brought up to date: \(trouble)").inkText(.caption).foregroundStyle(InkTone.warn.color)
                }
                if account.menu != nil {
                    if account.switching == nil, let same = account.selection(account.profile) {
                        Button("Restart") { send(.press(same)) }
                            .help("Ends \(account.agentName) and reopens this conversation here.")
                    }
                    let others = lines.filter { $0.account.name != account.profile }
                    if !others.isEmpty {
                        Divider()
                        Text("Continue this conversation on").inkText(.caption)
                    }
                    ForEach(others, id: \.account.name) { line in
                        AccountChoice(usable: line.usable, choose: {
                            if let choice = account.selection(line.account.name, login: line.account.account) { send(.press(choice)) }
                        }) {
                            AccountRow(account: line.account, current: false, pick: line.pick, spent: line.spent,
                                       router: account.router, now: now, cached: cached,
                                       model: account.menu?.model, modelName: account.modelName, compact: true)
                        }
                        loginWarning(line.account)
                    }
                } else {
                    Text("No conversation runs here to move.").inkText(.caption)
                }
            }
        }
        .controlSize(.small)
    }

    private func working(_ words: String) -> some View {
        HStack(spacing: .inkGap) {
            ProgressView()
            Text(words).inkText(.detail)
        }
    }

    /// The card is the question until it is answered.
    @ViewBuilder private func ask(_ question: RestartQuestion) -> some View {
        Text(question.title).inkText(.label, emphasized: true)
        Text(question.answer.said).inkText(.detail).fixedSize(horizontal: false, vertical: true)
        tasks(question.work)
        if let draft = question.answer.draft {
            Text(verbatim: draft).font(.system(.caption, design: .monospaced))
                .lineLimit(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button(RestartQuestion.nowLabel, role: .destructive) { send(question.now) }
            if let later = question.later { Button(RestartQuestion.laterLabel) { send(later) } }
            Button("Cancel", role: .cancel) { self.question = nil }
        }
    }

    /// A kept restart: what it waits for by name, and its two ways out.
    @ViewBuilder private func waiting(_ status: Restart.Status) -> some View {
        Text(status.waitingWords(current: account.profile)).inkText(.label, emphasized: true)
        tasks(status.work ?? [])
        HStack {
            if let now = account.selection(status.account) { Button(RestartQuestion.nowLabel) { send(.resumeNow(now)) } }
            Button("Cancel") { send(.cancel(status.ticket)) }
        }
        Divider()
    }

    @ViewBuilder private func tasks(_ work: [Restart.Work]) -> some View {
        if !work.isEmpty {
            VStack(alignment: .leading, spacing: .inkTight) {
                ForEach(Array(work.enumerated()), id: \.offset) { _, item in
                    Text("• " + item.words).inkText(.caption).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func send(_ intent: Restart.Intent) {
        guard !sending else { return }
        sending = true
        question = nil
        receipt = nil
        Task { @MainActor in
            defer { sending = false }
            do {
                let answer = try await request(intent)
                question = RestartQuestion(intent, answer: answer, current: account.profile)
                if question == nil { receipt = answer }
            } catch { receipt = .init(.refused, error.localizedDescription) }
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
            // The hover shape reaches past the text, which lines up with the rest of the card.
            .padding(.horizontal, -.inkGap)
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
