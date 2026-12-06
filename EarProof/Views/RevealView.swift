import SwiftUI

struct RevealView: View {
    @Environment(SittingController.self) private var c
    @State private var detail: SongTrial?
    @FocusState private var focus: RevealFocus?
    @State private var lastRow: String?

    private enum RevealFocus: Hashable { case sameSongs, newSitting, song(String) }

    var body: some View {
        if let sitting = c.finished {
            let stats = SittingStats(ranked: sitting.ranked)
            ScrollView {
                VStack(alignment: .leading, spacing: 50) {
                    HStack(alignment: .top, spacing: 70) {
                        // Left: verdict
                        VStack(spacing: 28) {
                            Gauge(score: stats.score, threshold: stats.hasVerdict ? stats.threshold : nil, n: stats.n).frame(height: 280)
                            Text(stats.hasVerdict
                                 ? String(format: "White mark: score needed to beat guessing (%.0f)", stats.threshold)
                                 : "Rank at least \(Scoring.minSongsForVerdict) songs for a verdict and a mark to beat.")
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Text(verdict(stats)).font(.title3.bold()).multilineTextAlignment(.center)
                            VStack(spacing: 20) { actions }
                        }
                        .frame(width: 620)
                        .focusSection()

                        // Right: statistics
                        VStack(alignment: .leading, spacing: 36) {
                            pairsBlock(stats)
                            hitBlock(stats)
                            confusionBlock(stats)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                    }
                    .focusSection()    // pressing up from the song list always lands back here

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Songs (\(sitting.songs.count))").font(.title3.bold())
                        ForEach(sitting.songs) { t in
                            Button { lastRow = t.id; detail = t } label: { songRow(t) }
                                .buttonStyle(SongRowStyle())
                                .focused($focus, equals: .song(t.id))
                        }
                    }
                    .focusSection()
                    Text("Encoder: \(encoderProfileDescription) (v\(sitting.encoderProfile))" + (sitting.outputNote.map { " · \($0)" } ?? ""))
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(60)
            }
            .sheet(item: $detail) { SongDetail(trial: $0) }
            // Land on an action (not on a dead text block) and come back to the row you opened.
            .onAppear { focus = .sameSongs }
            .onChange(of: detail == nil) { _, closed in
                if closed, let id = lastRow { focus = .song(id) }
            }
        }
    }

    @ViewBuilder private var actions: some View {
            Button { c.sameSongsAgain() } label: { Label("Restart with same songs", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity) }
                .focused($focus, equals: .sameSongs)
            Button { c.newSitting() } label: { Label("Restart", systemImage: "music.note.list").frame(maxWidth: .infinity) }
                .focused($focus, equals: .newSitting)
    }

    private func verdict(_ s: SittingStats) -> String {
        guard s.n > 0 else { return "No songs were ranked" }
        let pct = String(format: "%.1f%%", s.chance * 100)
        guard s.hasVerdict else { return "Too few songs for a verdict (\(s.n) ranked). Chance by guessing: \(pct)" }
        return s.beatsGuessing ? "You can hear the difference (chance by guessing: \(pct))" : "No better than guessing (chance by guessing: \(pct))"
    }

    private func bar(_ label: String, _ value: Double, guess: Double) -> some View {
        HStack(spacing: 16) {
            Text(label).lineLimit(1).frame(width: 250, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(value > guess ? Color.green : Color.orange).frame(width: max(8, geo.size.width * value))
                    Rectangle().fill(.white.opacity(0.7)).frame(width: 3).offset(x: geo.size.width * guess)   // guessing level
                }
            }
            .frame(height: 18)
            Text("\(Int((value * 100).rounded()))%").monospacedDigit().lineLimit(1).frame(width: 100, alignment: .trailing)
        }
    }

    private func pairsBlock(_ s: SittingStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Where your hearing stops").font(.headline)
            ForEach(Array(s.pairs.enumerated()), id: \.offset) { _, p in
                bar("\(p.worse.title) vs \(p.better.title)", p.share, guess: 0.5)
            }
            Text("White mark = guessing (50%)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func hitBlock(_ s: SittingStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Hit rate per quality").font(.headline)
            ForEach(Tier.allCases, id: \.self) { bar($0.title, s.hitRate($0), guess: 0.25) }
            Text("White mark = guessing (25%)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func confusionBlock(_ s: SittingStats) -> some View {
        let g = s.confusion
        return VStack(alignment: .leading, spacing: 10) {
            Text("Confusion: true (rows) vs your label").font(.headline)
            Grid(horizontalSpacing: 28, verticalSpacing: 6) {
                GridRow { Text(""); ForEach(Tier.allCases, id: \.self) { Text($0.title).font(.caption).foregroundStyle(.secondary) } }
                ForEach(Tier.allCases, id: \.self) { tr in
                    GridRow {
                        Text(tr.title).font(.caption).foregroundStyle(.secondary)
                        ForEach(Tier.allCases, id: \.self) { l in
                            let n = g[tr]?[l] ?? 0
                            Text("\(n)").monospacedDigit().fontWeight(tr == l ? .bold : .regular)
                                .foregroundStyle(tr == l ? Color.green : .primary)
                        }
                    }
                }
            }
        }
    }

    private func songRow(_ t: SongTrial) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(t.song.title).font(.headline)
                Text((t.note ?? t.song.artist) + (t.answerRevealed == true ? " · encoding shown" : t.nerdInfoViewed == true ? " · analyser viewed" : "")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if t.skipped { Text("Skipped") } else {
                Text("true " + t.mapping.map(short).joined(separator: " ") + "  you " + t.labels.map { $0.map(short) ?? "–" }.joined(separator: " "))
                    .monospacedDigit()
                Text("D \(t.distance ?? 0)").frame(width: 80)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
        .opacity(t.skipped ? 0.4 : 1)
    }

    private func short(_ t: Tier) -> String { t == .lossless ? "L" : String(t.title) }
}

/// Plain row that visibly lifts and lights up when focused.
struct SongRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration)
    }

    private struct RowBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .background(.white.opacity(focused ? 0.22 : 0), in: RoundedRectangle(cornerRadius: 12))
                .scaleEffect(focused ? 1.02 : 1)
                .shadow(radius: focused ? 12 : 0)
                .animation(.easeOut(duration: 0.15), value: focused)
                .opacity(configuration.isPressed ? 0.8 : 1)
        }
    }
}

struct SongDetail: View {
    let trial: SongTrial
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(trial.song.title).font(.title.bold())
            Text("\(trial.song.artist) · \(trial.song.licence)").foregroundStyle(.secondary)
            ForEach(0..<4, id: \.self) { i in
                Text("\(["A", "B", "C", "D"][i]): true \(trial.mapping[i].title), you said \(trial.labels[i]?.title ?? "–")")
            }
            Text("Listening time \(trial.listenSeconds) s · \(trial.switches) switches")
            if let k = trial.measuredKbps, let g = trial.gainDB {
                ForEach(0..<4, id: \.self) { i in
                    Text("\(["A", "B", "C", "D"][i]): \(trial.mapping[i] == .lossless ? "FLAC (lossless)" : "MP3 measured \(k[i]) kbps"), level gain \(String(format: "%+.2f", g[i])) dB")
                        .font(.caption).monospacedDigit()
                }
            }
            if trial.answerRevealed == true { Text("Encoding details were shown during this song.").font(.caption).foregroundStyle(.orange) }
            else if trial.nerdInfoViewed == true { Text("Live analyser was viewed during this song.").font(.caption).foregroundStyle(.orange) }
            if let sha = trial.song.flacSHA256 { Text("FLAC SHA-256 \(sha)").font(.caption2) }
            if let n = trial.note { Text(n) }
            Button("Close") { dismiss() }.padding(.top, 20)
        }.padding(60)
    }
}

struct Gauge: View {
    let score: Double       // 0...100
    let threshold: Double?   // nil: too few songs for a mark
    let n: Int

    private var barColor: Color {
        guard let threshold else { return .gray }
        return score >= threshold ? .green : .orange
    }

    private func angle(_ v: Double) -> Angle { .degrees(180 + 180 * v / 100) }

    var body: some View {
        ZStack {
            Arc(from: 0, to: 100).stroke(.quaternary, style: StrokeStyle(lineWidth: 36, lineCap: .butt))
            Arc(from: 0, to: score).stroke(barColor, style: StrokeStyle(lineWidth: 36, lineCap: .butt))
            GeometryReader { geo in
                let r = min(geo.size.width / 2, geo.size.height) - 18
                let c = CGPoint(x: geo.size.width / 2, y: geo.size.height)
                if let threshold {
                    let a = angle(threshold).radians
                    Path { p in
                        p.move(to: CGPoint(x: c.x + (r - 30) * cos(a), y: c.y + (r - 30) * sin(a)))
                        p.addLine(to: CGPoint(x: c.x + (r + 30) * cos(a), y: c.y + (r + 30) * sin(a)))
                    }.stroke(.white, lineWidth: 6)
                }
                VStack {
                    Text(String(format: "%.0f", score)).font(.system(size: 96, weight: .bold))
                    Text("of 100 · \(n) song\(n == 1 ? "" : "s") ranked").foregroundStyle(.secondary)
                }.position(x: c.x, y: c.y - 70)
            }
        }
        .padding(.horizontal, 30)
    }
}

struct Arc: Shape {
    let from: Double, to: Double
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = min(rect.width / 2, rect.height) - 18
        p.addArc(center: CGPoint(x: rect.midX, y: rect.maxY), radius: r,
                 startAngle: .degrees(180 + 180 * from / 100), endAngle: .degrees(180 + 180 * to / 100), clockwise: false)
        return p
    }
}
