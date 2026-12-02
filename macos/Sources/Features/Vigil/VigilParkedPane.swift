import AppKit
import SwiftUI
import VigilWire

extension VigilWorkspaces {
    nonisolated static func parking(_ pane: String, on device: String?, _ command: PaneParking.Command) async throws -> PaneParking.Status {
        try await Task.detached {
            let client = Local.Client(socket: VigilPaths.hub)
            let open = Open.park(pane, request: command)
            let data = try device.map { try client.call(device: $0, open) } ?? client.here(open)
            return try JSONDecoder().decode(PaneParking.Status.self, from: data)
        }.value
    }

    /// The menu checks the identity displayed in the row again before acting.
    @MainActor static func parkFromRow(_ action: PaneParking.Action, pane: String, on device: String?,
                                       expecting: PaneParking.Status?, conversation: ConversationRef?, window: NSWindow?) {
        Task {
            do {
                let current: PaneParking.Status
                if let expecting, action != .automatic, action != .keepRunning { current = expecting }
                else {
                    current = try await parking(pane, on: device, .init(.status))
                    if let expecting {
                        guard expecting.matches(current) else { throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "The pane changed while its menu was open."]) }
                    } else if conversation == nil || current.conversation != conversation?.id || current.harness != conversation?.agent {
                        throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "The agent holding this pane changed."])
                    }
                }
                if action == .wake && current.recoveryAvailable {
                    guard let window else { return }
                    let review = NSAlert()
                    review.messageText = "Recover the saved conversation?"
                    review.informativeText = "The provider and its relay are gone. Their exit was unconfirmed. Vigil will verify the retained native transcript and reopen this conversation in its original pane and account."
                    review.addButton(withTitle: "Cancel")
                    review.addButton(withTitle: "Recover conversation")
                    guard await review.beginSheetModal(for: window) == .alertSecondButtonReturn else { return }
                } else if action == .automatic || action == .keepRunning {
                    guard let window else { return }
                    let review = NSAlert()
                    if action == .keepRunning {
                        guard current.automaticEnabled else { return }
                        review.messageText = "Keep this agent running?"
                        review.informativeText = "This pane will stay out of automatic parking on its Mac."
                        review.addButton(withTitle: "Cancel")
                        review.addButton(withTitle: "Keep running")
                    } else {
                        guard !current.automaticEnabled else { return }
                        review.messageText = "Park this agent automatically under memory pressure?"
                        let mac = current.automaticAllowedOnMac ? "Automatic parking is enabled on its Mac." : "Its Mac-wide automatic parking switch is off."
                        review.informativeText = mac + " Under memory pressure, Vigil may stop this agent when its pane is offscreen and it reports idle. Unsent input, session permissions and other process-only state can be lost. An addressed message or Wake can reopen the saved conversation."
                        review.addButton(withTitle: "Cancel")
                        review.addButton(withTitle: "Park automatically")
                    }
                    guard await review.beginSheetModal(for: window) == .alertSecondButtonReturn else { return }
                } else if action == .force {
                    guard let window else { return }
                    let review = NSAlert()
                    review.alertStyle = .warning
                    review.messageText = "Park this agent now?"
                    review.informativeText = (current.risks + [
                        "The running process will stop. Unsent input, in-memory permissions and work held only in this process may be lost. The native conversation will be retained."
                    ]).joined(separator: "\n\n")
                    review.addButton(withTitle: "Cancel")
                    review.addButton(withTitle: "Park now")
                    guard await review.beginSheetModal(for: window) == .alertSecondButtonReturn else { return }
                }
                _ = try await parking(pane, on: device, .init(action, expecting: current))
            } catch {
                let alert = NSAlert()
                alert.messageText = "Pane action was refused"
                alert.informativeText = String(describing: error)
                if let window { _ = await alert.beginSheetModal(for: window) }
            }
        }
    }
}

/// A draft belongs to the ticket and addressee that were on screen when the
/// person began typing. It survives the view being remounted. Its only Send
/// posts addressed words through Messages, never bytes to a terminal.
@MainActor
final class VigilParkDraft: ObservableObject, Identifiable {
    let id: UUID
    let row: String
    let origin: PaneParking.Status
    @Published private(set) var standing: PaneParking.Status?
    @Published var words = ""
    @Published private(set) var ready = false
    @Published private(set) var busy = false
    @Published var error: String?
    private var attempted = false
    private var post: (words: String, id: PostID)?

    init(_ status: PaneParking.Status, row: String, ticket: UUID) {
        id = ticket
        self.row = row
        origin = status
        standing = status
    }

    var device: String? { VigilRemote.split(row)?.device }

    func observe(_ facts: Directory.Facts?, reachable: Bool) {
        let status = facts?.glance?.parking
        let now = status?.ticket == id ? status : nil
        if standing != now {
            standing = now
            if now?.phase == .parked, !words.isEmpty, !attempted { act(.wake) }
        }
        let live = reachable && facts?.alive == true && facts?.meaning?.receiver?.status == .ready
            && facts?.meaning?.agent == origin.harness && facts?.meaning?.conversation == origin.conversation
            && origin.member != nil && facts?.meaning?.member?.key == origin.member?.raw && now == nil
        if ready != live { ready = live }
    }

    func edited(_ text: String) {
        if words != text { words = text }
        if !text.isEmpty, standing?.phase == .parked, !attempted { act(.wake) }
    }

    func act(_ action: PaneParking.Action) {
        guard let standing, !busy else { return }
        if action == .wake { attempted = true }
        busy = true
        error = nil
        Task {
            defer { busy = false; VigilPaneFaces.shared.refreshSoon() }
            do { _ = try await VigilWorkspaces.parking(origin.pane, on: device, .init(action, expecting: standing)) }
            catch { self.error = String(describing: error) }
        }
    }

    func send() {
        guard ready, let member = origin.member, let harness = origin.harness,
              let conversation = origin.conversation, !words.isEmpty, !busy else { return }
        let text = words
        let id = post?.words == text ? post!.id : PostID.minted()
        post = (text, id)
        busy = true
        error = nil
        Task {
            defer { busy = false; VigilPaneFaces.shared.refreshSoon() }
            do {
                let open = Open.parkDraft(origin.pane, .init(member: member, conversation: .init(agent: harness, id: conversation), post: id, text: text))
                let mac = device
                _ = try await Task.detached {
                    let client = Local.Client(socket: VigilPaths.hub)
                    return try mac.map { try client.call(device: $0, open) } ?? client.here(open)
                }.value
                if words == text { words = "" }
            } catch { self.error = String(describing: error) }
        }
    }
}

struct VigilParkedPane: View {
    @ObservedObject var draft: VigilParkDraft
    let surface: Ghostty.SurfaceView
    @State private var reclaim = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(draft.standing?.phase == .requested ? "Parking agent" : draft.standing?.phase == .waking ? "Waking agent" : draft.standing == nil ? "Saved draft" : "Parked agent",
                      systemImage: "moon.zzz")
                if draft.standing?.phase == .parked || draft.standing?.phase == .waking {
                    Button(draft.standing?.phase == .waking ? "Retry wake" : "Wake") { draft.act(.wake) }.disabled(draft.busy)
                }
                if let status = draft.standing, status.recoveryAvailable {
                    Button("Recover saved conversation…") {
                        VigilWorkspaces.parkFromRow(.wake, pane: status.pane, on: draft.device, expecting: status, conversation: nil, window: surface.window)
                    }
                }
                if draft.standing?.phase == .requested && draft.standing?.forced != true { Button("Cancel Park") { draft.act(.cancel) }.disabled(draft.busy) }
                if draft.standing?.recoveryAvailable != true && (draft.standing?.phase == .parked || draft.standing?.phase == .waking || draft.standing?.forced == true) {
                    Button("Take control of terminal…") { reclaim = true }.disabled(draft.busy)
                }
            }
            if draft.standing?.phase == .requested && draft.standing?.forced != true {
                Text(draft.standing?.said ?? "").font(.caption)
            } else {
                if let status = draft.standing { Text(status.said).font(.caption) }
                VigilParkField(draft: draft, surface: surface).frame(height: 52)
            }
            if !draft.words.isEmpty {
                HStack {
                    Button("Send to agent") { draft.send() }.disabled(!draft.ready || draft.busy)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft.words, forType: .string)
                    }
                    Button("Discard draft") {
                        draft.words = ""
                        VigilPaneFaces.shared.refreshSoon()
                    }.disabled(draft.busy)
                }
            }
            if let error = draft.error { Text(error).font(.caption).textSelection(.enabled) }
        }
        .padding(9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .alert("Take control of this terminal?", isPresented: $reclaim) {
            Button("Cancel", role: .cancel) {}
            Button("Take control", role: .destructive) { draft.act(.reclaim) }
        } message: {
            Text("This ends the parked agent’s message reception for this pane. Its retained conversation stays on its Mac. The terminal becomes available for manual recovery.")
        }
    }
}

private struct VigilParkField: NSViewRepresentable {
    @ObservedObject var draft: VigilParkDraft
    let surface: Ghostty.SurfaceView

    func makeCoordinator() -> Coordinator { Coordinator(draft) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.setAccessibilityLabel("Draft for parked agent")
        scroll.borderType = .bezelBorder
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        if draft.standing?.phase == .parked || draft.standing?.phase == .waking || draft.standing?.forced == true { surface.vigilParkField = editor }
        else if surface.vigilParkField === editor { surface.vigilParkField = nil }
        if editor.string != draft.words { editor.string = draft.words }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let draft: VigilParkDraft
        init(_ draft: VigilParkDraft) { self.draft = draft }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            draft.edited(editor.string)
        }
    }
}

extension Ghostty.SurfaceView {
    /// Let AppKit's field editor process the original key, including keyboard
    /// layout and input method composition. A navigation or command key cannot
    /// start a provider and an Enter can never submit the draft.
    func vigilParkKey(_ event: NSEvent) -> Bool {
        guard let field = vigilParkField, let window = field.window else { return false }
        let flags = event.modifierFlags
        let text = event.characters ?? ""
        guard flags.intersection([.command, .control, .function]).isEmpty,
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) })
        else { return true }
        guard window.makeFirstResponder(field) else { return true }
        field.keyDown(with: event)
        return true
    }

    func vigilParkPaste() -> Bool {
        guard let field = vigilParkField, let window = field.window else { return false }
        if window.makeFirstResponder(field) {
            field.pasteAsPlainText(nil)
        }
        return true
    }
}
