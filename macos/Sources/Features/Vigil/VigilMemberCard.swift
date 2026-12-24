import AppKit
import Ink
import SwiftUI
import VigilWire

/// Identity from the pane’s glance and transcript comparisons from its home.
@MainActor
enum VigilMemberCard {
    private static var shown: [String: NSWindow] = [:]

    static func show(_ pane: VigilWorkspaces.SidebarPane) {
        guard pane.member != nil || pane.conversationRef != nil else { return }
        let key = [pane.id, pane.conversationRef?.key ?? pane.member?.key ?? ""].joined(separator: "/")
        if let window = shown[key] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentViewController: NSHostingController(
            rootView: Card(pane: pane).frame(minWidth: 380, minHeight: 240).vigilLook(.regular)))
        window.title = Card.name(pane: pane)
        window.setContentSize(NSSize(width: 460, height: 380))
        window.isReleasedWhenClosed = false
        window.center()
        shown[key] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { shown[key] = nil }
        }
        window.makeKeyAndOrderFront(nil)
        sidebarLog.info("member card opened", ["pane": pane.id])
    }

    private struct Card: View {
        let pane: VigilWorkspaces.SidebarPane

        /// The member's name, the one every card and chat says (one look per
        /// agent); the conversation's or the row's only while it has none.
        static func name(pane: VigilWorkspaces.SidebarPane) -> String {
            pane.member?.name ?? pane.conversationName ?? pane.title
        }

        var body: some View {
            InkScreen {
                InkStack(.gap(.sm)) {
                    InkInline(.heading.gap(.sm)) {
                        // Its face as its row wears it: the emoji given it,
                        // else its agent's mark in its member's tint.
                        if let emoji = pane.emoji {
                            Text(emoji)
                        } else if case .agent(let agent) = PaneFace.of(emoji: nil, program: pane.parking?.harness ?? pane.program), PaneAgentMark.knows(agent) {
                            PaneAgentMark(agent: agent, size: 15, tint: pane.member?.tint)
                        }
                        Text(Self.name(pane: pane))
                        Spacer()
                        if let member = pane.member { Text("@\(member.handle)").ink(.code.ink(.muted)) }
                    }
                    // The more names the person gave it, each reaching it by `@`.
                    if let also = pane.member?.also, !also.isEmpty {
                        Text("also " + also.map { "@" + Identity.fold($0) }.joined(separator: ", ")).ink(.code.ink(.muted))
                    }
                    if let member = pane.member {
                        Text([pane.program, member.runs.isEmpty ? "not running" : "running"].compactMap { $0 }.joined(separator: " · "))
                            .ink(.detail)
                    }
                }
                if let ref = pane.conversationRef {
                    let remote = VigilRemote.split(pane.id)?.device
                    let home = remote.flatMap { VigilRemote.shared.host($0)?.name } ?? (remote == nil ? "This Mac" : "The pane’s Mac")
                    VigilTranscriptCopies(conversation: ref, home: home) { subject in
                        await Task.detached {
                            Local.Client(socket: VigilPaths.hub).progressChanges(device: remote, ref: subject)
                        }.value
                    }
                    .id(ref)
                }
                if let member = pane.member {
                    section("Lineage") {
                        if let parent = member.forkedFrom { Text("forked from \(parent)") }
                        if !member.forks.isEmpty { Text("forks: \(member.forks.joined(separator: " · "))") }
                        if member.forkedFrom == nil, member.forks.isEmpty { Text("none") }
                    }
                    section("Subagents") {
                        if member.subagents.isEmpty { Text("none") }
                        ForEach(member.subagents, id: \.key) { sub in
                            InkInline(.gap(.sm)) {
                                Text(String(repeating: "   ", count: sub.depth - 1) + "↳ " + sub.title)
                                if let caption = sub.caption { Text(caption).ink(.detail) }
                                Text(sub.running ? "running" : "finished").ink(sub.running ? .detail.ink(.tone(.ok)) : .detail)
                                Spacer(minLength: 0)
                                Text("@\(sub.handle)").ink(.code.ink(.muted))
                            }
                        }
                    }
                    section("Reached") {
                        Text(member.runs.isEmpty
                            ? "not running: a send is refused for now (resuming it is a later step)"
                            : "its inbox, in this pane (\(member.runs.joined(separator: ", ")))")
                    }
                    section("Ids") {
                        Text(member.key).ink(.code)
                        if let conversation = pane.conversation { Text("conversation \(conversation)").ink(.code) }
                    }
                }
            }
            .textSelection(.enabled)
        }

        private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
            InkStack(.gap(.sm)) {
                Text(title).ink(.label)
                InkStack(.gap(.sm)) { content() }
            }
        }
    }
}
