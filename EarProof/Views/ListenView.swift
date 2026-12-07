import SwiftUI

/// One column per version (A–D): the tile picks what you hear, the button under it sets your ranking.
/// Ranking never changes the sound and listening never changes a rank.
struct ListenView: View {
    @Environment(SittingController.self) private var c
    @FocusState private var focus: Int?     // 0...3 = A...D
    @FocusState private var nextFocused: Bool
    @State private var confirmExit = false
    private let letters = ["A", "B", "C", "D"]

    var body: some View {
        let t = c.trial
        let artwork = c.tracks.indices.contains(c.index) ? c.tracks[c.index].imageURL : nil
        HStack(alignment: .top, spacing: 60) {
            // Left: scrolls on its own, so the analyser never pushes the right side around.
            ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 16) {
                if c.showNerd {
                    NerdPanel(slot: c.engine.selectedSlot, letters: letters)
                        .frame(width: 420)
                } else {
                    AsyncImage(url: artwork) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.3) }
                        .frame(width: 420, height: 420).clipShape(RoundedRectangle(cornerRadius: 20))
                }
                Text("Song \(c.index + 1) of \(c.trials.count)").font(.headline).foregroundStyle(.secondary)
                Text(t.song.title).font(.title2.bold()).lineLimit(2)
                Text(t.song.artist).foregroundStyle(.secondary)
                Text(t.song.licence).font(.caption).foregroundStyle(.secondary)
                if c.index + 1 < c.trials.count {
                    Label(c.nextIsReady ? "Next song ready" : "Preparing next song…",
                          systemImage: c.nextIsReady ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            }
            .scrollClipDisabled()
            .frame(width: 420)
            .frame(maxHeight: .infinity)
            .focusSection()

            VStack(alignment: .leading, spacing: 36) {
                playBar.focusSection()

                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 28) {
                    Text("Compare and rank").font(.title3.bold())
                    Text("Move onto a letter to hear that version. Under each letter, click to say which quality you think it is; this never changes the sound. One of the four is the lossless original.")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 44) { ForEach(0..<4, id: \.self) { column($0) } }.padding(.top, 12)
                }
                .focusSection()      // pressing right from the analyser lands on A–D

                Spacer(minLength: 0)

                // Two short rows so every label fits, even with the analyser open.
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 24) {
                        Button { c.toggleNerd() } label: {
                            Label(c.showNerd ? "Hide analyser" : "Analyser", systemImage: "waveform.path.ecg").lineLimit(1)
                        }
                        if c.showNerd && !c.showDetails {
                            Button { c.revealDetails() } label: { Label("Reveal encoding", systemImage: "eye").lineLimit(1) }
                        }
                    }
                    .focusSection()
                    HStack(spacing: 24) {
                        Button { confirmExit = true } label: { Label("Exit", systemImage: "xmark.circle").lineLimit(1) }
                        Button { c.previous() } label: { Label("Previous", systemImage: "chevron.left").lineLimit(1) }
                            .disabled(!c.hasPrevious)
                        Button { c.skip() } label: { Label("Skip", systemImage: "forward.end").lineLimit(1) }
                        Button { c.next() } label: {
                            Label {
                                Text(c.index + 1 < c.trials.count ? "Next" : "Finish")
                            } icon: {
                                // Spinner while the following song is still being prepared in the background.
                                if c.index + 1 < c.trials.count && !c.nextIsReady {
                                    ProgressView()
                                } else if c.index + 1 < c.trials.count {
                                    Image(systemName: "chevron.right")
                                } else {
                                    Image(systemName: "flag.checkered")
                                }
                            }.lineLimit(1)
                        }
                            .disabled(!c.canNext)
                            .focused($nextFocused)
                    }
                    // Own focus section: moving down from Analyser lands on the nearest enabled button
                    // (e.g. Skip when Previous is disabled) instead of finding nothing straight below.
                    .focusSection()
                }
                .fixedSize(horizontal: false, vertical: true)
                .focusSection()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(60)
        .onPlayPauseCommand { c.engine.togglePlay() }
        .onExitCommand { confirmExit = true }       // Menu button
        .confirmationDialog("Exit this session?", isPresented: $confirmExit, titleVisibility: .visible) {
            Button("Show results so far") { c.finish() }
            Button("Discard session", role: .destructive) { c.discardSession() }
            Button("Keep listening", role: .cancel) {}
        } message: { Text("Songs you have already ranked can still be scored.") }
        .onChange(of: focus) { _, new in
            // Only listen tiles switch the version; everything else leaves it alone.
            if let new { c.focused(slot: new) }
        }
        .onAppear { focus = c.focusSlot }
        // New song while this view stays on screen (next song already prepared): put the cursor on A.
        .onChange(of: c.index) { _, _ in
            Task { @MainActor in focus = nil; try? await Task.sleep(for: .milliseconds(50)); focus = 0 }
        }
    }

    /// Transport controls sit with the progress bar.
    private var playBar: some View {
        HStack(spacing: 20) {
            Button { c.engine.restart() } label: { Image(systemName: "backward.end.fill") }
            Button { c.engine.seek(by: -15) } label: { Image(systemName: "gobackward.15") }
            Button { c.engine.togglePlay() } label: { Image(systemName: c.engine.isPlaying ? "pause.fill" : "play.fill") }
            Button { c.engine.seek(by: 15) } label: { Image(systemName: "goforward.15") }
            PlaybackProgress()
        }
        .buttonStyle(.bordered)
        .labelStyle(.iconOnly)
    }

    /// One column per version: listen tile on top, rank button underneath.
    private func column(_ slot: Int) -> some View {
        let playing = c.engine.selectedSlot == slot
        let label = c.trial.labels[slot]
        return VStack(spacing: 28) {
            Button { c.focused(slot: slot) } label: {
                VStack(spacing: 8) {
                    Text(letters[slot]).font(.system(size: 56, weight: .bold))
                    Image(systemName: playing ? "speaker.wave.3.fill" : "speaker.slash.fill")
                        .font(.title3)
                        .symbolEffect(.variableColor.iterative, isActive: playing && c.engine.isPlaying)
                        .foregroundStyle(playing ? Color.green : Color.secondary.opacity(0.5))
                }
                .frame(width: 190, height: 150)
            }
            .buttonStyle(.card)
            .focused($focus, equals: slot)

            Button {
                let wasRanked = c.trial.isLabelled
                c.cycleLabel(tile: slot)
                // The last rank just completed the set: move the cursor to Next.
                if !wasRanked && c.trial.isLabelled {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(100))   // let Next become enabled first
                        nextFocused = true
                    }
                }
            } label: {
                Text(label?.title ?? "Rank")
                    .font(.callout.weight(label == nil ? .regular : .bold))
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .foregroundStyle(label == nil ? .secondary : .primary)
                    .frame(width: 150, height: 56)
            }
            .buttonStyle(.bordered)
        }
    }

}

/// Position, bar and length. Redraws itself four times a second; the rest of the Listen screen
/// only redraws when something on it changes.
private struct PlaybackProgress: View {
    @Environment(SittingController.self) private var c

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let position = c.engine.position, duration = c.engine.duration
            HStack(spacing: 20) {
                Text(fmt(position)).font(.callout.monospacedDigit()).frame(width: 70, alignment: .trailing)
                ProgressView(value: min(position, max(duration, 1)), total: max(duration, 1))
                Text(fmt(duration)).font(.callout.monospacedDigit()).frame(width: 70, alignment: .leading)
            }
        }
    }

    private func fmt(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

/// Live proof that the sound changes, for the curious.
/// The first part is blind: measurements of the audio coming out, never which quality a tile is.
/// Encoding details sit behind an explicit reveal, which is noted on the results.
struct NerdPanel: View {
    @Environment(SittingController.self) private var c
    let slot: Int
    let letters: [String]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let s = c.engine.analyzer.snapshot
            VStack(alignment: .leading, spacing: 6) {
                Text("Analyser · hearing \(letters[slot])").font(.headline)
                Canvas { ctx, size in
                    let n = s.bands.count
                    let w = size.width / CGFloat(n)
                    for (i, db) in s.bands.enumerated() {
                        let h = CGFloat((db - SpectrumAnalyzer.floorDB) / -SpectrumAnalyzer.floorDB) * size.height
                        ctx.fill(Path(CGRect(x: CGFloat(i) * w + 1, y: size.height - h, width: w - 2, height: h)), with: .color(.green.opacity(0.85)))
                    }
                }
                .frame(height: 100)
                .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                HStack { Text("40 Hz"); Spacer(); Text("1 kHz"); Spacer(); Text(String(format: "%.0f kHz", min(22, c.engine.outputSampleRate / 2000))) }
                    .font(.caption2).foregroundStyle(.secondary)

                block {
                    section("Signal")
                    row("Peak", String(format: "%.1f dBFS", s.peakDB))
                    row("RMS", String(format: "%.1f dBFS", s.rmsDB))
                }
                block {
                    section("Playback")
                    row("Position", String(format: "%.1f s", c.engine.position))
                    row("Length", String(format: "%.1f s", c.engine.duration))
                    row("Engine", "4 nodes, 32-bit float")
                    row("Switching", "instant cut")
                    row("Level matching", "BS.1770 loudness")
                    row("Switches", "\(c.trial.switches)")
                    row("Output", c.outputRoute)
                    row("Output rate", "\(Int(c.engine.outputSampleRate)) Hz")
                }
                if let src = c.current?.sourceInfo {
                    block {
                        section("Source file")
                        row("Codec", src.codec)
                        row("Sample rate", "\(Int(src.sampleRate)) Hz")
                        row("Bit depth", src.bitDepth.map { "\($0)-bit" } ?? "n/a")
                        row("Channels", "\(src.channels)")
                        row("Bitrate", String(format: "%.0f kbps", src.kbps))
                        row("Size", String(format: "%.1f MB", Double(src.bytes) / 1e6))
                    }
                }

                details(s)
            }
            .padding(16)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 20))
        }
    }

    /// Revealed on request only. The measured bandwidth lives here too: a cut-off near 16 kHz
    /// gives a 128 kbps version away by sight.
    @ViewBuilder private func details(_ s: SpectrumAnalyzer.Snapshot) -> some View {
        if c.showDetails, let song = c.current, let info = song.info[c.trial.mapping[slot]] {
            block {
                section("Encoding of \(letters[slot]) (revealed)")
                row("Energy up to", String(format: "%.1f kHz", s.bandwidthHz / 1000))
                row("Codec", info.codec)
                row("Container", info.container)
                row("Bitrate", String(format: "%.1f kbps", info.kbps))
                row("Sample rate", "\(Int(info.sampleRate)) Hz")
                row("Channels", "\(info.channels)")
                if c.trial.mapping[slot] != .lossless { row("Mode", "constant bitrate") }
                row("Size", String(format: "%.2f MB", Double(info.bytes) / 1e6))
                row("Duration", String(format: "%.0f s", info.seconds))
            }
        }
    }

    /// A few big focus stops (not one per row), so scrolling the panel takes few presses.
    private func block<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) { content() }
            .font(.caption2)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusable()
    }

    private func section(_ t: String) -> some View {
        Text(t.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(.secondary).padding(.top, 4)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(.secondary); Spacer(); Text(v).lineLimit(1).minimumScaleFactor(0.6) }
    }
}
