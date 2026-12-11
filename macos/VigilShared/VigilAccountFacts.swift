import Combine
import Foundation
import Log
import VigilWire

/// A pane's account switches in the app's record, whichever app draws them.
let resumeLog = Log.log.scope("resume")

/// Each Mac's agent accounts as its router knows them (`AgentAccounts`,
/// `Open.accounts`), for the account label and card of a pane there
/// (`PaneAccount`). Read on the pane's Mac by its hub from the document
/// agent-hud keeps; held here only to draw. A label read it as kept, once,
/// when its row first shows; the card opening asks for it brought up to
/// date and draws that in place when it arrives.
@MainActor
final class VigilAccountFacts: ObservableObject {
    static let shared = VigilAccountFacts()

    struct Key: Hashable, Sendable {
        /// The pane's Mac: nil for this one.
        let mac: String?
        /// `claude`, `codex`.
        let agent: String
    }

    enum Reading: Equatable {
        case facts(AgentAccounts)
        /// Why the Mac gave none (its agent-hud keeps no document, its hub
        /// is out of reach), said in the panel in their place.
        case failed(String)

        var facts: AgentAccounts? { if case .facts(let facts) = self { facts } else { nil } }
    }

    /// The hub's answer bytes for the document, as kept or `current`.
    typealias Ask = @Sendable (_ current: Bool) async throws -> Data

    @Published private(set) var readings: [Key: Reading] = [:]
    /// Why the facts drawn could not be brought up to date at the last ask.
    private struct Failure { let reason: String; let live: Bool }
    @Published private var failures: [Key: Failure] = [:]
    private enum Request { case kept, keptThenCurrent, current }
    @Published private var asking: [Key: Request] = [:]
    /// When each Mac's document was last brought up to date, not drawn.
    private var broughtUpToDate: [Key: Date] = [:]

    func reading(_ key: Key) -> Reading? { readings[key] }
    func trouble(_ key: Key) -> String? { failures[key]?.reason }
    func checking(_ key: Key) -> Bool { asking[key] == .current || asking[key] == .keptThenCurrent }

    /// Prefetch a missing document as a row appears. Opening its account
    /// details rereads the file. The picker can also request a live refresh.
    func want(_ key: Key, current: Bool, reread: Bool = false, ask: @escaping Ask) {
        if !current, !reread, readings[key]?.facts != nil { return }
        // agent-hud asks each account at most once a minute whoever asks: a
        // refresh sooner than that brings the same document back, and only
        // redraws every label for nothing (a card opened twice in a row, a
        // popover that builds its content twice).
        if current, let at = broughtUpToDate[key], Date().timeIntervalSince(at) < 60, failures[key] == nil { return }
        if let underway = asking[key] {
            if current, underway == .kept { asking[key] = .keptThenCurrent }
            return
        }
        asking[key] = current ? .current : .kept
        let started = Date()
        Task { @MainActor in
            var reading: Reading
            do {
                reading = .facts(try AgentAccounts.read(try await ask(current)))
            } catch {
                reading = .failed(VigilAccountFacts.words(error))
            }
            let checkNext = asking.removeValue(forKey: key) == .keptThenCurrent
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            switch reading {
            case .facts(let facts):
                // Two asks can answer out of order: the later document stays.
                if let held = readings[key]?.facts, held.supersedes(facts) { reading = .facts(held) }
                resumeLog.info("accounts read", ["mac": key.mac ?? "here", "agent": key.agent, "accounts": facts.accounts.count,
                                                 "generation": facts.generation, "current": current, "ms": ms])
            case .failed(let why):
                resumeLog.warn("accounts not read", ["mac": key.mac ?? "here", "agent": key.agent, "why": why, "ms": ms])
            }
            // A failure never takes the place of facts already drawn: it is
            // said beside them until a reading succeeds.
            // Only a document brought up to date ends the warning: one read
            // as kept says nothing of whether a refresh would succeed.
            if case .failed(let why) = reading {
                if current || reread { failures[key] = Failure(reason: why, live: current) }
                if readings[key]?.facts == nil { readings[key] = reading }
            } else {
                // Every label observes this store: an equal document is not
                // published again.
                if readings[key] != reading { readings[key] = reading }
                if current { broughtUpToDate[key] = Date() }
                if (current || failures[key]?.live == false), failures[key] != nil { failures[key] = nil }
            }
            if checkNext { want(key, current: true, ask: ask) }
            // The document could not be brought up to date and none is
            // held: it is read as kept, so the panel is not empty for it.
            else if current, readings[key]?.facts == nil { want(key, current: false, ask: ask) }
        }
    }

    private nonisolated static func words(_ error: Error) -> String {
        if let wire = error as? WireError, case .refused(let why) = wire { return why }
        return String(describing: error)
    }
}
