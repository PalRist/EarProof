import SwiftUI

struct SettingsView: View {
    @Environment(SittingController.self) private var c
    let onDone: () -> Void
    @State private var id = ""
    @State private var secret = ""
    @State private var status: String?
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Client ID", text: $id)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    SecureField("Client secret", text: $secret)
                    Button(testing ? "Testing…" : "Test and save") { Task { await save() } }
                        .disabled(testing || (id.trimmingCharacters(in: .whitespaces).isEmpty && secret.isEmpty))
                    Button("Use built-in ID", role: .destructive) {
                        c.settings.setClientID(nil); c.settings.setClientSecret(nil)
                        id = ""; secret = ""; status = "Using the built-in client ID."
                    }
                    .disabled(c.settings.clientID == nil && c.settings.clientSecret == nil)
                    if let status { Text(status).foregroundStyle(.secondary) }
                } header: {
                    Text("Jamendo")
                } footer: {
                    Text(c.settings.clientID == nil
                         ? "Using the built-in client ID. Enter your own to use your own request quota."
                         : "Using your own client ID.")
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
            .onAppear {
                id = c.settings.clientID ?? ""
                secret = c.settings.clientSecret ?? ""
            }
        }
    }

    private func save() async {
        testing = true; defer { testing = false }
        let cand = id.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !cand.isEmpty { try await JamendoClient(clientID: cand).test(); c.settings.setClientID(cand) }
            c.settings.setClientSecret(secret)
            status = "Saved."
        } catch { status = error.localizedDescription }
    }
}
