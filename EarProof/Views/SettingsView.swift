import SwiftUI

struct SettingsView: View {
    @Environment(SittingController.self) private var c
    let onDone: () -> Void
    @State private var id = ""
    @State private var status: String?
    @State private var testing = false
    @State private var downloads: Int64?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Client ID", text: $id)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button(testing ? "Testing…" : "Test and save") { Task { await save() } }
                        .disabled(testing || id.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Use built-in ID", role: .destructive) {
                        c.settings.setClientID(nil)
                        id = ""; status = "Using the built-in client ID."
                    }
                    .disabled(c.settings.clientID == nil)
                    if let status { Text(status).foregroundStyle(.secondary) }
                } header: {
                    Text("Jamendo")
                } footer: {
                    Text(c.settings.clientID == nil
                         ? "Using the built-in client ID. Enter your own to use your own request quota."
                         : "Using your own client ID.")
                }
                Section {
                    LabeledContent("Kept downloads", value: downloads.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                    Button("Delete kept downloads", role: .destructive) {
                        SongPreparer.clearDownloads()
                        downloads = 0
                    }
                    .disabled(downloads == 0)
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Songs you have listened to stay on this Apple TV, so a new sitting with them starts without downloading again. tvOS may also remove them when storage runs low.")
                }
                Section {
                    NavigationLink("Diagnostics log") { DiagnosticsView() }
                } footer: {
                    Text("Recent events (stages, timings, errors) to help find problems. Stays on this Apple TV.")
                }
                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    Text("Music comes from Jamendo and is licensed under Creative Commons. The artist and licence of each song are shown when you pick it and in your results.")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("MP3 encoding by LAME 3.100 (lame.sourceforge.io), licensed under the GNU LGPL. Source is included with EarProof's public code on GitHub.")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("EarProof has no account, no ads and no analytics. Your results stay on this Apple TV and in your own iCloud.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .onExitCommand { onDone() }
            .background { PopupBackground() }
            .onAppear { id = c.settings.clientID ?? "" }
            .task { downloads = await Task.detached { SongPreparer.downloadsSize() }.value }
        }
    }

    private func save() async {
        testing = true; defer { testing = false }
        let cand = id.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !cand.isEmpty { try await JamendoClient(clientID: cand).test(); c.settings.setClientID(cand) }
            status = "Saved."
        } catch { status = error.localizedDescription }
    }
}
