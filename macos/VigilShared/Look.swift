import Ink
import SwiftUI
import VigilActivity
import VigilWire

// What vigil draws its own way, said once for the Mac and the iPhone; everything
// else is Ink's as it comes.

extension View {
    /// vigil's look, at the root of every window, panel and hosted view. On the
    /// Mac it stands beside a terminal and is read at a glance: small controls,
    /// set close. A dialog asks for its whole attention and says `.regular`.
    func vigilLook(_ size: ControlSize = .small) -> some View {
        inkTheme {
            #if os(macOS)
                $0.controlSize = size
                $0.density = size == .regular ? .regular : .compact
            #else
                // A terminal is dark, and so is everything beside it.
                $0.appearance = .dark
            #endif
        }
    }

    /// The sidebar's tree at `scale` of its compact size: a workspace's name in
    /// the size's own type, a tab's and a pane's a step under it, what is said
    /// beside a name another.
    func vigilTree(scale: CGFloat) -> some View {
        inkControlMetrics(InkControlMetrics(font: 12 * scale, height: 22 * scale, inset: 6))
    }

    /// What opens from a row of the tree (a card, a popover) and is read at its
    /// own size, not the tree's.
    func vigilOffTree() -> some View { inkControlMetrics(InkControlMetrics(.small)) }

    /// A `DisclosureGroup` as each platform folds: Ink's on a Mac, the system's on
    /// the iPhone.
    @ViewBuilder func vigilFold() -> some View {
        #if os(macOS)
            disclosureGroupStyle(.ink)
        #else
            self
        #endif
    }
}

extension AgentState {
    /// The colour of what an agent is doing (`tint`), vigil's own and not a tone:
    /// an agent at work is not a warning, one that is done and unseen is not a
    /// success, and side by side in a tree each must read apart. An idle one
    /// steps back, so what goes on elsewhere is what is seen.
    var hue: Color { self == .idle ? tint.opacity(0.6) : tint }
}

extension InkBackground {
    /// One colour that is neither light's nor dark's: the terminal's own ground, or
    /// a page's paper, under what stands on it.
    static func ground(_ color: Color) -> InkBackground { .gradient(light: [color], dark: [color]) }
}

extension Color {
    /// What waits on the person, wherever vigil says it.
    static let needsYou = Color.orange
    /// Posts to read.
    static let unreadPosts = Color.blue
    /// Someone looking from elsewhere.
    static let looker = Color.cyan
}

/// Where a row of the tree stands among those keystrokes go through: the one
/// they land in, one that holds it, or neither.
enum TreePlace { case none, chain, leaf }

extension InkStyle {
    /// A name that is chosen or typed in place, and the quieter ones under it.
    static let workspaceName = body.weight(.semibold)
    static let paneName = detail.ink(.strong)

    /// A face that can be picked says so under the pointer; at rest a row is its
    /// face and its words, with no box round either.
    static let face = radius(.xs).hover(.fill(.lit))

    /// What is said beside a name and can be pressed: the pane's account.
    static let besideName = size(.xs).ink(.muted).radius(.capsule).pad(.horizontal, .xs).gap(.xxs).instant()

    /// A choice as wide as what offers it, its rows pressed as one.
    static let choice = pad(.sm).radius(.sm).wide()

    /// How many a folded row holds; chosen while the pointer would unfold it.
    static let foldedCount = caption.weight(.medium).face(.figures).ink(.muted).fill(.raised)
        .radius(.capsule).pad(.horizontal, .xs).pad(.vertical, .xs)
        .selected(.fill(.accent).ink(.white))

    /// The workspace keystrokes land in: its whole block is lit, so where you
    /// are is told by the tree's shape and not by one row.
    static let frontBlock = fill(.clear).radius(.sm).tint(.accentColor).wash(0.06).edge(.line).instant()

    /// A row's surface in the tree. Two languages, never confused: where you are
    /// is a fill in the accent, and the keyboard's cursor a ring. Under both,
    /// the faintest wash of what its agent is doing.
    ///
    /// `lit` is said by the tree and not by the row's own hover: one map of the
    /// rows answers the pointer, a press and a drop alike.
    static func treeRow(lit: Bool, place: TreePlace, state: AgentState?, cursor: Bool) -> InkStyle {
        let own: (Color?, Double) =
            switch place {
            case .leaf: (.accentColor, 0.35)
            case .chain: (.accentColor, 0.12)
            case .none: (state == .idle ? nil : state?.hue, state == .blocked ? 0.1 : 0.06)
            }
        return fill(lit ? .hover : .clear).radius(.xs).tint(own.0).wash(own.1)
            .edge(cursor ? .focus : .clear).instant()
    }

    /// Where a row in the hand would land.
    static let dropTarget = radius(.xs).edge(.focus)

    /// A pane whose thread stands open beside it.
    static let openBeside = radius(.xs).edge(.line).tint(.accentColor)

    /// The letters that jump to a row, dark on the highlighter they are drawn with.
    static func jumpHint(_ highlight: Color) -> InkStyle {
        label.face(.code).weight(.bold).ink(.color(.black)).fill(.color(highlight)).radius(.xs)
            .pad(.horizontal, .xs).pad(.vertical, .xs)
    }

    /// What an agent said or did, on the terminal's own ground. A conversation holds
    /// hundreds of these, so each is a flat light and no layer: a thing it did, the
    /// terminal's text inside it, a message of the person's.
    static let step = pad(.edge).radius(.md).fill(.quiet).wide()
    static let output = code.untrimmed().pad(.horizontal, .edge).pad(.vertical, .sm).radius(.sm).fill(.quiet).wide()
    static let mine = body.untrimmed().pad(.horizontal, .edge).pad(.vertical, .sm).gap(.sm).radius(.lg)

    /// What the person last asked, as the phone's tree recalls it: the message's shape,
    /// quieter and a step smaller.
    static let asked = detail.untrimmed().pad(.horizontal, .sm).pad(.vertical, .xs).radius(.md).fill(.raised)

    /// A Mac's row, at the head of what it holds.
    static let macRow = fill(.quiet).radius(.sm)

    /// A key a software keyboard has none of, over the one that is up; `ctrl` stays
    /// lit until the key it is held for.
    static let terminalKey = button.face(.code).radius(.capsule).selected(.fill(.accent).ink(.white))

    /// A line of a file, and the one a message named.
    static let codeLine = pad(.horizontal, .edge).wide()
    static let namedLine = codeLine.fill(.clear).tint(.accentColor)

    /// What stands in the right bar, by name, as short as the bar's one line.
    static let dockTab = detail.weight(.medium).radius(.xs).pad(.horizontal, .xs).pad(.vertical, .xs).gap(.xs)
        .fill(.quiet).hover(.fill(.hover)).selected(.fill(.chosen).ink(.strong))

    /// What turns a pane to its other side, over the terminal it covers.
    static let overTerminal = button.radius(.capsule)

    /// A workspace's picture, on the dark that letterboxes it whatever the
    /// appearance; the one the keyboard is on wears the ring.
    static let workspacePicture = fill(.color(.black.opacity(0.6))).radius(.md).edge(.hairline)
        .selected(.edge(.focus))

    /// A state said on a picture: filled, so it reads over anything.
    static func onPicture(_ tone: InkTone) -> InkStyle { chip.tone(tone).fill(.accent).ink(.white) }

    /// One face of a grid to pick from.
    static let pickedFace = tool.size(.lg)

    /// A key that jumps here.
    static let keycap = caption.face(.code).weight(.semibold).ink(.color(.needsYou))
        .fill(.clear).tint(.needsYou).edge(.hairline).radius(.xs)
        .pad(.horizontal, .xs).pad(.vertical, .xs)
}
