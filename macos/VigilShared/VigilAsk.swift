import AttentionViews
import Attentions
import AuthzContract
import AuthzContractViews
import Ink
import SwiftUI
import VigilWire

/// The broker follows the question. A pending row never draws a second
/// set of answer buttons while Authz holds it.
struct VigilAsk: View {
    let standing: Asks.Standing
    /// Whom or what it waits on, over the card (a delivery's addressee, why
    /// the Vigil app asks it); nil: the card alone.
    var heading: String?
    /// Since when it waits, unix seconds.
    var since: Double?
    /// What came of an earlier answer to it here, in the host's words.
    var answered: String?
    var mac: String?
    /// The person's answer; what came of it, in the host's words.
    let answer: @MainActor (_ press: Asks.Press) async throws -> String
    let pressedByPerson: @MainActor () -> Bool
    @State private var said: String?
    #if os(iOS)
        @State private var forms = Authz.Forms()
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if heading != nil || since != nil {
                HStack(spacing: 4) {
                    Image(systemName: "eye.fill").foregroundStyle(.orange)
                    if let since {
                        (Text((heading.map { "\($0) · " } ?? "") + "asked ")
                            + Text(Date(timeIntervalSince1970: since), format: .relative(presentation: .named)))
                            .inkText(.detail)
                    } else if let heading {
                        Text(heading).inkText(.detail)
                    }
                }
            }
            if case .standalone(let note) = standing.phase {
                if let note { Text(note).inkText(.detail) }
                standaloneCard
            } else if standing.phase != .over {
                if let question = standing.ask.request.asks.first?.question {
                    Text(verbatim: question)
                }
                Text(Authz.PendingRow.says(standing.phase, name: "Vigil")).inkText(.detail)
            }
            if let line = said ?? answered { Text(line).inkText(.detail) }
        }
        .padding(.top, 2)
    }

    @ViewBuilder private var standaloneCard: some View {
        let bindings = standing.bindings
        #if os(iOS)
            // The Mac accepts its own owner's proof only. Use Authz's card
            // with a location in place of its local authentication control.
            Attention.RequestCard(standing.ask.request) { prompt in
                standing.ask.card(of: prompt, forms: forms, finger: false) { _, drawn in
                    Label("\(drawn.action.title) on \(mac ?? "the host Mac")", systemImage: "lock")
                        .font(.callout)
                } answer: { given, typed in
                    guard let shown = bindings[prompt.id] else { throw Refused(description: "This question changed.") }
                    try await give(given, typed: typed, shown: shown, owner: false)
                }
            } ended: { _ in }
        #else
            Authz.AskView(
                standing.ask, binding: { prompt in bindings[prompt.id] },
                answer: { given, typed, shown, owner in try await give(given, typed: typed, shown: shown, owner: owner) })
        #endif
    }

    /// A press the owner authenticated for, or one on Authz's quiet press
    /// (the answer's reach names its channel), is the person's; any other
    /// must be a click of theirs, read in the press's own turn.
    private func give(_ given: Attention.Answer, typed: [String: Attention.Typed.Value], shown: Authz.Binding, owner: Bool) async throws {
        let quiet = if case .channel(let channel)? = given.reach { channel.name == "Touch ID" } else { false }
        guard owner || quiet || pressedByPerson() else {
            throw Refused(description: "Not answered: only a click of yours answers it here.")
        }
        said = try await answer(Asks.Press(answer: given, typed: typed, shown: shown, ownerAuthenticated: owner))
    }

    private struct Refused: Error, CustomStringConvertible { let description: String }
}

/// All the asks this host is holding, including ones unrelated to a pane or chat.
struct VigilQuestions: View {
    @ObservedObject var chats: VigilChats
    var mac: String?
    /// Whether the ones Authz shows are listed too, as where they stand.
    var relayed = true
    var appeared: (String) -> Void

    var body: some View {
        ForEach(chats.asks.filter { relayed || $0.standalone }) { ask in
            VigilAsk(standing: ask, heading: mac, mac: mac,
                     answer: { try await chats.host.answer($0) }, pressedByPerson: chats.host.pressedByPerson)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onAppear { appeared(ask.id) }
            Divider()
        }
    }
}

/// The lasting answer that let a post through to a member, said under the
/// chat's newest such post with a way to end it (`Act.revoke`): the two
/// members' next posts to each other wait for the person again.
struct VigilLastingAnswer: View {
    /// When it runs out, unix seconds; 0: it stands until ended.
    let until: Double
    let revoke: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.seal").inkForeground(.muted)
            Text("These two post to each other without asking you, " + (until > 0 ? "until " + Messages.clock(until, zone: .current) : "until you end it"))
                .inkText(.detail)
            Button("End", action: revoke).buttonStyle(.ink).focusable(false)
        }
    }
}
