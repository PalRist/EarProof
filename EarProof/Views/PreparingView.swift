import SwiftUI

struct PreparingView: View {
    @Environment(SittingController.self) private var c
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
            Text("Downloading, encoding, aligning and level-matching").foregroundStyle(.secondary)
            Button("Cancel") { c.abort("Cancelled.") }
        }
    }
}
