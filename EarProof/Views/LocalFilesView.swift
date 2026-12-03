import SwiftUI

/// Shows how to send FLAC files from a phone or computer, and lists what has arrived.
struct LocalFilesView: View {
    @Environment(SittingController.self) private var c
    let onDone: () -> Void
    @State private var server = UploadServer()

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            // Full-width focus section: reachable from anywhere below by pressing up.
            HStack {
                Text("My files").font(.largeTitle.bold())
                Spacer()
                Button { onDone() } label: { Label("Done", systemImage: "checkmark") }
            }
            .focusSection()

            HStack(alignment: .top, spacing: 70) {
                VStack(spacing: 18) {
                    if let a = server.address {
                        QRCode(text: a).frame(width: 300, height: 300)
                        Text(a).font(.callout.monospaced())
                        Text("PIN \(server.pin) (already in the address)").font(.caption).foregroundStyle(.secondary)
                    } else if let e = server.error {
                        Text(e).foregroundStyle(.orange)
                    } else { ProgressView() }
                }
                .frame(width: 420)

                VStack(alignment: .leading, spacing: 20) {
                    Text("Add your own FLAC files").font(.title2.bold())
                    Text("1. Put your phone or computer on the same network as this Apple TV.\n2. Scan the code or type the address in a browser.\n3. Choose FLAC files. They appear below and in “My files”.")
                        .foregroundStyle(.secondary)
                    Text("The address works only while this screen is open. Files are kept in the app's cache, so tvOS may remove them when storage runs low.")
                        .font(.caption).foregroundStyle(.secondary)
                    if c.local.tracks.isEmpty {
                        Text("No files yet").foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                          VStack(spacing: 12) {
                            ForEach(c.local.tracks) { t in
                            HStack {
                                VStack(alignment: .leading) { Text(t.name).font(.headline).lineLimit(1); Text(t.artist).font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                Button("Remove", role: .destructive) { c.local.remove(t); c.selected.removeAll { $0.id == t.id } }
                            }
                            }
                          }
                        }
                    }
                }
            }
            .focusSection()
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { PopupBackground() }
        .onExitCommand { onDone() }
        .onAppear {
            server.onFile = { Task { await c.local.reload() } }
            server.start()
        }
        .onDisappear { server.stop() }
    }
}

/// Opaque backdrop so full-screen pop-ups never show the screen behind them.
struct PopupBackground: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.18, green: 0.09, blue: 0.40), Color(red: 0.08, green: 0.07, blue: 0.22)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .ignoresSafeArea()
    }
}
