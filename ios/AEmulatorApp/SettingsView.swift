import SwiftUI
import AEmulatorCore

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Renderer", selection: $model.renderer) {
                        ForEach(RendererBackend.allCases) { backend in
                            Text(backend.displayName).tag(backend)
                        }
                    }
                } header: {
                    Text("Display")
                } footer: {
                    Text("Both options run through ANGLE, so the guest sees the same GLES driver. Metal is the default and the supported path on modern iOS; OpenGL is kept for parity with older drivers.")
                }

                Section("About") {
                    LabeledContent("App", value: "AEmulator for iOS")
                    LabeledContent("Upstream", value: "0.0.0.3.19 (Android)")
                    LabeledContent("License", value: "GPL-3.0")
                    Link(
                        "Source code",
                        destination: URL(string: "https://github.com/somerandomusernam2/AEmulator-Plus")!
                    )
                }

                Section {
                    Text("The QEMU system engine boots Android-x86 ISO and CWM/TWRP ZIP images. Long-press a ROM in the library and choose Edit ROM for its guest screen, DPI, RAM and CPU settings.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }
}
