import AttentionViews
import Attentions
import Ink
import SwiftUI
import VigilWire

/// What a pane's Resume items and their notice are drawn from: its broker's
/// word (its glance: the menu's revision, a resume kept for the agent's
/// quit, what became of a restart, an account that cannot run a turn) and
/// the accounts its Mac's router reads (`VigilAccountFacts`). Both apps
/// build it from their own rows.
struct PaneResumeFacts {
    let menu: PaneGlance.ResumeMenu
    /// `claude`, `codex`.
    let agent: String
    let conversation: String
    /// The account the agent runs on now.
    let account: String?
    let block: AccountBlock?
    /// Where its Mac's accounts are read.
    let accounts: VigilAccountFacts.Key

    /// The router the person knows the accounts by.
    var router: String { agent == "codex" ? "cx" : "c" }
    var agentName: String { Restart.agentName(agent) }

    /// The heading over the one-press switch: why no turn can run.
    func blockTitle(_ block: AccountBlock) -> String {
        let who = account.map { " on " + $0 } ?? ""
        return switch block.kind {
        case .limit: "\(agentName) cannot take a turn\(who): \(block.said)"
        case .login: "\(agentName) is signed out\(who): \(block.said)"
        }
    }

    /// The first line of the accounts panel: whose facts these are, for
    /// which model, and what a launch of it would do when that is not
    /// simply "start on the pick"; or why there are none.
    func header(_ reading: VigilAccountFacts.Reading?, now: Date) -> String {
        switch reading {
        case nil: return "Reading \(router) accounts on the pane’s Mac…"
        case .failed(let why): return "No account facts: \(why)"
        case .facts(let accounts):
            let model = (menu.model ?? accounts.model).map { " for " + $0 } ?? ""
            guard let route = accounts.route(for: menu.model), route.verdict != .launch else { return "\(router) accounts\(model)" }
            let back = route.back.flatMap { $0 > now ? ", back in " + AccountRow.span(from: now, to: $0) : nil } ?? ""
            return "\(router) accounts\(model): \(route.verdict.said)\(back)"
        }
    }

    struct Line {
        let account: AgentAccounts.Account
        /// The router passes it over for the model while another is left.
        let spent: Bool
        /// A bare launch of the pane's model would start on it now.
        let pick: Bool
    }

    /// An account a line, as agent-hud's document lists and weighs them
    /// for the model the pane runs: its route's order, then any account
    /// the route did not weigh. Nothing here lists or ranks one.
    func lines(_ accounts: AgentAccounts?) -> [Line] {
        guard let accounts else { return [] }
        let route = accounts.route(for: menu.model)
        let ordered = (route?.order ?? []).compactMap { accounts.account($0) }
        let listed = ordered + accounts.accounts.filter { entry in !ordered.contains { $0.name == entry.name } }
        return listed.map { Line(account: $0, spent: route?.spent.contains($0.name) ?? false, pick: route?.pick == $0.name) }
    }
}

/// The pane's facts a notice follows after the menu closed: it resolves
/// from them, not from the answer alone.
private extension String {
    /// A phase's words (`Restart.Phase.words`) opening a sentence.
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

struct PaneResumeLive {
    var menu: PaneGlance.ResumeMenu?
    /// The pane's switch as its broker publishes it (`Restart.Status`).
    var resume: Restart.Status?

    init(_ glance: PaneGlance) {
        self.init(menu: glance.resumeMenu, resume: glance.resume)
    }
    init(menu: PaneGlance.ResumeMenu?, resume: Restart.Status?) {
        self.menu = menu
        self.resume = resume
    }
}

/// One command and what became of it, for one row, reached from either
/// platform's menu.
struct PaneResumeReceipt {
    let id = UUID()
    let row: String
    let title: String
    /// `Restart.kind` of what was sent; nil for a question not yet answered.
    var intent: String?
    let sentAt = Date()
    var answer: Restart.Answer?
    var confirm: (() -> Void)?
    /// The accounts to choose from, while the panel shows them, and what a
    /// choice does.
    var picking: PaneResumeFacts?
    var recheck: (() -> Void)?
    var choose: ((AgentAccounts.Account) -> Void)?
    /// Resume now of the switch this sent, named by its ticket.
    var offerImmediate: ((UUID) -> Void)?
    var cancel: ((UUID) -> Void)?
    /// The last state the row published of each switch since this was
    /// pressed, by ticket: the answer that names this notice's own can
    /// arrive after its states, and the row drops a switch's state at the
    /// agent's next prompt.
    var heard: [UUID: Restart.Status] = [:]

    mutating func see(_ status: Restart.Status?) {
        guard let status, heard[status.ticket] != status else { return }
        heard[status.ticket] = status
    }

    /// What the notice says now: the answer, followed by what the pane's
    /// broker says since (a resume still waiting, done, not done). It
    /// offers an act (`waiting`) only on a switch the row says waits now.
    func notice(_ live: PaneResumeLive?) -> (detail: String, tone: Attention.Tone, waiting: UUID?) {
        guard let answer else { return ("Asking the pane’s Mac…", .neutral, nil) }
        switch answer.outcome {
        // The switch this notice sent, as its broker publishes it (one state
        // for the panel, the phone and `vigil pane resume`), followed by its
        // ticket to its end. Every armed or restarting answer carries one.
        case .armed, .restarting:
            guard let sent = answer.scheduleID else {
                resumeLog.error("switch answered without its ticket", ["row": row, "outcome": answer.outcome.rawValue])
                return ("The pane’s Mac answered without naming the switch, so it cannot be followed: " + answer.said, .warn, nil)
            }
            let now = live?.resume.flatMap { $0.ticket == sent ? $0 : nil }
            let last = heard[sent]
            // The row names it now; else how it ended, as last heard.
            guard let status = now ?? last.flatMap({ $0.phase.over ? $0 : nil }) else {
                // Heard of, not ended, and the row names another or none.
                if last != nil {
                    return (live?.resume != nil ? "Another switch replaced it." : "The row no longer names this switch, and its end was not seen here.", .neutral, nil)
                }
                // The row has not named it yet (it may still name an earlier one).
                return (answer.said, .neutral, nil)
            }
            let said = status.said.map { ". " + $0 } ?? ""
            switch status.phase {
            case .waiting: return (answer.said, .neutral, status.ticket)
            case .ending, .reopening: return (status.phase.words.capitalizedFirst + " as " + status.account + said, .neutral, nil)
            case .reopened: return ("Restarted" + said, .neutral, nil)
            case .cancelled: return ("Cancelled: nothing was stopped.", .neutral, nil)
            case .reopenedOnAnotherLogin, .reopenedLoginUnread, .endUnknown, .notReopened:
                return (status.phase.words.capitalizedFirst + said, .warn, nil)
            }
        // Refused for a switch kept earlier, which still waits: that one
        // is offered to cancel here.
        case .refused:
            let kept = answer.scheduleID.flatMap { live?.menu?.scheduled == $0 ? $0 : nil }
            return ("Not done: " + answer.said, .warn, kept)
        case .relayUpdated, .cancelled: return (answer.said, .neutral, nil)
        }
    }

    @MainActor
    func actions(_ live: PaneResumeLive?, dismiss: @escaping () -> Void) -> [NoticeAct] {
        if let command = answer?.manualCommand {
            return [NoticeAct("Copy resume command") {
                VigilPasteboard.copy(command)
                dismiss()
            }]
        }
        if let ticket = notice(live).waiting {
            var acts: [NoticeAct] = []
            // Resume now is of what this notice sent; a refused choice
            // offers only the cancel of the one kept before it.
            if let offerImmediate, answer?.outcome == .armed { acts.append(NoticeAct("Resume now…") { offerImmediate(ticket) }) }
            if let cancel { acts.append(NoticeAct("Cancel resume") { cancel(ticket) }) }
            return acts
        }
        return []
    }
}

struct PaneResumeItems: View {
    let facts: PaneResumeFacts
    let title: String
    let row: String
    @Binding var receipt: PaneResumeReceipt?
    /// The pane's Mac asked for its accounts document, as kept or current.
    let accounts: VigilAccountFacts.Ask
    let request: (Restart.Intent) async throws -> Restart.Answer

    private var menu: PaneGlance.ResumeMenu { facts.menu }

    var body: some View {
        // Its account cannot run a turn: said over the items that mend it.
        if let block = facts.block { Text(blockTitle(block)) }
        if let ticket = menu.scheduled {
            Button { send(.cancel(ticket)) } label: {
                Label("Cancel resume as " + (menu.destination ?? "selected account"), systemImage: "xmark.circle")
            }
        }
        Button { if let account = facts.account { resume(as: account) } } label: {
            Label("Resume" + (facts.account.map { " as " + $0 } ?? ""), systemImage: "arrow.clockwise")
        }
        .disabled(facts.account == nil)
        // The accounts with their facts, in a panel on the row: a menu can
        // draw neither a bar nor numbers that change while it is open.
        Button { pick() } label: { Label("Resume as…", systemImage: "person.2") }
        if let destination = menu.destination ?? facts.account {
            Button { confirmResume(selection(destination)) } label: { Label("Resume now…", systemImage: "bolt") }
        }
    }

    private func blockTitle(_ block: AccountBlock) -> String { facts.blockTitle(block) }

    /// The row's panel opens on the accounts as last read (`AccountPicker`)
    /// and asks for them brought up to date: a press there is the resume.
    private func pick() {
        resumeLog.info("accounts shown", ["row": row, "model": menu.model ?? ""])
        let recheck = { VigilAccountFacts.shared.want(facts.accounts, current: true, ask: accounts) }
        recheck()
        receipt = PaneResumeReceipt(row: row, title: "Resume as", picking: facts,
                                    recheck: recheck,
                                    choose: { send(.resume(selection($0.name, login: $0.account))) })
    }

    /// `login`: the provider's id of the login the pressed row showed, so
    /// the pane's Mac refuses a profile that holds another by then.
    private func selection(_ account: String, login: String? = nil) -> Restart.Selection {
        Restart.Selection(instance: menu.instance, revision: menu.revision, conversation: facts.conversation, account: account, login: login,
                          over: menu.scheduled)
    }

    private func confirmResume(_ choice: Restart.Selection) {
        receipt = PaneResumeReceipt(row: row, title: "Resume now as " + choice.account + "?",
                                    confirm: { send(.resumeNow(choice)) })
    }

    private func resume(as account: String) { send(.resume(selection(account))) }


    private func send(_ intent: Restart.Intent) {
        let asked = Restart(intent)
        // One press is one request: a menu that fires its action twice
        // sends the second into the first's answer (refused: "already
        // scheduled"), which the notice would show instead of the first.
        if let pending = receipt, pending.row == row, pending.answer == nil, pending.intent == asked.kind {
            resumeLog.warn("resume pressed again while asking", ["row": row, "intent": asked.kind])
            return
        }
        let title = switch intent {
        case .resume(let choice): "Resume as " + choice.account
        case .resumeNow(let choice): "Resume now as " + choice.account
        case .cancel: "Cancel resume"
        case .relay: self.title
        }
        var pending = PaneResumeReceipt(row: row, title: title, intent: asked.kind)
        // Resume now from a notice is of its own switch: the broker refuses
        // it once another, or none, waits in its place.
        if case .resume(let choice) = intent {
            pending.offerImmediate = { ticket in
                var now = choice
                now.over = ticket
                confirmResume(now)
            }
        }
        switch intent {
        case .resume, .resumeNow: pending.cancel = { ticket in send(.cancel(ticket)) }
        case .cancel, .relay: break
        }
        let pendingID = pending.id
        receipt = pending
        resumeLog.info("resume asked", ["row": row, "intent": asked.kind, "account": asked.account ?? ""])
        Task { @MainActor in
            let answer: Restart.Answer
            do { answer = try await request(intent) }
            catch { answer = .init(.refused, error.localizedDescription) }
            resumeLog.info("resume answered", ["row": row, "intent": asked.kind, "outcome": answer.outcome.rawValue,
                                               "said": answer.said, "current": receipt?.id == pendingID])
            if receipt?.id == pendingID { receipt?.answer = answer }
        }
    }
}

extension View {
    /// The notice of a row's resume: the confirmation of Resume now, then
    /// what became of what was sent, followed live from the row (`live`)
    /// until it is done, refused or cancelled.
    func paneResumeFeedback(row: String, receipt: Binding<PaneResumeReceipt?>, live: PaneResumeLive?) -> some View {
        // The accounts are rows, a gap in from the panel's edge; the question
        // and the notice are cards, each the panel's whole body.
        let rows = receipt.wrappedValue.flatMap { $0.row == row ? $0.picking : nil } != nil
        return inkPopover(isPresented: Binding(get: { receipt.wrappedValue?.row == row }, set: { shown in
            if !shown, receipt.wrappedValue?.row == row { receipt.wrappedValue = nil }
        }), attachment: rows ? .flush : .arrow()) {
            if let result = receipt.wrappedValue {
                if let facts = result.picking, let recheck = result.recheck, let choose = result.choose {
                    AccountPicker(facts: facts, recheck: recheck, choose: choose)
                } else if let confirm = result.confirm {
                    // A question: its card, Cancel the way out.
                    Attention.PromptCard(
                        Attention.Prompt(
                            id: result.id.uuidString, result.title,
                            consequence: "This ends the current turn and stops any running tool or background task.", tone: .warn,
                            answers: [
                                Attention.Action("Cancel", id: "cancel", role: .cancel),
                                Attention.Action("Resume now", id: "resume", role: .destructive),
                            ])
                    ) { answer in
                        if answer == "resume" { confirm() } else { receipt.wrappedValue = nil }
                    }
                } else {
                    let notice = result.notice(live)
                    let acts = result.actions(live) { receipt.wrappedValue = nil }
                    Attention.Card(
                        Attention.Notice(result.title, detail: notice.detail, tone: notice.tone, unread: false, actions: acts.map(\.action)),
                        acts: acts)
                }
            }
        }
        // What the row says of a switch is kept on the notice from its
        // press on, whether the row or the answer arrives first.
        .onChange(of: live?.resume, initial: true) { _, status in
            if receipt.wrappedValue?.row == row { receipt.wrappedValue?.see(status) }
        }
        .onChange(of: receipt.wrappedValue?.id) { _, _ in
            if receipt.wrappedValue?.row == row { receipt.wrappedValue?.see(live?.resume) }
        }
    }
}
