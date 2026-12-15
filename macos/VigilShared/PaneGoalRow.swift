import SwiftUI
import VigilWire

/// A Codex thread's goal, in the pane's own detail (the phone's pane card;
/// on the Mac, the row's menu), never as a row of the tree. The provider
/// reports elapsed time and token use when the goal changes.
struct PaneGoalRow: View {
    let goal: CodexGoal

    var status: String {
        switch goal.status {
        case .active: "Active"
        case .paused: "Paused"
        case .blocked: "Blocked"
        case .usageLimited: "Usage limit reached"
        case .budgetLimited: "Token budget reached"
        case .complete: "Complete"
        }
    }

    var usage: String {
        let tokens = goal.tokensUsed.formatted()
        let spent = goal.tokenBudget.map { "\(tokens) of \($0.formatted()) tokens" } ?? "\(tokens) tokens"
        let time = Duration.seconds(goal.timeUsedSeconds).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        return "\(spent) · \(time)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Goal · \(status)", systemImage: "target")
            Text(verbatim: goal.objective).lineLimit(2)
            Text(verbatim: usage).foregroundStyle(.secondary)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
        .help(goal.objective)
    }
}
