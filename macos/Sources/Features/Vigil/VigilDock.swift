import AppKit
import SwiftUI

/// One tab's dock: the right bar, a resizable stack of ordinary
/// daemon-backed tool panes (lazygit, a dev server, anything) with ONE
/// visible at a time. Collapse hides the surface while the tenant's daemon
/// keeps running (the detach mechanism, nothing new); capture and
/// resurrection ride the session's `Tab.dock`. The runtime strongly owns
/// its SurfaceViews; whoever holds the runtime holds the tenants alive.
@MainActor
final class VigilDockRuntime {
    var views: [Ghostty.SurfaceView]
    var active: Int
    var width: CGFloat
    var collapsed: Bool

    init(views: [Ghostty.SurfaceView], active: Int, width: CGFloat, collapsed: Bool) {
        self.views = views
        self.active = active
        self.width = width
        self.collapsed = collapsed
    }

    /// Pull every tenant surface out of whatever window is dying around it
    /// (detach, tab close): the views live on, held here.
    func unmount() {
        for view in views { view.removeFromSuperview() }
    }
}

/// The dock's chrome inside a window: a slim tenant strip on top, the
/// active tenant's surface below, a drag handle on the leading edge.
@MainActor
final class VigilDockHost: NSView {
    var widthConstraint: NSLayoutConstraint!
    private weak var controller: TerminalController?
    private var strip: NSHostingView<VigilDockStrip>?
    private let content = NSView()
    private var handle: VigilDragHandle!
    private weak var mounted: Ghostty.SurfaceView?
    private var mountedHost: NSHostingView<AnyView>?
    /// The aside in front, by its id; nil while a tenant is.
    private var mountedAside: String?

    init(controller: TerminalController) {
        self.controller = controller
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        handle = VigilDragHandle(
            base: { [weak controller] in
                controller.map { VigilBars.shared.rightBarWidth(of: $0) } ?? 340
            },
            apply: { [weak controller] width in
                guard let controller else { return }
                VigilBars.shared.setRightBarWidth(width, of: controller)
            },
            flip: true) // the dock grows when its left edge drags LEFT
        handle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(handle)

        // The same divider every split wears: the dock is a pane.
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)
        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
        ])

        // Fallback top for the strip-less moment; the strip's required
        // constraint overrides it once present() builds the chrome.
        let fallbackTop = content.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
        fallbackTop.priority = .defaultLow
        NSLayoutConstraint.activate([
            fallbackTop,
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            handle.leadingAnchor.constraint(equalTo: leadingAnchor),
            handle.topAnchor.constraint(equalTo: topAnchor),
            handle.bottomAnchor.constraint(equalTo: bottomAnchor),
            handle.widthAnchor.constraint(equalToConstant: 5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Idempotent: (re)build the strip for the runtime's tenants and the
    /// window's aside, and mount what is in front: the aside's view, else
    /// the active tenant's surface. `runtime` nil: no dock pane shows (none
    /// exists, or the tab's dock is collapsed) and the aside has the bar.
    func present(runtime: VigilDockRuntime?, aside: VigilBars.Aside?, asideFront: Bool, controller: TerminalController) {
        let stripView = VigilDockStrip(
            tenants: runtime?.views ?? [],
            active: asideFront ? -1 : runtime?.active ?? 0,
            aside: aside.map { .init(title: $0.title, symbol: $0.symbol, front: asideFront, canPopOut: $0.popOut != nil) },
            onSelect: { [weak controller] index in
                guard let controller else { return }
                VigilBars.shared.aside(in: controller)?.front = false
                VigilWorkspaces.shared.setDockActive(controller, index: index)
            },
            onAside: { [weak controller] act in
                guard let controller else { return }
                switch act {
                case .select: VigilBars.shared.setAsideFront(true, in: controller)
                case .close: VigilBars.shared.closeAside(in: controller)
                case .popOut:
                    let out = VigilBars.shared.aside(in: controller)?.popOut
                    VigilBars.shared.closeAside(in: controller)
                    out?()
                }
            },
            onAdd: { [weak controller] in
                guard let controller else { return }
                VigilBars.shared.aside(in: controller)?.front = false
                VigilWorkspaces.shared.addDockTenant(controller)
            },
            onClose: { [weak controller] index in
                guard let controller else { return }
                VigilWorkspaces.shared.closeDockTenant(controller, index: index)
            })

        if let strip {
            strip.rootView = stripView
        } else {
            let hosting = NSHostingView(rootView: stripView)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
                hosting.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
                hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
                hosting.heightAnchor.constraint(equalToConstant: 26),
                content.topAnchor.constraint(equalTo: hosting.bottomAnchor),
            ])
            strip = hosting
        }

        if asideFront, let aside {
            guard mountedAside != aside.id else { return }
            unmountContent()
            // The bar's width is the bar's to say: a hosted view that brings
            // a minimum of its own would be laid out past the bar's edge,
            // over the terminal. It takes the room it is given and draws
            // nothing outside it.
            let hosting = NSHostingView(rootView: AnyView(aside.view.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()))
            hosting.sizingOptions = []
            hosting.clipsToBounds = true
            mount(hosting)
            mountedAside = aside.id
            return
        }
        guard let runtime else { return }
        let target = runtime.views.indices.contains(runtime.active)
            ? runtime.views[runtime.active] : runtime.views.first
        guard mounted !== target || mountedAside != nil else { return }
        unmountContent()
        guard let target else { return }
        target.removeFromSuperview() // in case it was mounted elsewhere
        // Mount through the SAME wrapper real panes use: a naked
        // SurfaceView never sizes itself from its frame (surface size
        // flows GeometryReader -> SurfaceRepresentable -> sizeDidChange),
        // so a raw mount rendered at a stale grid forever. SurfaceWrapper
        // also brings the resize overlay, progress bar, badges and split
        // dimming - the dock tenant IS a pane, just positionally special.
        mount(NSHostingView(rootView: AnyView(
            Ghostty.SurfaceWrapper(surfaceView: target, isSplit: true)
                .environmentObject(controller.ghostty))))
        mounted = target
    }

    private func mount(_ hosting: NSHostingView<AnyView>) {
        hosting.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: content.topAnchor),
            hosting.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            hosting.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        mountedHost = hosting
    }

    /// What is in front leaves the bar: a tenant lives on in its runtime,
    /// an aside in its window's `VigilBars.Aside`.
    private func unmountContent() {
        mountedHost?.removeFromSuperview()
        mountedHost = nil
        mounted?.removeFromSuperview()
        mounted = nil
        mountedAside = nil
    }

    /// Collapse/teardown: a hidden dock holds no view in the window's
    /// hierarchy, and the strip forgets its tenants: its rootView held the
    /// last presented runtime's SurfaceViews strongly, which kept closed
    /// tenants alive (and their sockets open) for as long as the window
    /// never presented another dock.
    func unmountActive() {
        unmountContent()
        strip?.rootView = VigilDockStrip(
            tenants: [], active: 0, aside: nil, onSelect: { _ in }, onAside: { _ in }, onAdd: {}, onClose: { _ in })
    }
}

/// The tenant strip: one chip per tenant (live title via the surface's
/// published title), a close on the active chip, and a + spawning a fresh
/// tenant shell in the tab's cwd.
struct VigilDockStrip: View {
    /// The window's aside as its chip draws it.
    struct AsideChip {
        let title: String
        let symbol: String
        let front: Bool
        let canPopOut: Bool
    }
    enum AsideAct { case select, close, popOut }

    let tenants: [Ghostty.SurfaceView]
    /// The tenant in front; none while the aside is.
    let active: Int
    let aside: AsideChip?
    var onSelect: (Int) -> Void
    var onAside: (AsideAct) -> Void
    var onAdd: () -> Void
    var onClose: (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    if let aside { asideChip(aside) }
                    ForEach(Array(tenants.enumerated()), id: \.1.id) { index, view in
                        chip(index: index, view: view)
                    }
                }
            }
            Spacer(minLength: 0)
            Button(action: onAdd) {
                Image(systemName: "plus")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .help("New dock pane (a shell in this tab's directory).")
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
    }

    /// The aside's chip: what it is and whose, and on the one in front its
    /// way to a window of its own and its close (which ends nothing).
    private func asideChip(_ aside: AsideChip) -> some View {
        HStack(spacing: 4) {
            Image(systemName: aside.symbol).font(.system(size: 9, weight: .semibold))
            Text(aside.title).font(.system(size: 10, weight: .medium)).lineLimit(1).frame(maxWidth: 160)
            if aside.front {
                if aside.canPopOut {
                    Button { onAside(.popOut) } label: {
                        Image(systemName: "macwindow").font(.system(size: 8, weight: .semibold)).foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Move it to a window of its own.")
                }
                Button { onAside(.close) } label: {
                    Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close it (nothing stops running).")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(aside.front ? 0.14 : 0.05)))
        .contentShape(Rectangle())
        .onTapGesture { onAside(.select) }
    }

    private func chip(index: Int, view: Ghostty.SurfaceView) -> some View {
        let on = index == active
        return HStack(spacing: 3) {
            VigilDockTenantLabel(surface: view)
            if on {
                Button { onClose(index) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close this dock pane (its process dies).")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.primary.opacity(on ? 0.14 : 0.05)))
        .contentShape(Rectangle())
        .onTapGesture { onSelect(index) }
    }
}

/// The chip's label: the tenant's face and name as its sidebar row has them
/// (the one naming rule, `Registry.Pane.ownName`), taken from the rows the
/// sidebar last built and followed as they change. A tenant of this Mac no
/// row lists yet (born a moment ago) is named by the same rule now.
private struct VigilDockTenantLabel: View {
    @ObservedObject var surface: Ghostty.SurfaceView
    @State private var row: VigilWorkspaces.SidebarPane?

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .medium))
            .lineLimit(1)
            .frame(maxWidth: 120)
            .onReceive(VigilSidebarSnapshots.shared.$built) { built in
                let found = rowId.flatMap { id in built.rows.lazy.flatMap(\.tabs).flatMap(\.panes).first { $0.id == id } }
                if found?.title != row?.title || found?.emoji != row?.emoji { row = found }
            }
    }

    /// The tenant's row id: its pane id, under its Mac's for another Mac's.
    private var rowId: String? {
        surface.vigilAttachId.map { pane in surface.vigilHost.map { VigilRemote.compositeId($0, pane) } ?? pane }
    }

    private var label: String {
        if let row { return (row.emoji.flatMap(\.first).map { "\($0) " } ?? "") + row.title }
        guard let pane = surface.vigilAttachId.flatMap(VigilWorkspaces.shared.registered) else { return "" }
        return (pane.emoji.flatMap(\.first).map { "\($0) " } ?? "") + VigilWorkspaces.shared.paneName(pane)
    }
}

/// A vertical drag handle: resizes whichever bar owns it. `base` reads the
/// width at drag start; `apply` receives the live target width. flip=true
/// for right-side bars (dragging LEFT grows them).
final class VigilDragHandle: NSView {
    private let base: () -> CGFloat
    private let apply: (CGFloat) -> Void
    private let flip: Bool
    private var startWidth: CGFloat = 0
    private var startX: CGFloat = 0

    init(base: @escaping () -> CGFloat, apply: @escaping (CGFloat) -> Void, flip: Bool) {
        self.base = base
        self.apply = apply
        self.flip = flip
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        startWidth = base()
        startX = NSEvent.mouseLocation.x
    }

    override func mouseDragged(with event: NSEvent) {
        let dx = NSEvent.mouseLocation.x - startX
        apply(startWidth + (flip ? -dx : dx))
    }
}
