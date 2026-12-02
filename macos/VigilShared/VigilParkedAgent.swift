import SwiftUI
import VigilWire

/// Both apps fetch current policy only when the person opens this choice.
/// This keeps credential and activity reads out of sidebar updates.
enum ParkChoice {
    case command(PaneParking.Action)
    case policy

    static func reason(_ error: Error) -> String {
        switch error {
        case WireError.refused(let what): return what
        case WireError.offline, WireError.ended: return "The connection to the pane’s Mac ended. Try again when it is back online."
        case WireError.unpaired: return "This device is no longer paired with the pane’s Mac."
        case is DecodingError, WireError.invalid: return "Vigil could not read the reply. Check the pane before trying again."
        default: return "Vigil could not confirm the action. Check the pane and try again."
        }
    }

    func action(for status: PaneParking.Status) throws -> PaneParking.Action {
        switch self {
        case .command(let action): return action
        case .policy:
            if status.automaticEnabled { return .keepRunning }
            guard status.phase == .live else { throw WireError.refused("Automatic parking can be enabled when this conversation is running.") }
            return .automatic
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
        case .parked: return ("Wake agent", .wake)
        case .waking: return ("Retry wake", .wake)
        default: return nil
        }
    }
}

struct PaneParkMenu: View {
    let standing: PaneParking.Status?
    let live: Bool
    let choose: (ParkChoice) -> Void

    var body: some View {
        if let standing {
            if let control = standing.primaryControl {
                Button(control.title) { choose(.command(control.action)) }
            } else if standing.phase == .requested { Text("Waiting for agent to stop") }
        } else if live {
            Button("Park on next quit") { choose(.command(.request)) }
            Button("Park now…", role: .destructive) { choose(.command(.force)) }
        }
        if standing?.automaticEnabled == true || standing == nil && live {
            Button("Automatic parking…") { choose(.policy) }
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
    @Published private(set) var busy = false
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
    var retrying: Bool { composition.wasSubmitted }
    var finished: Bool { standing == nil && words.isEmpty && !busy }

    func observe(_ facts: Directory.Facts?, reachable: Bool) {
        let status = facts?.glance?.parking
        let now = status?.ticket == id.ticket ? status : nil
        if standing != now { standing = now; wakeForDraft() }
        let hasTerminal = facts?.alive == true && reachable
        if liveTerminal != hasTerminal { liveTerminal = hasTerminal }
        let live = composition.ready(glance: facts?.meaning, alive: facts?.alive == true, reachable: reachable)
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
        guard ready || retrying, !busy, let post = composition.prepareSubmission() else { return }
        run {
            try await self.sendPost(post)
            self.composition.received(post)
        }
    }

    func discard() {
        guard !busy else { return }
        edited("")
        refresh()
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        error = nil
        Task {
            do { try await work() } catch { self.error = reason(error) }
            busy = false
            refresh()
        }
    }
}

struct PaneParkComposer<Editor: View>: View {
    @ObservedObject var draft: VigilParkDraft
    let choose: (PaneParking.Action, PaneParking.Status) -> Void
    let copy: (String) -> Void
    @ViewBuilder let editor: () -> Editor

    private var title: String {
        switch draft.standing?.phase {
        case .requested: return "Parking agent"
        case .parked: return "Parked agent"
        case .waking: return "Waking agent"
        default: return "Saved draft"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: draft.standing?.phase == .waking ? "sunrise" : "moon.zzz")
            if let status = draft.standing {
                Text(status.said).font(.caption)
                ViewThatFits(in: .horizontal) {
                    HStack { controls(status) }
                    VStack(alignment: .leading) { controls(status) }
                }.disabled(draft.busy)
            }
            if draft.standing?.holdsTerminalInput != false { editor() }
            if !draft.words.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack { draftButtons }
                    VStack(alignment: .leading) { draftButtons }
                }
                if !draft.ready && !draft.retrying { Text("Send becomes available when the original conversation can receive messages.").font(.caption) }
            }
            if let error = draft.error { Text(error).font(.caption).textSelection(.enabled) }
        }
    }

    @ViewBuilder private func controls(_ status: PaneParking.Status) -> some View {
        if let control = status.primaryControl {
            Button(control.title) {
                if status.recoveryAvailable { choose(control.action, status) } else { draft.act(control.action) }
            }
        }
        if draft.liveTerminal && status.holdsTerminalInput && !status.recoveryAvailable {
            Button("Take control of terminal…") { choose(.reclaim, status) }
        }
    }

    @ViewBuilder private var draftButtons: some View {
        Button(draft.retrying ? "Retry send" : "Send to agent") { draft.send() }
            .disabled((!draft.ready && !draft.retrying) || draft.busy)
        Button("Copy draft") { copy(draft.words) }
        Button("Discard draft") { draft.discard() }.disabled(draft.busy)
    }
}
