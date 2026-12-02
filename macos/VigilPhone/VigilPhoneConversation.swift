import SwiftUI
import VigilLink
import VigilWire

/// The phone's side of a conversation (`VigilShared/VigilConversation.swift`):
/// the pane's Mac reached over tether, its prompts answered on that Mac's
/// surface through its hub, receipts in the app's record; and the host that
/// gives the screen what only the phone knows (its Mac's directory, the
/// keyboard, the terminal's ground, an activity's Reply).
extension Conversation {
    /// A conversation of `ref`, followed once started.
    static func phone(_ ref: PaneRef) -> Conversation {
        let phone = VigilPhone.shared
        let receipts = phone.receipts
        let device = ref.host.id
        return Conversation(key: Self.key(ref), pane: ref.pane, source: ConversationSource(
            follow: {
                let steps = phone.feed(ref)
                return AsyncStream { continuation in
                    let task = Task {
                        for await step in steps {
                            switch step {
                            case .message(let message): continuation.yield(.message(message))
                            case .waiting(let why): continuation.yield(.waiting(why))
                            }
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            },
            earlier: { request in try await phone.feedEarlier(ref, request) },
            press: { key in try await phone.press(key, in: ref) },
            say: { text in try await phone.say(text, to: ref) },
            // The prompt's ask as its Mac's surface holds it, answered there
            // as the Mac's own app answers it.
            authz: ConversationAuthz(
                follow: { request in phone.ask(request, in: ref) },
                answer: { press in try await phone.answer(press, in: ref) }),
            log: ConversationLog(
                info: { receipts.info($0, $1, $2) }, warn: { receipts.warn($0, $1, $2) }, error: { receipts.error($0, $1, $2) }),
            reason: { VigilLink.reason($0) },
            here: "this iPhone"))
    }

    /// Its Mac and its pane: the conversation a pane screen holds.
    static func key(_ ref: PaneRef) -> String { VigilPhone.shared.draftKey(ref) }

    static func preview(_ ref: PaneRef) -> ConversationPreview {
        let glance = VigilPhone.shared.node(for: ref)?.glance
        return ConversationPreview(scope: key(ref), conversation: glance?.conversation, glance: glance?.said ?? glance?.prompt)
    }
}

/// A conversation on the phone's pane screen: the shared screen, given the
/// pane's state from its Mac's directory (the seen rule), the keyboard as a
/// fact (`KeyboardState`), the terminal's ground in dark (the app's
/// appearance) and the system's in light, and an activity's Reply.
struct PhoneConversationView: View {
    @ObservedObject var conversation: Conversation
    let ref: PaneRef
    let showTerminal: () -> Void
    @ObservedObject private var phone = VigilPhone.shared
    @ObservedObject private var keyboard = KeyboardState.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ConversationView(
            conversation: conversation,
            shown: phone.directories[ref.host.id]?.panes[ref.pane]?.shown,
            ground: scheme == .dark ? Color(VigilTheme.background) : Color(.systemBackground),
            keyboard: ConversationKeyboard(up: keyboard.inset > 0, lift: keyboard.aboveSafeArea),
            parking: phone.node(for: ref)?.glance?.parking,
            hasParkEditor: phone.parkDrafts[phone.draftKey(ref)]?.contains(where: \.showsEditor) == true,
            preview: Conversation.preview(ref),
            showTerminal: showTerminal)
        // An activity's Reply: the box takes the keyboard.
        .onReceive(phone.$typeInto) { asked in
            guard asked == ref else { return }
            phone.typeInto = nil
            if phone.node(for: ref)?.glance?.parking?.holdsTerminalInput != true { conversation.askReply() }
        }
    }
}
