import SwiftUI

struct PreparingView: View {
    @Environment(SittingController.self) private var c
    /// Which step the progress value belongs to (see SongPreparer.prepare).
    private var stage: String {
        switch c.prepareProgress {
        case ..<0.25: "Downloading…"
        case ..<0.4: "Decoding…"
        case ..<0.7: "Encoding the MP3 versions…"
        case ..<0.85: "Checking bitrate and aligning…"
        case ..<0.95: "Level-matching…"
        default: "Starting playback…"
        }
    }

    var body: some View {
        VStack(spacing: 40) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 16)
                Circle().trim(from: 0, to: c.prepareProgress)
                    .stroke(.tint, style: StrokeStyle(lineWidth: 16, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut, value: c.prepareProgress)
            }.frame(width: 200, height: 200)
            Text("Preparing song \(c.index + 1) of \(c.trials.count)").font(.title2)
            Text(stage).foregroundStyle(.secondary)
            Button("Cancel") { c.discardSession() }
        }
    }
}
