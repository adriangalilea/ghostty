import SwiftUI
import VigilWire

/// A row whose every pane is parked recedes, so what runs stands out: a
/// pane's row, a tab's when all its panes are, a workspace's when all of
/// its are. One rule for the Mac's sidebar and the phone's tree. Hovering
/// a row on the Mac brings it back to full strength.
enum ParkedFade {
    static let opacity = 0.45

    static func dims(_ panes: [PaneParking.Status?]) -> Bool {
        !panes.isEmpty && panes.allSatisfy { $0?.phase == .parked }
    }

    static func of(_ panes: [PaneParking.Status?], hovered: Bool = false) -> Double {
        dims(panes) && !hovered ? opacity : 1
    }
}

/// Both apps recheck the selected conversation at its home before acting.
enum ParkChoice {

    static func reason(_ error: Error) -> String {
        switch error {
        case WireError.refused(let what): return what
        case WireError.offline, WireError.ended: return "The connection to the pane’s Mac ended. Try again when it is back online."
        case WireError.unpaired: return "This device is no longer paired with the pane’s Mac."
        case is DecodingError, WireError.invalid: return "Vigil could not read the reply. Check the pane before trying again."
        default: return "Vigil could not confirm the action. Check the pane and try again."
        }
    }

    static func reviewed(_ status: PaneParking.Status, expecting: PaneParking.Status?, conversation: ConversationRef?, instance: String?) throws {
        if let expecting {
            guard expecting.matches(status) else { throw WireError.refused("The pane changed. Open its menu again.") }
        } else {
            guard let conversation, status.phase == .live, status.conversation == conversation.id, status.harness == conversation.agent,
                  status.instance == instance else { throw WireError.refused("The agent holding this pane changed. Open its menu again.") }
        }
    }
}

struct ParkConfirmationText {
    let title: String
    let detail: String
    let button: String
    var destructive = false

    init?(_ action: PaneParking.Action, status: PaneParking.Status) {
        switch action {
        case .force:
            title = "Park this agent now?"
            detail = status.risks.joined(separator: "\n\n")
            button = "Park now"
            destructive = true
        case .automatic:
            title = "Park this agent automatically under memory pressure?"
            let policy = status.automaticAllowedOnMac ? "Automatic parking is enabled on its Mac." : "Automatic parking is off on its Mac."
            detail = policy + " When this pane is offscreen and the agent reports idle, its Mac may stop the process. The agent may lose unsent text, permissions granted for this session and work it kept in memory. An addressed message or Wake can reopen the saved conversation."
            button = "Park automatically"
        case .keepRunning:
            title = "Keep this agent running?"
            detail = "This conversation will stay out of automatic parking on its Mac."
            button = "Keep running"
        case .wake where status.recoveryAvailable:
            title = "Recover the saved conversation?"
            detail = "Vigil lost contact before it could confirm the agent stopped. It will check the saved conversation before reopening it in this pane with the original account."
            button = "Recover conversation"
        case .reclaim:
            title = "Take control of this terminal?"
            detail = "Messages to the parked agent will stop waking this pane. Its saved conversation stays on the Mac. Your next keystrokes will go to the program on screen."
            button = "Take control"
            destructive = true
        default: return nil
        }
    }
}

extension PaneParking.Status {
    /// A normal request still needs the person's /quit at the original prompt.
    var holdsTerminalInput: Bool { phase == .parked || phase == .waking || phase == .requested && forced }

    fileprivate var primaryControl: (title: String, action: PaneParking.Action)? {
        if recoveryAvailable { return ("Recover saved conversation…", .wake) }
        switch phase {
        case .requested where !forced: return ("Cancel Park", .cancel)
        case .parked: return ("Wake", .wake)
        case .waking: return ("Retry wake", .wake)
        default: return nil
        }
    }
}

struct PaneParkMenu: View {
    let standing: PaneParking.Status?
    let live: Bool
    let policy: PaneParking.Policy?
    var group: ((PaneParking.Group.Action) -> Void)? = nil
    let choose: (PaneParking.Action) -> Void

    private var hasPane: Bool { standing != nil || live || policy?.parkUnavailable != nil }

    var body: some View {
        if hasPane || group != nil {
            Section {
                Menu {
                    if hasPane { actions }
                    if let group {
                        if hasPane { Divider() }
                        Button("Park all…") { group(.park) }
                        Button("Wake all…") { group(.wake) }
                    }
                } label: { Label("Park", systemImage: "moon") }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if let reason = policy?.parkUnavailable {
            Text(reason)
        } else if let status = standing, status.holdsTerminalInput {
            if let control = status.primaryControl { Button(control.title) { choose(control.action) } }
            Button("Take control of the terminal…") { choose(.reclaim) }
        } else {
            Button("Park now…") { choose(.force) }.disabled(standing?.phase == .requested)
            let quitExplanation = "Quitting the agent keeps its conversation and pane to wake later, instead of ending it."
            Toggle("Park when I quit it", isOn: Binding(
                get: { standing?.phase == .requested && standing?.forced == false },
                set: { choose($0 ? .request : .cancel) }))
                .disabled(standing?.forced == true)
                .help(quitExplanation)
            #if os(iOS)
            Text(quitExplanation).font(.caption)
            #endif
            let reason = policy == nil ? "Waiting for this pane’s Mac." : policy?.unavailable
            Toggle("Park automatically when memory runs low", isOn: Binding(
                get: { policy?.enrolled == true }, set: { choose($0 ? .automatic : .keepRunning) }))
                .disabled(reason != nil || standing?.forced == true)
            if let reason { Text(reason).font(.caption) }
        }
    }
}

@MainActor
final class VigilParkDraft: ObservableObject, Identifiable {
    struct ID: Hashable {
        let ticket: UUID
        let pairing: String?
    }
    let id: ID
    let origin: PaneParking.Status
    @Published private(set) var standing: PaneParking.Status?
    @Published private var composition: PaneParking.Composition
    @Published private(set) var ready = false
    @Published private(set) var liveTerminal = false
    @Published private var controlling = false
    @Published private(set) var sending = false
    @Published private(set) var error: String?
    private let control: (PaneParking.Action, PaneParking.Status) async throws -> Void
    private let sendPost: (PaneParking.Draft) async throws -> Void
    private let refresh: () -> Void
    private let reason: (Error) -> String

    init?(_ status: PaneParking.Status, pairing: String?, control: @escaping (PaneParking.Action, PaneParking.Status) async throws -> Void,
          send: @escaping (PaneParking.Draft) async throws -> Void, reason: @escaping (Error) -> String = ParkChoice.reason, refresh: @escaping () -> Void) {
        guard let composition = PaneParking.Composition(status) else { return nil }
        origin = status
        id = ID(ticket: composition.ticket, pairing: pairing)
        standing = status
        self.composition = composition
        self.control = control
        sendPost = send
        self.refresh = refresh
        self.reason = reason
    }

    var words: String { composition.text }
    var busy: Bool { controlling || sending }
    var showsEditor: Bool { standing?.holdsTerminalInput != false }
    var retrying: Bool { composition.wasSubmitted }
    var finished: Bool { standing == nil && words.isEmpty && !busy }

    func observe(_ facts: Directory.Facts?, reachable: Bool) {
        let status = facts?.glance?.parking
        let now = status?.ticket == id.ticket ? status : nil
        if standing != now { standing = now; wakeForDraft() }
        let hasTerminal = facts?.alive == true && reachable
        if liveTerminal != hasTerminal { liveTerminal = hasTerminal }
        let live = composition.ready(glance: facts?.displayedConversation, alive: facts?.alive == true, reachable: reachable)
        if ready != live { ready = live }
    }

    func edited(_ text: String) {
        guard words != text else { return }
        composition.edit(text)
        error = nil
        wakeForDraft()
    }

    private func wakeForDraft() {
        var changed = composition
        guard !busy, changed.needsWake(standing) else { return }
        composition = changed
        act(.wake)
    }

    func act(_ action: PaneParking.Action) {
        guard let standing, !busy else { return }
        if action == .wake { composition.requestedWake() }
        run { try await self.control(action, standing) }
    }

    func send() {
        guard ready || retrying, !sending, let post = composition.prepareSubmission() else { return }
        run(posting: true) {
            try await self.sendPost(post)
            self.composition.received(post)
        }
    }

    func discard() {
        guard !busy else { return }
        edited("")
        refresh()
    }

    private func run(posting: Bool = false, _ work: @escaping @MainActor () async throws -> Void) {
        if posting { sending = true } else { controlling = true }
        error = nil
        Task {
            do { try await work() } catch { self.error = reason(error) }
            if posting { sending = false } else { controlling = false }
            refresh()
        }
    }
}

struct PaneParkComposer<Editor: View>: View {
    @ObservedObject var draft: VigilParkDraft
    let choose: (PaneParking.Action, PaneParking.Status) -> Void
    let copy: (String) -> Void
    @ViewBuilder let editor: () -> Editor
    @State private var detail: String?

    private var title: String {
        switch draft.standing?.phase {
        case .requested: return "Parking agent"
        case .parked: return "Parked agent"
        case .waking: return "Waking agent"
        default: return "Saved draft"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(title, systemImage: draft.standing?.phase == .waking ? "sunrise" : "moon.zzz")
                    .font(.caption.weight(.semibold))
                if let status = draft.standing {
                    controls(status)
                }
                if let message = draft.error ?? draft.standing.flatMap({ $0.recoveryAvailable || $0.transitionFailed ? $0.said : nil }) {
                    Button { detail = message } label: { Image(systemName: "exclamationmark.circle") }
                        .accessibilityLabel("Park needs attention")
                        .help(message)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(draft.busy)
            if draft.showsEditor {
                editor()
                HStack { draftButtons }
                    .controlSize(.small)
                    .disabled(draft.words.isEmpty || draft.sending)
            }
        }
        .alert("Park needs attention", isPresented: Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })) {
            Button("OK") { detail = nil }
        } message: { Text(detail ?? "") }
    }

    @ViewBuilder private func controls(_ status: PaneParking.Status) -> some View {
        if let control = status.primaryControl {
            Button(control.title) {
                if status.recoveryAvailable { choose(control.action, status) } else { draft.act(control.action) }
            }
        }
        if draft.liveTerminal && status.holdsTerminalInput && !status.recoveryAvailable {
            Button("Take control…") { choose(.reclaim, status) }
        }
    }

    @ViewBuilder private var draftButtons: some View {
        Button(draft.retrying ? "Retry send" : "Send to agent") { draft.send() }
            .disabled(!draft.ready && !draft.retrying)
        Button("Copy draft") { copy(draft.words) }
        Button("Discard draft") { draft.discard() }.disabled(draft.busy)
    }
}
