import SwiftUI

/// Shows the real QEMU command, guest size and serial/stderr logs so a ROM
/// that never initializes its framebuffer can be diagnosed without Xcode.
struct DiagnosticsView: View {
    @ObservedObject var runner: QemuRunner
    @Environment(\.dismiss) private var dismiss

    private var report: String {
        var text = """
        QEMU state
        running: \(runner.running)
        guest size: \(Int(runner.guestSize.width))×\(Int(runner.guestSize.height))
        QMP: \(runner.diagnostic.isEmpty ? "connected / waiting for frames" : runner.diagnostic)

        QEMU command
        \(runner.commandLine.isEmpty ? "(not started)" : runner.commandLine)

        Guest log
        \(runner.log)
        """
        if !runner.vncStatus.isEmpty {
            text += "\n\nEngine status\n\(runner.vncStatus)"
        }
        return text
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(report)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: report)
                }
            }
        }
    }
}
