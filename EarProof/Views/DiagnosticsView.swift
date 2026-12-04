import SwiftUI

/// Recent app events, newest at the bottom. Stays on this Apple TV; nothing is sent anywhere.
struct DiagnosticsView: View {
    @State private var lines: [String] = Diag.recent

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if lines.isEmpty { Text("Nothing logged yet.").foregroundStyle(.secondary) }
                    ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                        Text(line)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(line.contains("ERROR") ? Color.orange : Color.primary)
                            .focusable()            // lets the remote scroll the list
                            .id(i)
                    }
                }
                .padding(.horizontal, 60)
            }
            .onAppear { if let last = lines.indices.last { proxy.scrollTo(last, anchor: .bottom) } }
        }
        .navigationTitle("Diagnostics")
        .toolbar {
            ToolbarItem {
                Button("Clear") { Diag.clear(); lines = [] }.disabled(lines.isEmpty)
            }
        }
    }
}
