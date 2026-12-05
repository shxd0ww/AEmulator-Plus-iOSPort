import SwiftUI
import UIKit

/// Shows the real QEMU command, guest size and serial/stderr logs so a ROM
/// that never initializes its framebuffer can be diagnosed without Xcode.
struct DiagnosticsView: View {
    @ObservedObject var runner: QemuRunner
    @Environment(\.dismiss) private var dismiss
    @State private var framebufferImage: UIImage?
    @State private var framebufferError: String?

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
        if let framebufferError {
            text += "\n\nFramebuffer test\n\(framebufferError)"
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
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if let framebufferImage {
                        Image(uiImage: framebufferImage)
                            .resizable()
                            .interpolation(.none)
                            .scaledToFit()
                            .frame(maxHeight: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    HStack {
                        Button("Boot bundled Alpine probe") {
                            runner.startProbe()
                        }
                        #if !targetEnvironment(simulator)
                        Button("Run /dev/fb0 test") {
                            runFramebufferTest()
                        }
                        #endif
                    }
                    .buttonStyle(.borderedProminent)
                }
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

    private func runFramebufferTest() {
        #if !targetEnvironment(simulator)
        framebufferError = nil
        guard let url = Bundle.main.url(forResource: "fb_test", withExtension: "elf"),
              let data = try? Data(contentsOf: url) else {
            framebufferError = "fb_test.elf is missing from the app bundle."
            return
        }
        let result = NativeGuestEngine.runFramebufferTest(elf: data)
        framebufferImage = result.image
        if let error = result.error {
            framebufferError = error
        } else if result.exitCode != 0 || result.image == nil {
            framebufferError = "exit \(result.exitCode), no frame"
        }
        #endif
    }
}
