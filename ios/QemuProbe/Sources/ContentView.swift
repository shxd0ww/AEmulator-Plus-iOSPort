import SwiftUI

struct ContentView: View {
    @StateObject private var runner = QemuRunner()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Button("Start probe") {
                        runner.start()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(runner.running)

                    Text(runner.running ? "Running" : "Idle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Spacer()
                }

                ScrollView {
                    Text(runner.log)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .padding()
            .navigationTitle("QEMU probe")
        }
    }
}
