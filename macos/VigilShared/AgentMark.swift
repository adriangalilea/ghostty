import AgentMarks
import Ink
import SwiftUI

/// An agent's own mark, where a pane's row would wear a plain terminal
/// glyph: Claude Code's, Codex's. The drawing is swift-utils' (`AgentMarks`,
/// the one copy every app that names an agent draws), sized to the row's
/// text so it sits in a line as a symbol does, on the Mac's sidebar and the
/// phone alike (both apps compile this folder). Which face a pane wears is
/// VigilWire's one rule (`PaneFace`): the emoji a person gave it, else its
/// agent's mark, else the terminal. The mark says what program it is; its
/// colour says which agent: its member's minted tint (`MemberGlance.tint`),
/// the colour every card and chat draws that agent in, so two Claudes side
/// by side are told apart. With no tint it is drawn as swift-utils draws it.
struct PaneAgentMark: View {
    let agent: String
    /// The em it is drawn in.
    var size: CGFloat
    /// Its member's tint (an Ink tint's name), when its glance carries one.
    var tint: String? = nil

    var body: some View {
        let color = tint.flatMap(InkTint.init)?.color
        if let mark = AgentMark(agent: agent) {
            AgentMarkView(mark, height: size, tint: color)
        } else {
            // An agent vigil knows before swift-utils draws its brand: its
            // monogram, so the row says which agent from the first moment
            // and gains the brand mark when AgentMarks carries it.
            Text(verbatim: Self.monogram(agent))
                .font(.system(size: size * 0.85, weight: .bold, design: .rounded))
                .ink(.ink(color.map(InkPen.color) ?? .muted))
                .frame(minWidth: size, minHeight: size)
                .accessibilityLabel(Text(verbatim: agent))
        }
    }

    /// The letters an agent is known by while it has no drawn mark.
    private static let monograms = ["pi": "π"]
    static func monogram(_ agent: String) -> String {
        monograms[agent] ?? String(agent.prefix(1)).uppercased()
    }

    /// Every agent wears a face: its drawn mark, else its monogram.
    static func knows(_ agent: String) -> Bool { !agent.isEmpty }
}
