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
        if let mark = AgentMark(agent: agent) {
            AgentMarkView(mark, height: size, tint: tint.flatMap(InkTint.init)?.color)
        }
    }

    /// Whether `agent` has a mark here (a row falls back to its glyph when not).
    static func knows(_ agent: String) -> Bool { AgentMark(agent: agent) != nil }
}
