#if os(macOS)
import AppKit
import AuthzContract
import SwiftUI
import VigilWire

/// Relay availability in the sidebar. Each question carries its own placement.
@MainActor
final class VigilAsks: ObservableObject {
    static let shared = VigilAsks()

    /// The broker's word (`agent/authz`), re-read when that folder changes.
    @Published private(set) var standing: Authz.Health? = RelayHealth.read()
    @Published private var relayEnabled = AskChoice.throughAuthz
    private var watch: DispatchSourceFileSystemObject?

    private init() {
        let folder = open(VigilPaths.agent.path, O_EVTONLY)
        guard folder >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                let enabled = AskChoice.throughAuthz
                if enabled != self?.relayEnabled { self?.relayEnabled = enabled }
                let now = RelayHealth.read()
                if now != self?.standing { self?.standing = now }
            }
        }
        source.setCancelHandler { close(folder) }
        source.resume()
        watch = source
    }

    static let bundle = "space.authz.app"
    var authz: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundle) }

    var said: (text: String, reaches: Bool, why: String) {
        guard relayEnabled else { return ("Standalone", false, AskChoice.alone) }
        switch standing {
        case .ready?:
            return ("Authz relayed", true, "Authz can take questions from Vigil.")
        case .off(let why)?:
            return ("Questions switched off", false, why)
        case .unavailable(let why)?:
            return ("Standalone", false, why)
        case .incompatible(let theirs, let ours)?:
            return ("Standalone", false, "Authz uses contract \(theirs). Vigil needs \(ours).")
        case nil:
            return ("Checking Authz", false, "The broker has not reported yet.")
        }
    }

    func openAuthz() {
        guard let authz else { return }
        NSWorkspace.shared.openApplication(at: authz, configuration: .init())
    }
}

/// The footer's line for `VigilAsks`.
struct VigilAsksRow: View {
    @ObservedObject private var asks = VigilAsks.shared

    var body: some View {
        let said = asks.said
        HStack(spacing: 5) {
            Circle()
                .fill(said.reaches ? Color.accentColor : Color.orange)
                .frame(width: 6, height: 6)
            Text(said.text)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if asks.authz != nil {
                Button("Authz") { asks.openAuthz() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 9, weight: .medium))
            }
        }
        .help(said.why)
    }
}
#endif
