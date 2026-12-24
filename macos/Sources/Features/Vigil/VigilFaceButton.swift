import Ink
import SwiftUI

/// THE face control. One component, one look, everywhere a thing has a
/// name: sidebar workspace, tab and pane rows. The face itself is the
/// button that opens the picker, in a well that lights under the cursor
/// so the hit area is visible before you commit to it. Always present,
/// never gated behind being in some edit mode.
struct VigilFaceButton<Fallback: View>: View {
    let emoji: String?
    var scale: CGFloat = 1
    let onPick: (String?) -> Void
    @ViewBuilder var fallback: () -> Fallback

    @State private var picking = false

    var body: some View {
        Button {
            picking = true
        } label: {
            // The face alone, as wide as a face that cannot be picked
            // (`VigilNameCell.face`): a row's name starts in one place
            // either way. Its well shows under the pointer, which is where
            // it says it can be pressed; at rest a row is its face and its
            // words, with no box around either.
            Group {
                if let emoji, let first = emoji.first {
                    Text(String(first)).ink(.size(.sm))
                } else {
                    fallback()
                }
            }
            .frame(width: VigilNameCell<Fallback>.face * scale, height: 16 * scale)
            .ink(.face)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Pick a face")
        // Beside the face, over the terminal: under it, the picker is far
        // wider than the sidebar's edge leaves room for, and its arrow was
        // squeezed into its own corner.
        .popover(isPresented: $picking, arrowEdge: .trailing) {
            VigilEmojiPickerView(selected: emoji) { picked in
                onPick(picked)
                picking = false
            }
            .vigilOffTree()
        }
    }
}
