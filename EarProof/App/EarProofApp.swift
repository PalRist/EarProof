import SwiftUI

@main
struct EarProofApp: App {
    @State private var controller = SittingController()
    var body: some Scene {
        WindowGroup {
            RootView().environment(controller)
        }
    }
}

struct RootView: View {
    @Environment(SittingController.self) private var c
    var body: some View {
        Group {
            switch c.phase {
            case .setup: SetupView()
            case .pick: PickView()
            case .preparing: PreparingView()
            case .listening: ListenView()
            case .reveal: RevealView()
            }
        }
        .alert("Couldn't start", isPresented: Binding(get: { c.errorMessage != nil }, set: { if !$0 { c.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(c.errorMessage ?? "") }
    }
}
