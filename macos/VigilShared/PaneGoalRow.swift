import Ink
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
        InkStack(.gap(.xs)) {
            Label("Goal · \(status)", systemImage: "target").ink(.label)
            Text(verbatim: goal.objective).ink(.detail.ink(.strong)).lineLimit(2)
            Text(verbatim: usage).ink(.caption.face(.figures))
        }
        .accessibilityElement(children: .combine)
        .help(goal.objective)
    }
}
