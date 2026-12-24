import AppKit
import Ink
import SwiftUI

/// Per-window controls in the titlebar: the session's face chip (the door
/// to the identity editor), the pin-on-top, and the tab's dock toggle.
/// Native titlebar accessory, composes with tabs and titlebar theming.
final class VigilTitlebarAccessory: NSTitlebarAccessoryViewController {}

struct VigilWindowMark: View {
    /// The session label; shown only on hover (help), never inline.
    let label: String?
    /// The session's emoji face, shown inline (colour carries itself; no
    /// class semantics). nil session emoji shows a faint placeholder.
    let emoji: String?
    /// The window is kept on top of other windows.
    let keptOnTop: Bool
    /// Whether this tab's dock (the right bar) is open.
    let dockOpen: Bool
    /// Opens the identity editor; nil for session-less windows (safety-net
    /// strays have no identity to edit) which then show no chip at all.
    var onEditIdentity: (() -> Void)?
    var onToggleKeptOnTop: () -> Void
    /// Toggles the tab's dock; nil for session-less windows.
    var onToggleDock: (() -> Void)?

    var body: some View {
        content
            // Match the titlebar height and centre, so the buttons line up
            // with the native traffic lights instead of floating above them.
            .frame(height: 28)
            .vigilLook()
    }

    private var content: some View {
        InkInline(.gap(.xs)) {
            if let onEditIdentity {
                Button(action: onEditIdentity) {
                    if let emoji, !emoji.isEmpty { Text(emoji) } else { Image(systemName: "face.smiling") }
                }
                .buttonStyle(.tool)
                .accessibilityLabel("Workspace identity")
                .inkTip(identityHelp)
            }

            // Floating (on top): a window hovering over another.
            Button("Keep on top", systemImage: keptOnTop ? "macwindow.on.rectangle" : "macwindow", action: onToggleKeptOnTop)
                .buttonStyle(.ink(.tool, on: keptOnTop))
                .inkTip(keptOnTop ? "Kept on top of other windows. Click to stop."
                                  : "Keep this window on top of other windows.")

            if let onToggleDock {
                // The tab's dock: a collapsible stack of tool panes
                // (lazygit, dev server) on the right. Collapse never
                // kills; the tenants' daemons keep running.
                Button("Dock", systemImage: "sidebar.right", action: onToggleDock)
                    .buttonStyle(.ink(.tool, on: dockOpen))
                    .inkTip(dockOpen
                        ? "Collapse this tab's dock (its panes keep running)."
                        : "Open this tab's dock: side panes like lazygit or a dev server.")
            }
        }
        .padding(.trailing, 8)
    }

    private var identityHelp: String {
        let name = label.map { "“\($0)”. " } ?? ""
        return "\(name)Edit this workspace's emoji and name."
    }
}
