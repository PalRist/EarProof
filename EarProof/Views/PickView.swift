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

struct PickView: View {
    @Environment(SittingController.self) private var c
    @State private var query = ""
    @State private var results: [Track] = []
    @State private var popular: [Track] = []
    @State private var quickN = 10
    @State private var busy = false
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var message: String?
    @State private var preview = PreviewPlayer()
    /// One presentation modifier for all pop-ups; two on the same view can fight each other.
    @State private var active: PickSheet?
    @State private var tagTitle: String?
    @State private var tagTracks: [Track] = []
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
                    ScrollView {
                        VStack(alignment: .leading, spacing: 36) {
                            if let message { Text(message).foregroundStyle(.secondary).padding(.leading, gutter) }
                            if searching { HStack { ProgressView(); Text("Searching…") }.padding(.leading, gutter) }
                            if !results.isEmpty { shelf("Results for “\(query)”", results) }
                            if let tagTitle { shelf(tagTitle, tagTracks) }
                            if !c.local.tracks.isEmpty { shelf("My files", c.local.tracks) }
                            shelf(JamendoClient.playlistTitle, popular)
                            if !c.selected.isEmpty { shelf("Selected (\(c.selected.count))", c.selected, preview: false) }
                        }
                        .padding(.bottom, edge)
                    }
                    .scrollClipDisabled()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .ignoresSafeArea()
            .task { await loadPopular() }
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
            guard let id, let url = (results + tagTracks + c.local.tracks + popular + c.selected).first(where: { $0.id == id })?.previewURL else { return }
            previewTask = Task {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { preview.play(url) }
            }
        }
    }

    private let barHeight: CGFloat = 56
    /// Width of the sitting panel (it starts at the screen edge) and the gap before the shelves.
    private let panelWidth: CGFloat = 600
    private let gutter: CGFloat = 40
    /// Breathing room kept for content that must stay readable at the screen edge.
    private let edge: CGFloat = 60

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
                ForEach([5, 10, 15, 20, 30, 50, 75, 100, 150, 200], id: \.self) { n in
                    Button("\(n) songs") { guard !busy else { return }; quickN = n; Task { await quickPick() } }
                }
            } label: { wide("Quick pick", "wand.and.stars") }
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

    /// Right: search and browse controls.
    private var browseBar: some View {
        HStack(spacing: 24) {
            TextField("Search Jamendo", text: $query)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { runSearch(immediately: true) }
                .onChange(of: query) { _, _ in runSearch(immediately: false) }
                .frame(minHeight: barHeight)
            Menu {
                Menu("Genres") { ForEach(Browse.genres, id: \.self) { g in Button(g) { guard !busy else { return }; Task { await loadTag(g) } } } }
                Menu("Moods") { ForEach(Browse.moods, id: \.self) { m in Button(m) { guard !busy else { return }; Task { await loadTag(m) } } } }
                if tagTitle != nil { Button("Hide genre/mood shelf") { tagTitle = nil; tagTracks = [] } }
            } label: { Label("Genres & moods", systemImage: "square.grid.2x2").lineLimit(1).frame(minHeight: barHeight) }
            if busy { ProgressView() }
            Button { active = .settings } label: { Label("Settings", systemImage: "gearshape").lineLimit(1).frame(minHeight: barHeight) }
        }
    }

    private func shelf(_ title: String, _ tracks: [Track], preview: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.bold()).padding(.leading, gutter)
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

    private func loadTag(_ name: String) async {
        guard let client = c.client else { return }
        busy = true; message = nil; defer { busy = false }
        do {
            tagTracks = try await client.tagged(Browse.tag(name))
            tagTitle = name
            if tagTracks.isEmpty { message = "No FLAC tracks found for \(name)." }
        } catch { message = error.localizedDescription }
    }

    private func loadPopular() async {
        guard popular.isEmpty, let client = c.client else { return }
        busy = true; defer { busy = false }
        do { popular = try await client.featured() } catch { message = error.localizedDescription }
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

    private func quickPick() async {
        guard let client = c.client else { return }
        busy = true; defer { busy = false }
        message = nil
        do {
            c.selected = try await client.quickPick(quickN)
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
