import SwiftUI
import AEmulatorCore

/// Per-ROM settings, mirroring the AEmulator Plus guest-screen and VM options.
/// Display, RAM and CPU values are applied by the QEMU runner at the next boot.
struct RomEditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Rom
    @State private var showingReset = false

    init(rom: Rom) {
        _draft = State(initialValue: rom)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("ROM name", text: $draft.name)
                        .textInputAutocapitalization(.words)
                }

                compatibilitySection
                displaySection
                graphicsSection
                performanceSection
                bootStateSection
                diagnosticsSection
                controlsSection
                networkSection

                Section {
                    Text("Display, RAM and CPU settings take effect at the next boot. Guest-side switches are stored per ROM for parity with AEmulator Plus; the QEMU system engine cannot enforce every guest-side option.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Edit ROM")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save", action: save)
                        .fontWeight(.semibold)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Reset settings", role: .destructive) {
                        showingReset = true
                    }
                }
            }
            .confirmationDialog("Reset this ROM's settings?", isPresented: $showingReset) {
                Button("Reset", role: .destructive) {
                    draft.settings = RomSettings()
                }
            }
        }
    }

    @ViewBuilder
    private var compatibilitySection: some View {
        if let report = draft.compatReport {
            Section {
                LabeledContent("Tier", value: report.compatibility.title)
                LabeledContent("OEM", value: report.oem.title)
                LabeledContent("Summary", value: report.summary)
                LabeledContent("Profile", value: HardwareProfileStore.select(for: report).title)
                LabeledContent("Kernel", value: KernelMatrix.select(for: report).family)
                LabeledContent("CPU ABI", value: report.architectureLabel)
                if let elf = report.elfABI, let interpreter = elf.interpreter {
                    LabeledContent("ELF interpreter", value: interpreter)
                }
                if let integrity = report.nativeIntegrity {
                    LabeledContent("Native libraries", value: integrity.isHealthy ? "complete" : "needs attention")
                }
                if report.forceEncryption { LabeledContent("Encryption", value: "removed for VM") }
                if report.dmVerity { LabeledContent("Verity", value: "permissive first boot") }
                ForEach(report.findings.prefix(4), id: \.self) { finding in
                    Text(finding)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("This is a pre-boot estimate. A ROM is only marked as booting after a captured home frame and sys.boot_completed=1.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Compatibility")
            }
        }
    }

    private var displaySection: some View {
        Section {
            Menu {
                Button {
                    setResolution(.automatic)
                } label: {
                    HStack {
                        Text("Automatic (guest)")
                        if draft.settings.resolution.isAutomatic {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Divider()
                ForEach(DisplayResolution.portrait) { resolution in
                    Button(resolution.label) { setResolution(resolution) }
                }
                Divider()
                ForEach(DisplayResolution.landscape) { resolution in
                    Button(resolution.label) { setResolution(resolution) }
                }
            } label: {
                HStack {
                    Text("Resolution")
                    Spacer()
                    Text(draft.settings.resolutionLabel)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(alignment: .top, spacing: 10) {
                numberField("Width", value: $draft.settings.width)
                numberField("Height", value: $draft.settings.height)
                numberField("DPI", value: $draft.settings.density)
            }

            Stepper(value: $draft.settings.refreshRate, in: 10...240, step: 10) {
                LabeledContent("Screen refresh rate", value: "\(draft.settings.refreshRate) Hz")
            }

            Toggle("Keep screen on", isOn: $draft.settings.keepScreenOn)

            Text(previewText)
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("Guest screen")
        } footer: {
            Text("A smaller screen is faster. Width, height and DPI are saved per ROM; the guest screen keeps this shape while it is scaled to fit.")
        }
    }

    private var graphicsSection: some View {
        Section {
            Toggle("Phone GPU", isOn: $draft.settings.gpu)
            Toggle("App hardware acceleration (hwui)", isOn: $draft.settings.hwui)
            Toggle("Dalvik JIT", isOn: $draft.settings.jit)
            Toggle("Full dexopt", isOn: $draft.settings.fullDexopt)
        } header: {
            Text("Graphics")
        } footer: {
            Text("Hardware graphics use the host GL bridge. The guest-side hwui, JIT and dexopt switches are recorded per ROM.")
        }
    }

    private var performanceSection: some View {
        Section {
            HStack {
                Text("Guest RAM")
                Spacer()
                TextField("Auto", text: integerText($draft.settings.ramMB))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 76)
                Text("MB").foregroundStyle(.secondary)
            }

            Stepper(value: $draft.settings.cpuCores, in: 1...8) {
                LabeledContent("CPU cores", value: "\(draft.settings.cpuCores)")
            }

            Toggle("Low memory mode", isOn: $draft.settings.lowRam)

            Picker("Memory management", selection: $draft.settings.memoryMode) {
                ForEach(RomMemoryMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
        } header: {
            Text("Performance")
        } footer: {
            Text("Automatic RAM follows the engine default. RAM and CPU cores are passed to QEMU at the next boot.")
        }
    }

    private var bootStateSection: some View {
        Section {
            Toggle("Save state on stop", isOn: snapshotBinding(\.saveStateOnStop))
            Toggle("Resume from saved state", isOn: snapshotBinding(\.resumeFromSavedState))
            Toggle("Cold boot next launch", isOn: snapshotBinding(\.coldBoot))
            Toggle("Non-fatal critical services (diagnostics)",
                   isOn: Binding(
                    get: { draft.settings.nonFatalCriticalServices ?? true },
                    set: { draft.settings.nonFatalCriticalServices = $0 }
                   ))
        } header: {
            Text("Boot state")
        } footer: {
            Text("Snapshots use qcow2 writable disks. The first boot is slow; later boots resume at the home screen in seconds. State is invalidated automatically when the ROM, kernel or machine configuration changes.")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Toggle("Debug boot evidence", isOn: Binding(
                get: { draft.settings.debugBoot ?? false },
                set: { draft.settings.debugBoot = $0 }
            ))
            Toggle("Automatic compatibility fallback", isOn: Binding(
                get: { draft.settings.autoFallback ?? true },
                set: { draft.settings.autoFallback = $0 }
            ))
            Picker("Fallback stage", selection: Binding(
                get: { draft.settings.bootFallbackStage ?? .baseline },
                set: { draft.settings.bootFallbackStage = $0 == .baseline ? nil : $0 }
            )) {
                ForEach(BootFallbackStage.allCases, id: \.self) { stage in
                    Text(stage.title).tag(stage)
                }
            }
            LabeledContent("CPU override", value: draft.settings.resolvedCPUModel ?? "profile default")
        } header: {
            Text("Boot diagnostics")
        } footer: {
            Text("Debug boot runs a scripted evidence pass before Android init: cmdline, CPU features, sysctls, ELF headers, strace (when the ROM ships it) and a two-second servicemanager liveness check. The fallback ladder turns ASLR off, enables ARMv6 sysctls, then changes the CPU model.")
        }
    }

    private func snapshotBinding(_ keyPath: WritableKeyPath<SnapshotSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { draft.settings.snapshotSettings[keyPath: keyPath] },
            set: { value in
                var snapshot = draft.settings.snapshotSettings
                snapshot[keyPath: keyPath] = value
                draft.settings.snapshot = snapshot
            }
        )
    }

    private var controlsSection: some View {
        Section("Controls") {
            Toggle("Android button bar", isOn: $draft.settings.showNavBar)
            Toggle("Keyboard", isOn: $draft.settings.keyboard)
            Toggle("Mouse", isOn: $draft.settings.mouse)
            Toggle("Trackball", isOn: $draft.settings.trackball)
            Toggle("Show device frame", isOn: $draft.settings.showFrame)
        }
    }

    private var networkSection: some View {
        Section {
            Toggle("Modern TLS proxy", isOn: $draft.settings.netProxy)
            Toggle("HTTP debugger", isOn: $draft.settings.netDebug)
            Toggle("VPN apps", isOn: $draft.settings.vpn)
        } header: {
            Text("Network")
        } footer: {
            Text("These are stored per ROM so a shared configuration keeps its network intent.")
        }
    }

    private var previewText: String {
        if draft.settings.resolution.isAutomatic {
            return "The guest chooses its own resolution."
        }
        let dpi = draft.settings.density > 0 ? "\(draft.settings.density) dpi" : "automatic dpi"
        return "\(draft.settings.width)×\(draft.settings.height) · \(dpi) · \(draft.settings.refreshRate) Hz"
    }

    private func setResolution(_ resolution: DisplayResolution) {
        draft.settings.width = resolution.width
        draft.settings.height = resolution.height
    }

    private func numberField(_ title: String, value: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Auto", text: integerText(value))
                .keyboardType(.numberPad)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func integerText(_ value: Binding<Int>) -> Binding<String> {
        Binding(
            get: { value.wrappedValue == 0 ? "" : String(value.wrappedValue) },
            set: { value.wrappedValue = Int($0.filter(\.isNumber)) ?? 0 }
        )
    }

    private func save() {
        let trimmed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            draft.name = trimmed
        }
        draft.settings = draft.settings.clamped()
        model.updateRom(draft)
        dismiss()
    }
}
