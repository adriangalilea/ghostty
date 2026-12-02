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

    @MainActor static func parkPairing(on device: String?) -> String? {
        device.flatMap { id in VigilRemote.shared.hosts.first { $0.device == id }?.pairing }
    }

    @MainActor private static func checkParkPairing(_ device: String?, _ pairing: String?) throws {
        if device != nil, pairing == nil || parkPairing(on: device) != pairing { throw WireError.unpaired }
    }

    @MainActor static func parkFromRow(_ choice: ParkChoice, pane: String, on device: String?, expecting: PaneParking.Status?,
                                       conversation: ConversationRef?, instance: String?, window: NSWindow?) {
        let pairing = parkPairing(on: device)
        Task {
            do {
                try checkParkPairing(device, pairing)
                let current = try await parking(pane, on: device, .init(.status))
                try ParkChoice.reviewed(current, expecting: expecting, conversation: conversation, instance: instance)
                let action = try choice.action(for: current)
                if let copy = ParkConfirmationText(action, status: current) {
                    guard let window else { return }
                    let review = NSAlert()
                    review.alertStyle = copy.destructive ? .warning : .informational
                    review.messageText = copy.title
                    review.informativeText = copy.detail
                    review.addButton(withTitle: "Cancel")
                    review.addButton(withTitle: copy.button)
                    guard await review.beginSheetModal(for: window) == .alertSecondButtonReturn else { return }
                }
                try checkParkPairing(device, pairing)
                _ = try await parking(pane, on: device, .init(action, expecting: current))
            } catch {
                let alert = NSAlert()
                alert.messageText = "Pane action was refused"
                alert.informativeText = ParkChoice.reason(error)
                if let window { _ = await alert.beginSheetModal(for: window) }
            }
        }
    }

    @MainActor static func makeParkDraft(_ status: PaneParking.Status, row: String) -> VigilParkDraft? {
        let device = VigilRemote.split(row)?.device
        let pairing = parkPairing(on: device)
        return VigilParkDraft(status, pairing: pairing, control: { action, expecting in
            try checkParkPairing(device, pairing)
            _ = try await parking(status.pane, on: device, .init(action, expecting: expecting))
        }, send: { post in
            try checkParkPairing(device, pairing)
            let open = Open.parkDraft(status.pane, post)
            _ = try await Task.detached {
                let client = Local.Client(socket: VigilPaths.hub)
                return try device.map { try client.call(device: $0, open) } ?? client.here(open)
            }.value
        }, refresh: { VigilPaneFaces.shared.refreshSoon() })
    }
}

/// A parked Mac terminal keeps its PTY and Ghostty surface. Only the native
/// editor differs from the phone's composer so the first real key can reach AppKit.
struct VigilParkedPane: View {
    @ObservedObject var draft: VigilParkDraft
    let surface: Ghostty.SurfaceView

    var body: some View {
        PaneParkComposer(draft: draft, choose: { action, status in
            VigilWorkspaces.parkFromRow(.command(action), pane: status.pane, on: surface.vigilHost, expecting: status,
                                        conversation: nil, instance: nil, window: surface.window)
        }, copy: { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }) {
            VigilParkField(draft: draft, surface: surface).frame(height: 52)
        }
        .padding(9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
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
        if draft.standing?.holdsTerminalInput == true { surface.vigilParkField = editor }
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
