import AttentionViews
import Attentions
import Foundation
import Ink
import Log
import SwiftUI
import VigilWire

/// Every watch of every Mac as the person reads it (harness's
/// `WatchRecord`, composed on each watch's own Mac): what it waits on, why
/// it was armed, who it reaches, how it stands, its runs, and what is
/// broken, in words. Drawn with Ink's notices, facts and log and nothing of
/// its own: the window lists every watch, a pane's aside the ones that
/// reach that pane. What a record holds is the watch's Mac's word; where
/// "go to" leads is the host's (`VigilWatchHost`).

/// What the views ask of the app that holds them.
struct VigilWatchHost {
    /// This Mac's tether root: another Mac's watch says its Mac.
    var here: String?
    var online: Set<String>
    var lastSeen: [String: Date]
    var act: @MainActor (String, WatchAction) async throws -> Data
    /// A Mac's name by its root.
    var mac: @MainActor (_ root: String) -> String
    /// A pane of the Mac `root`, as its rows name it.
    var pane: @MainActor (_ root: String, _ pane: String) -> String
    /// Go to the pane `pane` of the Mac `root`.
    var open: @MainActor (_ root: String, _ pane: String) -> Void
}

/// One watch of one Mac.
struct VigilWatchItem: Identifiable, Equatable {
    let root: String
    let record: WatchRecord
    var id: String { "\(root)/\(record.id)" }
}

enum VigilWatchList {
    /// Every Mac's watches, the broken first, then the live, then the
    /// ended, the newest first within each.
    static func items(_ boards: [String: [String: WatchRecord]]) -> [VigilWatchItem] {
        boards.flatMap { root, records in records.values.map { VigilWatchItem(root: root, record: $0) } }
            .sorted { (rank($0), -$0.record.created, $0.id) < (rank($1), -$1.record.created, $1.id) }
    }

    private static func rank(_ item: VigilWatchItem) -> Int { item.record.isBroken ? 0 : item.record.live ? 1 : 2 }

    /// The ones that reach `pane` of the Mac `root`, or were armed in it.
    static func reaching(_ boards: [String: [String: WatchRecord]], root: String, pane: String) -> [VigilWatchItem] {
        items([root: boards[root] ?? [:]]).filter { $0.record.panes.contains(pane) || $0.record.armedIn == pane }
    }

    static func sections(_ items: [VigilWatchItem]) -> [Attention.ListSection<VigilWatchItem>] {
        [
            Attention.ListSection("Needs attention", tone: .warn, items.filter(\.record.isBroken)),
            Attention.ListSection("Running", items.filter { !$0.record.isBroken && $0.record.live }),
            Attention.ListSection("History", items.filter { !$0.record.isBroken && !$0.record.live }),
        ].filter { !$0.items.isEmpty }
    }

    /// What rows wear (`WatchMark`): the live watches reaching each pane,
    /// by root then pane, each pane's in id order.
    static func marks(_ boards: [String: [String: WatchRecord]]) -> [String: [String: [WatchRecord]]] {
        var marks: [String: [String: [WatchRecord]]] = [:]
        for (root, records) in boards {
            for record in records.values where record.live {
                for pane in Set(record.panes) { marks[root, default: [:]][pane, default: []].append(record) }
            }
        }
        return marks.mapValues { $0.mapValues { $0.sorted { $0.id < $1.id } } }
    }

    /// Whether two sets of marks draw the same: which watches, their state
    /// and what is broken (a run's history is the list's alone), so a
    /// store replaces what rows observe only when a row would change.
    static func drawSame(_ a: [String: [String: [WatchRecord]]], _ b: [String: [String: [WatchRecord]]]) -> Bool {
        func drawn(_ all: [String: [String: [WatchRecord]]]) -> [String: [String: [String]]] {
            all.mapValues { $0.mapValues { $0.map { "\($0.id) \($0.state.kind) \($0.broken.map(\.words))" } } }
        }
        return drawn(a) == drawn(b)
    }

    static func tone(_ record: WatchRecord) -> Attention.Tone {
        if record.isBroken { return .warn }
        switch record.state.kind {
        case .waiting, .delivering: return .info
        case .armed: return .ok
        case .dormant, .down, .ended: return .neutral
        }
    }
}

/// The Watches window's content: every watch of every Mac.
struct VigilWatches: View {
    let boards: [String: [String: WatchRecord]]
    let host: VigilWatchHost

    private enum Tab: String, CaseIterable {
        case queue = "Queue", attention = "Needs attention", running = "Running", history = "History"
        func includes(_ record: WatchRecord) -> Bool {
            switch self {
            case .queue: record.queued
            case .attention: record.isBroken
            case .running: record.live
            case .history: !record.live && !record.queued && !record.isBroken
            }
        }
    }
    @State private var selected: Tab?
    var body: some View {
        let all = VigilWatchList.items(boards)
        let current = selected ?? Tab.allCases.first(where: { tab in all.contains { tab.includes($0.record) } }) ?? .queue
        let rows = all.filter { current.includes($0.record) }
        VStack(alignment: .leading) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(Tab.allCases, id: \.self) { tab in
                        let count = all.filter { tab.includes($0.record) }.count
                        Button("\(tab.rawValue) \(count)") { selected = tab }
                            .buttonStyle(.bordered)
                            .tint(tab == current ? Color.accentColor : Color.secondary)
                            .accessibilityAddTraits(tab == current ? .isSelected : [])
                    }
                }
            }
            Attention.List([Attention.ListSection(current.rawValue, rows)].filter { !$0.items.isEmpty },
                           unread: { $0.record.isBroken || $0.record.queued }) { item in
                VigilWatchRow(item: item, host: host)
            } empty: {
                Text("No watches here.").foregroundStyle(.secondary)
            }
        }
    }
}

/// A pane's watches beside it: those that will reach it, and what ended.
struct VigilPaneWatches: View {
    let boards: [String: [String: WatchRecord]]
    let root: String
    let pane: String
    let host: VigilWatchHost

    var body: some View {
        Attention.List(VigilWatchList.sections(VigilWatchList.reaching(boards, root: root, pane: pane)), separation: .lines,
                       unread: { $0.record.isBroken }) { item in
            VigilWatchRow(item: item, host: host)
        } empty: {
            Text("No watch reaches this pane.").foregroundStyle(.secondary)
        }
    }
}

/// One watch: its command and whom it reaches as the line, how it stands
/// as the detail, and when opened every fact of it, its runs as a log.
struct VigilWatchRow: View {
    let item: VigilWatchItem
    let host: VigilWatchHost

    private var record: WatchRecord { item.record }

    var body: some View {
        Attention.Card(
            Attention.Notice(
                line, from: from, at: Date(timeIntervalSince1970: when), detail: detail, tone: VigilWatchList.tone(record),
                mark: .symbol(record.feed ? "dot.radiowaves.up.forward" : "binoculars"), unread: record.isBroken)
        )
        .content {
            if record.isBroken {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(record.broken, id: \.self) { broken in
                        Label(broken.words, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(InkTone.warn.color)
                    }
                }
            } else if let dead = record.dead {
                Label(dead, systemImage: "xmark.circle").foregroundStyle(.secondary)
            }
        }
        .opened {
            VigilWatchControls(item: item, host: host)
            VigilWatchFacts(item: item, host: host)
        }
        .menu {
            ForEach(record.panes, id: \.self) { pane in
                Button("Go to \(host.pane(item.root, pane))", systemImage: "arrow.right.circle") { host.open(item.root, pane) }
            }
        }
    }

    /// The command, quoted, and whom its verdict reaches.
    private var line: String {
        let reaches = record.recipients.map { "`\(host.pane(item.root, $0.pane))`" } + (record.userText == nil ? [] : ["you"])
        let command = record.command.isEmpty ? "`\(record.id)`" : "`\(record.command.joined(separator: " "))`"
        return reaches.isEmpty ? command : "\(command) for \(reaches.joined(separator: ", "))"
    }

    private var from: String {
        ([record.workspace, item.root == host.here ? nil : host.mac(item.root)].compactMap { $0 }).joined(separator: " · ")
    }

    private var when: Double { record.state.since ?? record.runs.last?.started ?? record.created }

    private var detail: String {
        let count = record.results?.filter(\.waiting).count ?? 0
        var words = count == 0 ? record.state.words : "\(count) waiting · \(record.state.kind.rawValue)"
        if let deadline = record.state.deadline {
            words += ", until \(Date(timeIntervalSince1970: deadline).formatted(date: .omitted, time: .shortened))"
        }
        if record.feed { words += " · \(record.matches) of \(record.totalRuns) runs matched" }
        return words
    }
}

/// Every fact of a watch, and its runs as a log.
struct VigilWatchFacts: View {
    let item: VigilWatchItem
    let host: VigilWatchHost

    private var record: WatchRecord { item.record }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            InkFacts {
                InkFact("Waits on") { Text(record.command.joined(separator: " ")).font(.body.monospaced()).textSelection(.enabled) }
                if let agentText = record.agentText { InkFact("Tells the agent") { Text(agentText) } }
                if let userText = record.userText { InkFact("Tells you") { Text(userText) } }
                InkFact("Reaches") {
                    ForEach(record.recipients, id: \.pane) { r in
                        Button { host.open(item.root, r.pane) } label: {
                            Text(reach(r))
                        }
                        .buttonStyle(.plain)
                    }
                }
                InkFact("Watch") { Text(record.id).textSelection(.enabled) }
                if let budget = record.budget {
                    InkFact("Owner") { Text(budget.owner.map { "\($0.member) · \($0.conversation)" } ?? "You") }
                    InkFact("Budget") { Text("\(budget.starts) of \(budget.limit) starts · expires \(Date(timeIntervalSince1970: budget.expires).formatted())") }
                }
                InkFact("State") { Text(record.state.words) }
                if let runner = record.runner { InkFact("Runner") { Text("process \(runner)").monospacedDigit() } }
                InkFact("Log") { Text(record.log).font(.callout.monospaced()).textSelection(.enabled) }
                if let lastError = record.lastError {
                    InkFact("Last stderr") { Text(lastError).font(.callout.monospaced()).foregroundStyle(InkTone.warn.color) }
                }
            }
            if !record.runs.isEmpty {
                InkLog(Self.lines(record), title: record.totalRuns > record.runs.count
                       ? "The last \(record.runs.count) of \(record.totalRuns) runs" : "Runs", filter: false, label: "runs")
                    .frame(height: 200)
                    .inkGroup(padding: 0)
            }
        }
    }

    private func reach(_ r: WatchRecord.Recipient) -> String {
        var words = host.pane(item.root, r.pane)
        if !r.alive { words += " (not running)" }
        if let asked = r.conversation {
            words += r.holds == asked ? ", the conversation that armed it" : ", armed by \(asked.prefix(8)), holds \(r.holds.map { String($0.prefix(8)) } ?? "none") now"
        }
        return words
    }

    /// A run's start, its verdict and each delivery, a line each.
    static func lines(_ record: WatchRecord) -> [InkLogLine] {
        record.runs.enumerated().flatMap { index, run -> [InkLogLine] in
            var lines = [InkLogLine(id: "\(index)s", .event(.init(
                at: Date(timeIntervalSince1970: run.started), level: .debug, verb: "start", source: "command",
                message: "started" + (run.pid.map { ", process \($0)" } ?? ""))))]
            if let verdict = run.verdict {
                let level: LogLevel = switch verdict.kind {
                case .match: .info
                case .deadline: .debug
                case .failed, .notFound, .runaway: .error
                }
                var fields: [InkLogLine.Field] = verdict.exit.map { [.init("exit", "\($0)")] } ?? []
                if let stderr = run.stderr { fields.append(.init("stderr", stderr)) }
                lines.append(InkLogLine(id: "\(index)v", .event(.init(
                    at: Date(timeIntervalSince1970: run.ended ?? run.started), level: level, verb: verdict.kind == .match ? "success" : nil,
                    source: "verdict", message: verdict.words, fields: fields))))
            }
            for (d, delivery) in run.deliveries.enumerated() {
                let message: String = switch delivery.how {
                case .post: "posted to \(delivery.to)'s agent" + (delivery.post.map { " as \($0.prefix(8))" } ?? "")
                case .typed: "typed into \(delivery.to)" + (delivery.typed == true ? ", receipted" : "") + (delivery.why.map { " (\($0))" } ?? "")
                case .told: "told you through Authz"
                case .notDelivered: "not delivered to \(delivery.to): \(delivery.why ?? "")"
                }
                lines.append(InkLogLine(id: "\(index)d\(d)", .event(.init(
                    at: Date(timeIntervalSince1970: delivery.at), level: delivery.how == .notDelivered ? .warn : .info,
                    source: "delivery", message: message))))
            }
            return lines
        }
    }
}

private struct VigilWatchControls: View {
    let item: VigilWatchItem
    let host: VigilWatchHost
    @State private var pending = false
    @State private var failure: String?
    private var record: WatchRecord { item.record }
    private var online: Bool { host.online.contains(item.root) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !online {
                Text("Offline · last update \(host.lastSeen[item.root]?.formatted() ?? "unknown")")
            }
            ForEach(record.incidents ?? []) { incident in
                HStack {
                    Text(incident.reason)
                    if let seen = incident.acknowledged {
                        Text("Acknowledged \(Date(timeIntervalSince1970: seen).formatted())").foregroundStyle(.secondary)
                    } else {
                        Button(incident.kind == .unbound && record.resumable == true ? "Retire without re-arming" : "Acknowledge") { perform(.acknowledge, incident.id) }
                    }
                }
            }
            ForEach(record.results ?? []) { result in
                if result.waiting {
                    WatchDeliveryControls(result: result, item: item, host: host)
                } else {
                    Text("\(result.original) · \(result.state.rawValue) · \(result.decision ?? result.address?.member ?? "") · \(result.resolved.map { Date(timeIntervalSince1970: $0).formatted() } ?? "Awaiting receipt")")
                    Text("Receipt \(result.id)").font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            if record.resumable == true {
                WatchContinuation(item: item, host: host)
            }
            if let id = record.predecessor { Text("Continued from \(id)").textSelection(.enabled) }
            if let id = record.successor { Text("Successor \(id)").textSelection(.enabled) }
            if record.live { Button("Stop watch", role: .destructive) { perform(.stop) } }
            if pending { ProgressView() }
            if let failure { Text(failure).foregroundStyle(InkTone.warn.color) }
        }
        .disabled(!online || pending || record.revision == nil)
    }

    private func perform(_ kind: WatchAction.Kind, _ id: String? = nil) {
        guard let revision = record.revision else { return }
        let action = WatchAction(kind, watch: record.id, revision: revision, item: id)
        failure = nil
        pending = true
        Task {
            defer { pending = false }
            do { _ = try await host.act(item.root, action) }
            catch { failure = String(describing: error) }
        }
    }
}

struct VigilWatchLink: View {
    let incident: String
    @State private var showing = false
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @ObservedObject private var store = VigilWatchStore.shared
    private var host: VigilWatchHost { store.host }
    #else
    @ObservedObject private var store = VigilPhoneWatches.shared
    private var host: VigilWatchHost { store.host() }
    #endif

    var body: some View {
        Button("Review watch", systemImage: "binoculars") { showing = true }
            .sheet(isPresented: $showing) {
                VStack(alignment: .leading) {
                    HStack { Text("Watches").font(.headline); Spacer(); Button("Done") { showing = false } }
                    ScrollView {
                        if let item = VigilWatchList.items(store.boards).first(where: {
                            $0.record.incidents?.contains(where: { $0.id == incident }) == true
                        }) {
                            VigilWatchControls(item: item, host: host)
                            VigilWatchFacts(item: item, host: host)
                        } else { Text("Record unavailable. Check the home Mac or its history.") }
                    }
                }
                .padding()
                #if os(macOS)
                .frame(width: 540, height: 480)
                #endif
            }
    }
}

private struct WatchDeliveryControls: View {
    let result: WatchResult
    let item: VigilWatchItem
    let host: VigilWatchHost
    @State private var target = ""
    @State private var preview: WatchPreview?
    @State private var pending = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("Run \(result.occurrence) → \(result.original)").font(.headline)
            Text("Saved \(Date(timeIntervalSince1970: result.at).formatted()) · expires \(Date(timeIntervalSince1970: result.expires).formatted())")
                .font(.caption)
            if result.state == .parked {
                Button("Wake original agent") { request(.wake) }
            } else if result.state == .unassigned {
                Text("Original recipient unavailable").foregroundStyle(InkTone.warn.color)
            } else {
                Text("Waiting for a unique recipient or an earlier receipt").foregroundStyle(.secondary)
            }
            if let pane = result.newPane {
                Button("Open \(pane)") { host.open(item.root, pane) }
                if result.admitted == true {
                    Button("Review new recipient") { target = pane; request(.preview, pane) }
                } else { Text("Waiting for agent admission") }
            } else if result.spawning == true {
                Button("Check original pane receipt") { request(.receipt) }
            } else if let workspace = item.record.workspace {
                Menu("Start new pane in \(workspace)") {
                    Button("Codex") { request(.spawn, "codex") }
                    Button("Claude") { request(.spawn, "claude") }
                }
            }
            HStack {
                TextField("@role or pane ID", text: $target)
                    .onChange(of: target) { _, _ in preview = nil }
                Button("Review") { request(.preview, target) }.disabled(target.isEmpty)
            }
            if let preview {
                Text("Only this result · \(preview.address.member) in \(preview.address.pane) · \(preview.address.conversation)")
                ScrollView { Text(preview.text).textSelection(.enabled) }.frame(maxHeight: 140)
                Button("Confirm handover") { request(.confirm, target, preview.address) }
            }
            HStack {
                Button("Done elsewhere") { request(.close, "done") }
                Button("Duplicate") { request(.close, "duplicate") }
            }
            if pending { ProgressView() }
            if let failure { Text(failure).foregroundStyle(InkTone.warn.color) }
        }
        .disabled(pending)
        .onChange(of: item.record.revision) { _, _ in preview = nil }
    }

    private func request(_ kind: WatchAction.Kind, _ destination: String? = nil, _ address: WatchAddress? = nil) {
        guard let revision = item.record.revision else { return }
        let action = WatchAction(kind, watch: item.record.id, revision: revision, item: result.id, target: destination, expected: address)
        pending = true
        failure = nil
        Task {
            defer { pending = false }
            do {
                let data = try await host.act(item.root, action)
                if kind == .preview { preview = try JSONDecoder().decode(WatchPreview.self, from: data) }
            } catch { failure = String(describing: error) }
        }
    }
}

private struct WatchContinuation: View {
    let item: VigilWatchItem
    let host: VigilWatchHost
    @State private var target = ""
    @State private var review: WatchPreview?
    @State private var pending = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading) {
            let legacy = item.record.incidents?.contains { $0.kind == .unbound } == true
            Text(legacy ? "Re-arm with an owner" : "Continue future work").font(.headline)
            if let current = item.record.rearmOwner {
                Text("\(current.member) · \(current.pane) · \(current.conversation)")
                Text("New 24-hour limit · \(item.record.feed ? "up to 1,440 starts" : "one run"). Only the displayed owner receives any agent copy. The human copy stays unchanged.")
                Button("Re-arm") { ask(.resume, owner: current, pane: current.pane) }
            } else if legacy {
                Text("No active owner in the original pane. Choose an agent to review.")
            }
            TextField("Owner pane ID or @role", text: $target)
                .onChange(of: target) { _, _ in review = nil }
            if let review {
                Text("\(review.address.member) · \(review.address.pane) · \(review.address.conversation)")
                Text(review.text).textSelection(.enabled)
                Button(legacy ? "Re-arm" : "Approve new feed") { ask(.resume, owner: review.address) }
            } else {
                Button("Review continuation") { ask(.reviewRun) }.disabled(target.isEmpty)
            }
            if let errorText { Text(errorText).foregroundStyle(InkTone.warn.color) }
        }
        .onChange(of: item.record.revision) { _, _ in review = nil }
        .disabled(pending)
    }

    private func ask(_ kind: WatchAction.Kind, owner: WatchAddress? = nil, pane: String? = nil) {
        guard let revision = item.record.revision else { return }
        let action = WatchAction(kind, watch: item.record.id, revision: revision, target: pane ?? target, expected: owner)
        pending = true
        errorText = nil
        Task {
            defer { pending = false }
            do {
                let bytes = try await host.act(item.root, action)
                if kind == .reviewRun { review = try JSONDecoder().decode(WatchPreview.self, from: bytes) }
            } catch { errorText = String(describing: error) }
        }
    }
}
