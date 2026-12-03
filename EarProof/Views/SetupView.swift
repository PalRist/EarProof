import SwiftUI
import CoreImage.CIFilterBuiltins

struct SetupView: View {
    @Environment(SittingController.self) private var c
    @State private var id = ""
    @State private var status: String?
    @State private var testing = false

    var body: some View {
        HStack(alignment: .top, spacing: 80) {
            VStack(spacing: 20) {
                QRCode(text: "https://devportal.jamendo.com")
                    .frame(width: 320, height: 320)
                Text("devportal.jamendo.com").font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 28) {
                Text("Connect to Jamendo").font(.largeTitle.bold())
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. Scan the code and sign in to the Jamendo developer portal.")
                    Text("2. Create an application (free, non-commercial).")
                    Text("3. Copy its client ID and type it below.")
                }.font(.title3)
                TextField("Client ID", text: $id)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                HStack(spacing: 24) {
                    Button(testing ? "Testing…" : "Test and save") { Task { await test() } }
                        .disabled(id.trimmingCharacters(in: .whitespaces).isEmpty || testing)
                }
                if let status { Text(status).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: 800, alignment: .leading)
        }
        .padding(80)
    }

    private func test() async {
        testing = true; defer { testing = false }
        let candidate = id.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await JamendoClient(clientID: candidate).test()
            c.settings.setClientID(candidate)
            c.finishSetup()
        } catch { status = error.localizedDescription }
    }
}

struct QRCode: View {
    let text: String
    var body: some View {
        if let img = make() { Image(uiImage: img).interpolation(.none).resizable().padding(16).background(.white) }
    }
    private func make() -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
