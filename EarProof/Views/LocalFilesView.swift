import SwiftUI

/// Send FLAC files from a phone or computer (left), see and pick what has arrived (right).
/// Same layout as the pick screen: a panel flush left, the content filling the rest.
struct LocalFilesView: View {
    @Environment(SittingController.self) private var c
    let onDone: () -> Void
    @State private var server = UploadServer()
    @State private var confirmRemoveAll = false
    @FocusState private var doneFocused: Bool

    private let panelWidth: CGFloat = 600
    private let edge: CGFloat = 60

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            sendPanel
                .frame(width: panelWidth)
                .frame(maxHeight: .infinity)
            filesColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .focusSection()
        }
        .ignoresSafeArea()
        .background { PopupBackground() }
        .onExitCommand { onDone() }
        .confirmationDialog("Remove all \(c.local.tracks.count) files?", isPresented: $confirmRemoveAll, titleVisibility: .visible) {
            Button("Remove all", role: .destructive) {
                let ids = Set(c.local.tracks.map(\.id))
                c.selected.removeAll { ids.contains($0.id) }
                c.local.removeAll()
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("They are deleted from this Apple TV. You can send them again any time.") }
        .onAppear {
            server.onFile = { Task { await c.local.reload() } }
            server.start()
            doneFocused = true
        }
        .onDisappear { server.stop() }
    }

    // MARK: left: how to send

    private var sendPanel: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Send files").font(.title2.bold())
            if let a = server.address {
                QRCode(text: a).frame(width: 260, height: 260)
                    .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 16))
                Text(a).font(.callout.monospaced()).lineLimit(1).minimumScaleFactor(0.6)
                Text("Scan with your phone, or type the address in a browser on the same network. The PIN \(server.pin) is part of the address.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let e = server.error {
                Label(e, systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
            } else {
                ProgressView()
            }
            activity
            Spacer(minLength: 0)
            Text("Only lossless FLAC works. The address stops working when you leave this screen.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.leading, 90).padding(.trailing, 40).padding(.vertical, edge)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.black.opacity(0.25))
    }

    /// Uploads in progress, then what happened to the last few.
    @ViewBuilder private var activity: some View {
        let busy = server.inProgress.sorted { $0.key < $1.key }
        if !busy.isEmpty || !server.recent.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(busy, id: \.key) { name, f in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Receiving \(name)").font(.caption).lineLimit(1)
                        ProgressView(value: f)
                    }
                }
                ForEach(server.recent) { r in
                    Label {
                        Text(r.error.map { "\(r.name): \($0)" } ?? r.name).lineLimit(2)
                    } icon: {
                        Image(systemName: r.error == nil ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(r.error == nil ? Color.green : Color.orange)
                    }
                    .font(.caption)
                }
            }
            .padding(.top, 8)
        }
    }

    // MARK: right: your files

    private var filesColumn: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 24) {
                Text("My files").font(.largeTitle.bold())
                if !c.local.tracks.isEmpty { Text("\(c.local.tracks.count)").font(.title2).foregroundStyle(.secondary) }
                Spacer()
                if !c.local.tracks.isEmpty {
                    Button { addAll() } label: { Label(allSelected ? "All in sitting" : "Add all to sitting", systemImage: allSelected ? "checkmark" : "plus").lineLimit(1) }
                        .disabled(allSelected || c.maxReached)
                    Button { confirmRemoveAll = true } label: { Label("Remove all", systemImage: "trash").lineLimit(1) }
                }
                Button { onDone() } label: { Label("Done", systemImage: "checkmark").lineLimit(1) }
                    .focused($doneFocused)
            }
            .focusSection()

            if c.local.tracks.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 80)).foregroundStyle(.secondary)
                    Text("No files yet").font(.title3.bold())
                    Text("Scan the code on the left with your phone, choose FLAC files, and they appear here as they arrive.")
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 80)
            } else {
                Text("Click a file to add it to your sitting or take it out. Files are kept in the app's cache, so tvOS may remove them when storage runs low.")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(spacing: 14) {
                        ForEach(c.local.tracks) { row($0) }
                    }
                    .padding(.vertical, 12)
                }
                .scrollClipDisabled()
            }
        }
        .padding(.leading, 40).padding(.trailing, edge).padding(.top, edge)
    }

    private var allSelected: Bool { c.local.tracks.allSatisfy { c.selected.contains($0) } }

    private func addAll() {
        for t in c.local.tracks where !c.selected.contains(t) && !c.maxReached { c.selected.append(t) }
    }

    private func row(_ t: Track) -> some View {
        let picked = c.selected.contains(t)
        return HStack(spacing: 20) {
            Button { c.toggle(t) } label: {
                HStack(spacing: 20) {
                    AsyncImage(url: t.imageURL) { $0.resizable().scaledToFill() } placeholder: {
                        ZStack { Color.gray.opacity(0.3); Image(systemName: "music.note").foregroundStyle(.secondary) }
                    }
                    .frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.name).font(.headline).lineLimit(1)
                        Text(t.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if let i = c.local.info[t.id] { Text(details(i)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Image(systemName: picked ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title2).foregroundStyle(picked ? Color.green : Color.secondary)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(SongRowStyle())

            Button { c.local.remove(t); c.selected.removeAll { $0.id == t.id } } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("Remove \(t.name)")
        }
    }

    private func details(_ i: TrackInfo) -> String {
        var parts = [String(format: "%.1f kHz", i.sampleRate / 1000)]
        if let b = i.bitDepth { parts.append("\(b)-bit") }
        if i.channels != 2 { parts.append(i.channels == 1 ? "mono" : "\(i.channels) ch") }
        parts.append(String(format: "%d:%02d", Int(i.seconds) / 60, Int(i.seconds) % 60))
        parts.append(String(format: "%.0f MB", Double(i.bytes) / 1e6))
        return "FLAC · " + parts.joined(separator: " · ")
    }
}

/// Opaque backdrop so full-screen pop-ups never show the screen behind them.
/// The same neutral dark grey as the app's main screens (the tvOS default look).
struct PopupBackground: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.20, green: 0.215, blue: 0.24), Color(red: 0.165, green: 0.157, blue: 0.14)],
                       startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
    }
}
