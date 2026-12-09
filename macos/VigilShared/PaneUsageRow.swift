import SwiftUI
import VigilWire

struct PaneUsageRow: View {
    let usage: ProviderUsage
    @State private var expanded = false

    var body: some View {
        if let summary = usage.summary {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(usage.lines.enumerated()), id: \.offset) { line in
                        Text(verbatim: line.element)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("Usage · \(summary)", systemImage: "gauge.with.dots.needle.67percent")
                    .lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}
