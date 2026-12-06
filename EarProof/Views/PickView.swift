import SwiftUI
import AVFoundation

@MainActor @Observable
final class PreviewPlayer {
    private var player: AVPlayer?
    func play(_ url: URL) {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        player = AVPlayer(url: url); player?.play()
    }
    func stop() { player?.pause(); player = nil }
}

enum PickSheet: String, Identifiable {
    case settings, local
    var id: String { rawValue }
}

/// Songs per shelf, loaded once per visit and only when the shelf scrolls into view
/// (Jamendo responses are also cached on disk for 24 h).
@MainActor @Observable
final class ShelfStore {
    private(set) var tracks: [String: [Track]] = [:]
    private(set) var failed: [String: String] = [:]
    private var loading: Set<String> = []

    func isLoaded(_ shelf: Shelf) -> Bool { tracks[shelf.id] != nil || failed[shelf.id] != nil }

    func load(_ shelf: Shelf, client: JamendoClient?) async {
        guard let client, !isLoaded(shelf), !loading.contains(shelf.id) else { return }
        loading.insert(shelf.id); defer { loading.remove(shelf.id) }
        do {
            switch shelf.source {
            case .history(let h): tracks[shelf.id] = try await client.tracks(ids: HistoryStore.songIDs(h))
            case .local: return
            default: tracks[shelf.id] = try await client.tracks(for: shelf.source)
            }
        } catch { failed[shelf.id] = error.localizedDescription }
    }

    var all: [Track] { tracks.values.flatMap { $0 } }
}

struct PickView: View {
    @Environment(SittingController.self) private var c
    @State private var query = ""
    @State private var results: [Track] = []
    @State private var tab: BrowseTab = .forYou
    @State private var store = ShelfStore()
    @State private var playlistQuery = ""
    @State private var playlists: [JamendoClient.PlaylistInfo] = []
    @State private var openPlaylists: [Shelf] = []
    @State private var busy = false
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var message: String?
    @State private var preview = PreviewPlayer()
    /// One presentation modifier for all pop-ups; two on the same view can fight each other.
    @State private var active: PickSheet?
    @FocusState private var focused: String?
    @State private var previewTask: Task<Void, Never>?

    var body: some View {
        @Bindable var c = c
        NavigationStack {
            // Full screen, no margins: the panel is flush left, the shelves fill the rest
            // and are clipped at the panel's edge (they never scroll over it).
            HStack(alignment: .top, spacing: 0) {
                sittingPanel
                    .frame(width: panelWidth)
                    .frame(maxHeight: .infinity)
                    .focusSection()

                VStack(alignment: .leading, spacing: 20) {
                    browseBar
                        .padding(.leading, gutter).padding(.trailing, edge).padding(.top, edge)
                        .focusSection()
                    Picker("Browse", selection: $tab) {
                        ForEach(BrowseTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.leading, gutter).padding(.trailing, edge)
                    .focusSection()
                    ScrollView {
                        // Lazy: a shelf asks Jamendo for its songs only when it comes into view.
                        LazyVStack(alignment: .leading, spacing: 36) {
                            if let message { Text(message).foregroundStyle(.secondary).padding(.leading, gutter) }
                            if searching { HStack { ProgressView(); Text("Searching…") }.padding(.leading, gutter) }
                            if !results.isEmpty { shelf("Results for “\(query)”", results) }
                            if let blurb = tab.blurb {
                                Text(blurb).font(.callout).foregroundStyle(.secondary).padding(.leading, gutter).padding(.trailing, edge)
                            }
                            if tab == .mine { mineExtras }
                            ForEach(shelves) { remoteShelf($0) }
                        }
                        .padding(.bottom, edge)
                    }
                    .scrollClipDisabled()
                    .id(tab)     // each tab starts at the top
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .ignoresSafeArea()
            .task { await c.local.reload() }
            .fullScreenCover(item: $active, onDismiss: { Task { await c.local.reload() } }) { sheet in
                switch sheet {
                case .settings: SettingsView(onDone: { active = nil })
                case .local: LocalFilesView(onDone: { active = nil })
                }
            }
            .alert("Bluetooth output", isPresented: $c.showBluetoothWarning) {
                Button("Start anyway") { c.start(c.selected) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Audio is re-encoded over Bluetooth, which can hide differences. HDMI or a wired output is better.") }
        }
        .onChange(of: focused) { _, id in
            previewTask?.cancel(); preview.stop()
            guard let id, let url = (results + store.all + c.local.tracks + c.selected).first(where: { $0.id == id })?.previewURL else { return }
            previewTask = Task {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { preview.play(url) }
            }
        }
    }

    private var shelves: [Shelf] { tab == .mine ? openPlaylists + tab.shelves : tab.shelves }

    private let barHeight: CGFloat = 56
    /// Width of the sitting panel (it starts at the screen edge) and the gap before the shelves.
    private let panelWidth: CGFloat = 600
    private let gutter: CGFloat = 40
    /// Breathing room kept for content that must stay readable at the screen edge.
    private let edge: CGFloat = 60
    /// Songs one "Add" press puts in the sitting.
    private let addCount = 10

    /// Full-width, single-line label so no button text is ever cut off.
    private func wide(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon).lineLimit(1).frame(maxWidth: .infinity, minHeight: barHeight)
    }

    /// Left: your sitting and everything you do with it.
    private var sittingPanel: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Your sitting").font(.title2.bold())
            Text("\(c.selected.count)").font(.system(size: 130, weight: .bold)).monospacedDigit()
            Text(c.selected.count == 1 ? "song selected" : "songs selected").foregroundStyle(.secondary)
            if c.maxReached { Text("200 songs selected. That's the maximum.").font(.callout).foregroundStyle(.orange) }

            Menu {
                Section("Random songs from \(quickPickSourceName)") {
                    ForEach([5, 10, 15, 20, 30, 50, 75, 100, 150, 200], id: \.self) { n in
                        Button("\(n) songs") { guard !busy else { return }; Task { await quickPick(n) } }
                    }
                }
            } label: { wide(busy ? "Picking…" : "Quick pick", "wand.and.stars") }
            // Not .disabled(busy): flipping a Menu's state while it closes makes UIKit log a warning.

            Button { active = .local } label: { wide("Add my files", "plus.circle") }
            Button { c.selected = [] } label: { wide("Clear selection", "xmark.circle") }
                .disabled(c.selected.isEmpty)

            Spacer(minLength: 0)

            Button { preview.stop(); c.requestStart() } label: { wide("Start listening", "play.fill") }
                .disabled(c.selected.isEmpty)
        }
        .padding(.leading, 90).padding(.trailing, 40)
        .padding(.vertical, edge)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.black.opacity(0.25))
    }

    /// Right: search and settings.
    private var browseBar: some View {
        HStack(spacing: 24) {
            TextField("Search Jamendo", text: $query)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { runSearch(immediately: true) }
                .onChange(of: query) { _, _ in runSearch(immediately: false) }
                .frame(minHeight: barHeight)
            if busy { ProgressView() }
            Button { active = .settings } label: { Label("Settings", systemImage: "gearshape").lineLimit(1).frame(minHeight: barHeight) }
        }
    }

    /// Mine tab: the current selection and a Jamendo playlist finder.
    @ViewBuilder private var mineExtras: some View {
        if !c.selected.isEmpty { shelf("Selected (\(c.selected.count))", c.selected, addButton: false) }
        VStack(alignment: .leading, spacing: 16) {
            Text("Jamendo playlists").font(.title3.bold())
            TextField("Find a playlist by name", text: $playlistQuery)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { Task { await findPlaylists() } }
                .frame(maxWidth: 700, minHeight: barHeight)
            if !playlists.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 20) {
                        ForEach(playlists) { p in
                            Button { openPlaylist(p) } label: { Label(p.name, systemImage: "music.note.list").lineLimit(1) }
                        }
                    }.padding(.vertical, 16)
                }
                .scrollClipDisabled()
            }
        }
        .padding(.leading, gutter).padding(.trailing, edge)
        .focusSection()
    }

    /// A shelf whose songs come from Jamendo or your history; loads when it appears.
    @ViewBuilder private func remoteShelf(_ s: Shelf) -> some View {
        if case .local = s.source {
            if c.local.tracks.isEmpty {
                Text("No files yet. Use “Add my files” on the left to send FLAC files from your phone or computer.")
                    .foregroundStyle(.secondary).padding(.leading, gutter).padding(.trailing, edge)
            } else { shelf(s.title, c.local.tracks) }
        } else if let tracks = store.tracks[s.id] {
            if !tracks.isEmpty { shelf(s.title, tracks) }
            else if case .history = s.source { EmptyView() }     // nothing to show yet: no shelf at all
            else { placeholder(s.title, "No FLAC tracks found.") }
        } else if let err = store.failed[s.id] {
            placeholder(s.title, err)
        } else {
            placeholder(s.title, nil)
                .task { await store.load(s, client: c.client) }
        }
    }

    /// Same height as a loaded shelf, so the page doesn't jump as shelves fill in.
    private func placeholder(_ title: String, _ note: String?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.bold())
            HStack(spacing: 16) {
                if let note { Text(note).foregroundStyle(.secondary) } else { ProgressView(); Text("Loading…").foregroundStyle(.secondary) }
            }
            .frame(height: 360, alignment: .center)
        }
        .padding(.leading, gutter)
    }

    private func shelf(_ title: String, _ tracks: [Track], addButton: Bool = true) -> some View {
        let batch = Array(tracks.prefix(addCount))
        let allIn = batch.allSatisfy { c.selected.contains($0) }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 24) {
                Text(title).font(.title3.bold())
                if addButton {
                    Button { add(batch) } label: {
                        Label(allIn ? "Added" : (tracks.count <= addCount ? "Add all" : "Add \(addCount)"),
                              systemImage: allIn ? "checkmark" : "plus")
                            .font(.callout).lineLimit(1)
                    }
                    .disabled(allIn || c.maxReached)
                }
            }
            .padding(.leading, gutter)
            .focusSection()
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 36) {
                    ForEach(tracks) { t in
                        TrackTile(track: t, selected: c.selected.contains(t)) { c.toggle(t) }
                            .focused($focused, equals: t.id)
                    }
                }.padding(.vertical, 24)
            }
            // The scroll view ends at the panel, so tiles are clipped there.
            .contentMargins(.leading, gutter, for: .scrollContent)
            .contentMargins(.trailing, edge, for: .scrollContent)
        }
    }

    private func add(_ tracks: [Track]) {
        for t in tracks where !c.selected.contains(t) && !c.maxReached { c.selected.append(t) }
    }

    private func openPlaylist(_ p: JamendoClient.PlaylistInfo) {
        let shelf = Shelf(title: "Playlist: \(p.name)", source: .playlist(p.id))
        openPlaylists.removeAll { $0 == shelf }
        openPlaylists.insert(shelf, at: 0)
    }

    private func findPlaylists() async {
        let q = playlistQuery.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let client = c.client else { playlists = []; return }
        busy = true; message = nil; defer { busy = false }
        do {
            playlists = try await client.findPlaylists(q)
            if playlists.isEmpty { message = "No playlists named “\(q)”." }
        } catch { message = error.localizedDescription }
    }

    /// Search as you type (after a short pause), or straight away on Return.
    private func runSearch(immediately: Bool) {
        searchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { results = []; message = nil; searching = false; return }
        searchTask = Task {
            if !immediately { try? await Task.sleep(for: .milliseconds(700)) }
            guard !Task.isCancelled, let client = c.client else { return }
            searching = true; message = nil
            defer { if !Task.isCancelled { searching = false } }
            do {
                let found = try await client.search(q)
                guard !Task.isCancelled else { return }
                results = found
                if found.isEmpty { message = "No FLAC tracks found for “\(q)”." }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    /// Quick pick draws from the open tab's Jamendo shelves (Fresh & New on tabs without any).
    private var quickPickSourceName: String { tab.quickPickSources.isEmpty ? JamendoClient.playlistTitle : tab.rawValue }

    private func quickPick(_ n: Int) async {
        guard let client = c.client else { return }
        busy = true; defer { busy = false }
        message = nil
        let sources = tab.quickPickSources
        do {
            if sources.isEmpty {
                c.selected = try await client.quickPick(n)
            } else {
                let picked = await client.quickPick(n, from: sources)
                if picked.isEmpty { message = "No FLAC tracks found"; return }
                c.selected = picked
                if picked.count < n { message = "Only \(picked.count) FLAC tracks found" }
            }
        } catch JamendoError.shortFill(let n) {
            message = "Only \(n) FLAC tracks found"
            if let all = try? await client.featured() { c.selected = Array(all.prefix(n)) }
        } catch { message = error.localizedDescription }
    }
}

struct TrackTile: View {
    let track: Track
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                AsyncImage(url: track.imageURL) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.3) }
                    .frame(width: 240, height: 240).clipped()
                    .overlay(alignment: .topTrailing) {
                        if selected { Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green).padding(8) }
                    }
                Text(track.name).font(.callout.bold()).lineLimit(1)
                Text(track.artist).font(.caption).lineLimit(1)
                Text(track.licence).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 240)
        }
        .buttonStyle(.card)
    }
}
