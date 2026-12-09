import SwiftUI
import VigilWire

struct PaneUsageRow: View {
    let usage: ProviderUsage
    @State private var expanded = false

    private var title: String {
        guard usage.latestError != nil else { return "Usage" }
        return usage.lastRead == nil ? "Usage unavailable" : "Usage stale"
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 2) {
                if let error = usage.latestError {
                    let attempted = usage.attemptedAt.formatted(date: .abbreviated, time: .standard)
                    Text(verbatim: "Refresh failed " + attempted + " · " + error)
                }
                if let read = usage.lastRead {
                    HStack(spacing: 3) {
                        Text("Last read")
                        Text(read.readAt, style: .relative)
                        Text("ago")
                    }
                    .help(read.readAt.formatted(date: .abbreviated, time: .standard))
                }
                ForEach(Array(usage.lines.enumerated()), id: \.offset) { line in
                    Text(verbatim: line.element)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(title + (usage.summary.map { " · " + $0 } ?? ""), systemImage: "gauge.with.dots.needle.67percent")
                .lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
