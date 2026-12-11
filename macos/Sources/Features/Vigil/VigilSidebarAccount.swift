import AppKit
import SwiftUI

/// A pane's commands stay SwiftUI menu items. AppKit hosts the account drawing
/// in the first item of this menu, and in a non-keying panel for a hover.
extension View {
    @ViewBuilder func sidebarAccountMenu<Details: View, Items: View>(
        row: String, profile: String?, presentation: PaneAccountPresentation?,
        @ViewBuilder details: @escaping () -> Details, @ViewBuilder items: @escaping () -> Items
    ) -> some View {
        if let profile {
            modifier(SidebarAccountMenu(row: row, profile: profile, hovering: presentation == .init(row: row, hover: true),
                                        details: details, items: items))
        } else {
            contextMenu(menuItems: items)
        }
    }
}

private struct SidebarAccountMenu<Details: View, Items: View>: ViewModifier {
    let row: String
    let profile: String
    let hovering: Bool
    let details: () -> Details
    let items: () -> Items
    @State private var action = SidebarAccountAction()

    func body(content: Content) -> some View {
        content.overlay {
            AccountMenuSource(action: action, row: row, profile: profile, hovering: hovering, details: details, items: items)
        }
        .accessibilityAction(.showMenu) { action.anchor?.open() }
    }
}

@MainActor private final class SidebarAccountAction { weak var anchor: SidebarAccountAnchor? }

private struct AccountMenuSource<Details: View, Items: View>: NSViewRepresentable {
    let action: SidebarAccountAction
    let row: String
    let profile: String
    let hovering: Bool
    let details: () -> Details
    let items: () -> Items

    func makeNSView(context: Context) -> SidebarAccountAnchor {
        let anchor = SidebarAccountAnchor()
        action.anchor = anchor
        return anchor
    }

    func updateNSView(_ view: SidebarAccountAnchor, context: Context) {
        let env = context.environment
        let card = AnyView(details().frame(width: 350, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true).environment(\.self, env))
        view.row = row
        view.card = card
        view.makeMenu = {
            // This non-action is always first. Its title also names it for
            // accessibility. Every following command is owned by SwiftUI.
            NSHostingMenu(rootView: Group {
                Button(profile) {}.disabled(true)
                Divider()
                items()
            }.environment(\.self, env))
        }
        view.hover(hovering)
    }

    static func dismantleNSView(_ view: SidebarAccountAnchor, coordinator: ()) { view.hover(false) }
}

final class SidebarAccountAnchor: NSView, NSMenuDelegate {
    var row = ""
    var card = AnyView(EmptyView())
    var makeMenu: (() -> NSMenu)?
    private var panel: NSPanel?
    private var trackingMenu = false

    /// AppKit addresses the sidebar's first responder for a keyboard menu.
    /// The selected row already owns its menu anchor in that window's tree.
    static func find(row: String, in view: NSView) -> SidebarAccountAnchor? {
        if let anchor = view as? SidebarAccountAnchor, anchor.row == row { return anchor }
        for child in view.subviews {
            if let anchor = find(row: row, in: child) { return anchor }
        }
        return nil
    }

    // Let the row keep its click, hover, scroll and drag. Only a context
    // click on this row is handled here.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent,
              event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        else { return nil }
        return super.hitTest(point)
    }
    override func rightMouseDown(with event: NSEvent) { open(event) }
    override func mouseDown(with event: NSEvent) { open(event) }

    func open(_ event: NSEvent? = nil) {
        guard let menu = makeMenu?(), window != nil else { return }
        hover(false)
        trackingMenu = true
        defer { trackingMenu = false }
        menu.delegate = self
        if let event { NSMenu.popUpContextMenu(menu, with: event, for: self) }
        else { menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: bounds.maxY), in: self) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        let host = AccountCardHost(rootView: card)
        host.setFrameSize(host.fittingSize)
        menu.items.first?.view = host
    }

    func hover(_ shown: Bool) {
        guard shown, !trackingMenu, let parent = window, let screen = parent.screen else {
            if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil); self.panel = nil }
            return
        }
        if let panel {
            (panel.contentView as? AccountCardHost)?.rootView = card
            return
        }
        let host = AccountCardHost(rootView: card)
        let hint = SidebarAccountHint(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: true)
        hint.ignoresMouseEvents = true
        hint.isReleasedWhenClosed = false
        hint.hasShadow = true
        hint.backgroundColor = .windowBackgroundColor
        hint.contentView = host
        hint.level = parent.level
        let anchor = parent.convertToScreen(convert(bounds, to: nil))
        let labelX = NSEvent.mouseLocation.x
        host.didResize = { [weak hint] size in
            let visible = screen.visibleFrame
            let x = min(max(labelX, visible.minX), visible.maxX - size.width)
            let y = anchor.minY - size.height >= visible.minY ? anchor.minY - size.height
                : min(anchor.maxY, visible.maxY - size.height)
            hint?.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
        }
        host.didResize?(host.fittingSize)
        panel = hint
        parent.addChildWindow(hint, ordered: .above)
        hint.orderFront(nil)
    }
}

private final class SidebarAccountHint: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The host can first draw a reading in progress. Both native surfaces need
/// its new height when the home Mac's document arrives.
private final class AccountCardHost: NSHostingView<AnyView> {
    var didResize: ((NSSize) -> Void)?
    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            let size = self.fittingSize
            guard size != self.frame.size else { return }
            if let didResize = self.didResize { didResize(size) } else { self.setFrameSize(size) }
        }
    }
}
