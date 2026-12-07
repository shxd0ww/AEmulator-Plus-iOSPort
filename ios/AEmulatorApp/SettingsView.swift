import SwiftUI
import AEmulatorCore

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Engine", selection: $model.engineKind) {
                        ForEach(EngineKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }

                    Text(model.engineKind.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if let reason = model.engineAvailability.unavailableReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("Engine")
                } footer: {
                    Text("Only full-system QEMU is available locally. Remote and user-mode engines are separate paths and report their host-layer blockers instead of falling back to a different engine.")
                }

                Section {
                    let report = EngineStatusRegistry.report
                    LabeledContent("Current milestone", value: report.current?.id ?? "complete")
                    ForEach(report.milestones) { milestone in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("\(milestone.id) \(milestone.title)")
                                    .font(.subheadline)
                                Spacer()
                                Text(milestone.state.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(milestone.state == .proven ? .green : .orange)
                            }
                            Text(milestone.evidence)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if let blocker = milestone.blocker {
                                Text("Blocker: \(blocker)")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                } header: {
                    Text("Engine status")
                } footer: {
                    Text("This list is generated from EngineStatusRegistry. A milestone is only marked proven when its named CI evidence exists.")
                }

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
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                    LabeledContent("Build", value: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—")
                    LabeledContent("Upstream", value: "0.0.0.3.19 (Android)")
                    LabeledContent("License", value: "GPL-3.0")
                    Link(
                        "Source code",
                        destination: URL(string: "https://github.com/somerandomusernam2/AEmulator-Plus")!
                    )
                }

                Section {
                    Text("The QEMU system engine boots Android-x86 ISO and CWM/TWRP ZIP images. The compatibility adapter inspects each ROM, selects a hardware profile and kernel family, and prepares a sandbox bundle; a ROM is only marked as booting after a captured home frame and sys.boot_completed=1. Long-press a ROM and choose Edit ROM for its compatibility report, guest screen, DPI, RAM and CPU settings.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }
}
