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
    /// The model the pane runs, as its agent reports it, and as a person
    /// names it: a window of another model is drawn quiet, saying so.
    var model: String? = nil
    var modelName: String? = nil
    var showsIdentity = true
    /// Only the pane's own account shows the time its login was checked.
    var compact = false
    @InkMetrics private var metrics
    @Environment(\.inkLook) private var look

    private var stale: Bool {
        guard let checked = account.login.checkedAt else { return true }
        return cached || now.timeIntervalSince(checked) >= 60
    }

    var body: some View {
        InkStack(.gap(.sm)) {
            InkInline(align: .firstTextBaseline) {
                if showsIdentity { Text(account.name).ink(.label.weight(current ? .semibold : .medium)) }
                if let plan = account.plan { Text(plan).ink(.detail) }
                Spacer(minLength: 0)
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
            if let email = account.email { Text(email).ink(.caption) }
            if !compact {
                Text(account.login.checkedAt.map { "Login checked \(Self.age($0, now: now))\(stale ? " · cached" : "")" }
                    ?? "Login check time unknown").ink(.caption)
            }
            if let detail = account.login.detail { Text(detail).ink(.caption) }
            if account.login.state != .ready, let fix = account.login.fix {
                Text(fix).ink(.caption).textSelection(.enabled)
            }
            if account.usage.error == nil, !account.limits.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: look.theme.points(.sm),
                     verticalSpacing: look.theme.points(.sm)) {
                    ForEach(Array(account.limits.enumerated()), id: \.offset) { _, limit in
                        let used = limit.percent(at: now)
                        let applies = limit.gates(model)
                        GridRow {
                            Text(Self.name(limit)).ink(.caption)
                            ProgressView(value: min(max((used ?? 0) / 100, 0), 1))
                                .progressViewStyle(.ink)
                                .tint(applies ? Self.tone(limit, used: used).color : InkTone.neutral.color)
                                .frame(width: metrics.height * 3)
                                .gridCellAnchor(.leading)
                            Text(used.map { "\(Int($0.rounded()))%" } ?? "–").ink(.caption.face(.figures))
                                .gridColumnAlignment(.trailing)
                            InkStack(.gap(.xs)) {
                                Text((limit.measuredAt ?? account.usage.readAt).map { "Read \(Self.age($0, now: now))" }
                                    ?? "Measurement time unknown")
                                let note = Self.note(limit, used: used, now: now)
                                if !note.isEmpty { Text(note) }
                                if !applies { Text("does not limit \(modelName ?? "this pane's model")") }
                            }
                            .ink(.caption.face(.figures))
                        }
                        .opacity(applies ? 1 : look.theme.dim)
                    }
                }
            }
            ForEach(Self.words(account, now: now), id: \.self) { Text($0).ink(.caption) }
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
        return limit.spent ? .bad : used >= nearPercent ? .warn : .info
    }

    /// Used past this, a window reads close to its end: the label's warning
    /// and the bar's alike. agent-hud says only spent; this is vigil's.
    static let nearPercent = 80.0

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
            let usable = resets.applicable.map { ", \($0) usable now" } ?? ""
            lines.append("\(resets.held) usage reset\(resets.held == 1 ? "" : "s") held\(usable)")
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
