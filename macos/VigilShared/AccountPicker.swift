import Ink
import SwiftUI
import VigilWire

/// One account as its router knows it, drawn from the facts themselves
/// (`AgentAccounts.Account`): its name, its plan, how its login stands, a
/// line per limit (how much is used, when it resets) and, for Codex, what
/// the provider gates and the resets it holds. One drawing for the Mac and
/// the phone.
struct AccountRow: View {
    let account: AgentAccounts.Account
    /// The pane runs on it now.
    let current: Bool
    /// A bare `c` / `cx` of the pane's model would start on it now.
    let pick: Bool
    /// The router passes it over for the model while another is left.
    let spent: Bool
    /// The router's command, for the pick's word ("c’s pick").
    let router: String
    let now: Date
    let cached: Bool
    var showsIdentity = true
    @InkMetrics private var metrics

    private var stale: Bool {
        guard let checked = account.login.checkedAt else { return true }
        return cached || now.timeIntervalSince(checked) >= 60
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .inkGap) {
            HStack(alignment: .firstTextBaseline, spacing: .inkGap) {
                if showsIdentity { Text(account.name).inkText(.label, emphasized: current) }
                if let plan = account.plan { Text(plan).inkText(.detail) }
                Spacer(minLength: .inkGap)
                if account.login.state != .ready {
                    let tone: InkTone = account.login.state == .loggedOut ? .bad : .warn
                    InkStatus(account.login.state.said, tone: stale ? .neutral : tone)
                } else if spent {
                    InkStatus("spent", tone: .bad)
                } else if current && showsIdentity {
                    InkStatus("this pane", tone: .ok)
                } else if pick && !current {
                    InkStatus("\(router)’s pick", tone: .info)
                }
            }
            // Whose login it is, so the name is never taken for the account.
            if let email = account.email { Text(email).inkText(.caption) }
            if let checked = account.login.checkedAt {
                Text("Login checked \(Self.age(checked, now: now))\(stale ? " · cached" : "")").inkText(.caption)
            } else {
                Text("Login check time unknown").inkText(.caption)
            }
            if let detail = account.login.detail { Text(detail).inkText(.caption) }
            if account.login.state != .ready, let fix = account.login.fix {
                Text(fix).inkText(.caption).textSelection(.enabled)
            }
            if account.usage.error == nil, !account.limits.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: .inkGap, verticalSpacing: .inkTight) {
                    ForEach(Array(account.limits.enumerated()), id: \.offset) { _, limit in
                        let used = limit.percent(at: now)
                        GridRow {
                            Text(Self.name(limit)).inkText(.caption)
                            ProgressView(value: min(max((used ?? 0) / 100, 0), 1))
                                .progressViewStyle(.ink)
                                .tint(Self.tone(limit, used: used).color)
                                .frame(width: metrics.height * 3)
                                .gridCellAnchor(.leading)
                            Text(used.map { "\(Int($0.rounded()))%" } ?? "–").inkText(.caption).monospacedDigit()
                                .gridColumnAlignment(.trailing)
                            VStack(alignment: .leading, spacing: 0) {
                                if let measured = limit.measuredAt ?? account.usage.readAt {
                                    Text("Read \(Self.age(measured, now: now))").inkText(.caption)
                                } else {
                                    Text("Measurement time unknown").inkText(.caption)
                                }
                                let note = Self.note(limit, used: used, now: now)
                                if !note.isEmpty { Text(note).inkText(.caption) }
                            }
                            .monospacedDigit()
                        }
                    }
                }
            }
            ForEach(Self.words(account, now: now), id: \.self) { Text($0).inkText(.caption) }
        }
        .accessibilityElement(children: .combine)
    }

    /// A window's name: its label, with the model whose own window it is
    /// when the label does not already say it ("5h" of a model beside the
    /// account's "5h").
    static func name(_ limit: AgentAccounts.Limit) -> String {
        guard let model = limit.model, !limit.label.lowercased().contains(model.lowercased()) else { return limit.label }
        return "\(model) \(limit.label)"
    }

    /// How a limit reads: spent, near its end, or with room. A
    /// window that rolled over since it was measured has no known use.
    static func tone(_ limit: AgentAccounts.Limit, used: Double?) -> InkTone {
        guard let used else { return .neutral }
        return limit.spent ? .bad : used >= 80 ? .warn : .info
    }

    /// Beside a limit's number: when it resets, or that it rolled over
    /// since anyone measured it.
    static func note(_ limit: AgentAccounts.Limit, used: Double?, now: Date) -> String {
        guard used != nil else { return "reset since it was read" }
        return limit.resets.map { "resets in " + span(from: now, to: $0) } ?? ""
    }

    /// What the document says of the account beyond its windows, a line
    /// each: a read that failed, and Codex's standing word, closed gates
    /// and held resets.
    static func words(_ account: AgentAccounts.Account, now: Date) -> [String] {
        var lines: [String] = []
        if let error = account.usage.error {
            let tried = account.usage.triedAt.map { " " + age($0, now: now) } ?? ""
            let last = account.usage.readAt.map { " · last success " + age($0, now: now) } ?? " · no successful reading"
            return ["Usage check\(tried) failed: \(error)\(last)"]
        }
        for word in account.served ?? [] where word.refuses(at: now) {
            let until = word.until.map { " for " + span(from: now, to: $0) } ?? ""
            lines.append("the provider refuses \(word.model ?? "ordinary usage")\(until)")
        }
        for gate in account.gates ?? [] where !gate.open {
            let back = gate.back.flatMap { $0 > now ? ", back in " + span(from: now, to: $0) : nil } ?? ""
            lines.append("\(gate.model) closed\(back)")
        }
        if let resets = account.resets, resets.held > 0 {
            lines.append("\(resets.held) usage reset\(resets.held == 1 ? "" : "s") held, \(resets.applicable) usable now")
        }
        return lines
    }

    static func age(_ date: Date, now: Date) -> String {
        now.timeIntervalSince(date) < 60 ? "just now" : span(from: date, to: now) + " ago"
    }

    /// A span in its two largest units: "5d 4h", "4h 32m", "12m".
    static func span(from now: Date, to then: Date) -> String {
        let minutes = max(0, Int(then.timeIntervalSince(now) / 60))
        let (days, hours, rest) = (minutes / 1440, minutes % 1440 / 60, minutes % 60)
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(rest)m" }
        return "\(rest)m"
    }
}

/// Inspect the account that is running in this pane. A pending Resume as
/// can name another account on the same label. The source stays the running
/// profile in its home Mac's accounts document.
struct PaneAccountUsage: View {
    let key: VigilAccountFacts.Key
    let profile: String
    let model: String?
    let read: VigilAccountFacts.Ask
    @ObservedObject private var store = VigilAccountFacts.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            VStack(alignment: .leading, spacing: .inkGap) {
                let reading = store.reading(key)
                if let facts = reading?.facts, let account = facts.account(profile) {
                    AccountRow(account: account, current: true, pick: false,
                               spent: facts.route(for: model)?.spent.contains(profile) == true,
                               router: key.agent == "codex" ? "cx" : "c", now: clock.date,
                               cached: store.checking(key) || store.trouble(key) != nil, showsIdentity: false)
                } else if reading?.facts != nil {
                    Text("No account reading for \(profile)").inkText(.detail)
                } else if case .failed(let reason) = reading {
                    Text(reason).inkText(.detail)
                } else {
                    Text("Reading \(profile)…").inkText(.detail)
                }
                if reading?.facts != nil, let reason = store.trouble(key) {
                    Text(reason).inkText(.caption)
                }
            }
            .padding(.inkBlock)
        }
        // Opening details rereads the document on the pane's Mac. Only the
        // picker's explicit live check asks the provider to refresh it.
        .task(id: key) { store.want(key, current: false, reread: true, ask: read) }
    }
}

/// The pointer, touch and the row's Account usage menu item open the same
/// popover. Leaving the label dismisses only a presentation opened by hover.
struct PaneAccountPresentation: Equatable {
    let row: String
    var hover = false
}

extension View {
    func paneAccountLabel(row: String, presentation: Binding<PaneAccountPresentation?>) -> some View {
        onHover { inside in
            if inside, presentation.wrappedValue?.row != row {
                presentation.wrappedValue = .init(row: row, hover: true)
            } else if !inside, presentation.wrappedValue == .init(row: row, hover: true) {
                presentation.wrappedValue = nil
            }
        }
        .highPriorityGesture(TapGesture().onEnded { presentation.wrappedValue = .init(row: row) })
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { presentation.wrappedValue = .init(row: row) }
    }

    func paneAccountPopover(row: String, presentation: Binding<PaneAccountPresentation?>,
                            @ViewBuilder details: @escaping () -> some View) -> some View {
        inkPopover(isPresented: Binding(get: {
            #if os(macOS)
            presentation.wrappedValue == .init(row: row)
            #else
            presentation.wrappedValue?.row == row
            #endif
        }, set: { shown in
            if !shown, presentation.wrappedValue?.row == row { presentation.wrappedValue = nil }
        }), attachment: .arrow(), content: details)
    }
}

/// The accounts a pane's conversation can come back on, each a row to
/// press: the choice acts at once when no turn runs, and is kept for the
/// turn's end when one does (`Restart.Intent.resume`). A login observation
/// describes the profile at the time it was checked. Every row is a choice.
struct AccountPicker: View {
    let facts: PaneResumeFacts
    let recheck: () -> Void
    let choose: (AgentAccounts.Account) -> Void
    @ObservedObject private var store = VigilAccountFacts.shared
    @State private var hovered: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            rows(now: clock.date)
        }
    }

    private func rows(now: Date) -> some View {
        let reading = store.reading(facts.accounts)
        let checking = store.checking(facts.accounts)
        return VStack(alignment: .leading, spacing: .inkTight) {
            HStack {
                Text(facts.header(reading, now: now)).inkText(.caption)
                Spacer()
                Button(checking ? "Checking…" : "Recheck", action: recheck)
                    .disabled(checking)
            }
            .padding(.horizontal, .inkBlock).padding(.top, .inkGap)
            if let trouble = store.trouble(facts.accounts) {
                Text("Not brought up to date: \(trouble)").inkText(.caption).foregroundStyle(InkTone.warn.color)
                    .padding(.horizontal, .inkBlock)
            }
            ForEach(facts.lines(reading?.facts), id: \.account.name) { line in
                let name = line.account.name
                Button { choose(line.account) } label: {
                    AccountRow(account: line.account, current: name == facts.account, pick: line.pick, spent: line.spent,
                               router: facts.router, now: now, cached: checking || store.trouble(facts.accounts) != nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, .inkBlock).padding(.vertical, .inkGap)
                        .background(hovered == name ? Color.inkRowHover : .clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .onHover { hovered = $0 ? name : (hovered == name ? nil : hovered) }
                #endif
            }
        }
        .padding(.bottom, .inkGap)
    }
}
