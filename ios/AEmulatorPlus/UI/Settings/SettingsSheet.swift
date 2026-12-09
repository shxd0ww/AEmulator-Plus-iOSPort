// Per-machine settings (SettingsSheet.kt) and the app settings screen (AppSettings.kt).
import SwiftUI

private let sectionNames: [String] = [
    "set_sec_device", "set_sec_graphics", "set_sec_perf", "set_sec_net", "set_sec_input",
    "set_sec_features", "set_sec_identity", "set_sec_system", "set_sec_advanced",
]

struct SettingsSheet: View {
    let image: GuestImage
    var onClose: () -> Void
    var onSave: (VmSettings, String) -> Void

    @State private var settings: VmSettings
    @State private var name: String
    @State private var section = 0

    init(image: GuestImage, onClose: @escaping () -> Void, onSave: @escaping (VmSettings, String) -> Void) {
        self.image = image
        self.onClose = onClose
        self.onSave = onSave
        _settings = State(initialValue: image.settings)
        _name = State(initialValue: image.name)
    }

    var body: some View {
        VmSettingsEditor(settings: $settings, name: $name, section: $section,
                         title: L("settings"), subtitle: image.displayVersion,
                         onClose: onClose, onSave: { onSave(settings, name) })
    }
}

struct VmSettingsEditor: View {
    @Environment(\.m3) private var m3
    @Binding var settings: VmSettings
    @Binding var name: String
    @Binding var section: Int
    let title: String
    var subtitle: String? = nil
    var onClose: () -> Void
    var onSave: () -> Void

    var body: some View {
        M3Sheet(title: title, subtitle: subtitle, onClose: onClose) {
            HStack {
                Spacer()
                M3Button(title: L("save"), icon: "checkmark", style: .filled, action: onSave)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(sectionNames.enumerated()), id: \.offset) { index, key in
                        M3Chip(text: L(key), selected: section == index) { section = index }
                    }
                }
            }
            switch section {
            case 0: device
            case 1: graphics
            case 2: performance
            case 3: network
            case 4: input
            case 5: features
            case 6: identity
            case 7: system
            default: advanced
            }
        }
    }

    private var device: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3TextField(label: L("name"), text: $name)
            Text(L("vs_screen")).font(AppFont.titleSmall).foregroundStyle(m3.primary)
            HStack {
                M3Chip(text: "540×960", selected: settings.width == 540) { settings.width = 540; settings.height = 960 }
                M3Chip(text: "720×1280", selected: settings.width == 720) { settings.width = 720; settings.height = 1280 }
                M3Chip(text: "1080×1920", selected: settings.width == 1080) { settings.width = 1080; settings.height = 1920 }
            }
            HStack {
                M3TextField(label: L("vs_width"), text: Binding(
                    get: { String(settings.width) },
                    set: { settings.width = Int($0) ?? settings.width }), keyboard: .numberPad)
                M3TextField(label: L("vs_height"), text: Binding(
                    get: { String(settings.height) },
                    set: { settings.height = Int($0) ?? settings.height }), keyboard: .numberPad)
                M3TextField(label: L("vs_dpi"), text: Binding(
                    get: { String(settings.density) },
                    set: { settings.density = Int($0) ?? settings.density }), keyboard: .numberPad)
            }
            M3SwitchRow(title: L("set_host_res"), subtitle: L("set_host_res_sub"), isOn: $settings.hostResolution)
            M3SwitchRow(title: L("set_scale1x"), subtitle: L("set_scale1x_sub"), isOn: $settings.scale1x)
            M3SwitchRow(title: L("set_skin_res"), subtitle: L("set_skin_res_sub"), isOn: $settings.skinResolution)
        }
    }

    private var graphics: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3SwitchRow(title: L("vs_gpu"), subtitle: L("vs_gpu_sub"), isOn: $settings.gpu)
            M3SwitchRow(title: L("vs_hwui"), subtitle: L("vs_hwui_sub"), isOn: $settings.hwui)
            M3SwitchRow(title: L("set_legacy_engine"), subtitle: L("set_legacy_engine_sub"), isOn: $settings.legacyEngine)
            M3SwitchRow(title: L("set_show_frame"), isOn: $settings.showFrame)
            Text(L("set_fb_hz")).font(AppFont.bodyMedium)
            M3Segmented(options: ["30", "60", "90"], selection: Binding(
                get: { settings.fbHz >= 90 ? 2 : (settings.fbHz >= 60 ? 1 : 0) },
                set: { settings.fbHz = [30, 60, 90][$0] }))
        }
    }

    private var performance: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3SwitchRow(title: L("vs_jit"), subtitle: L("vs_jit_sub"), isOn: $settings.jit)
            M3SwitchRow(title: L("set_full_dexopt"), subtitle: L("set_full_dexopt_sub"), isOn: $settings.fullDexopt)
            M3SwitchRow(title: L("set_low_ram"), subtitle: L("set_low_ram_sub"), isOn: $settings.lowRam)
            Text(L("vs_memory_mode")).font(AppFont.bodyMedium)
            M3Segmented(options: [L("mem_light"), L("mem_medium"), L("mem_aggressive")], selection: Binding(
                get: { ["light", "medium", "aggressive"].firstIndex(of: settings.memoryMode) ?? 1 },
                set: { settings.memoryMode = ["light", "medium", "aggressive"][$0] }))
            M3TextField(label: L("set_ram_mb"), supporting: L("set_ram_mb_sub"), text: Binding(
                get: { String(settings.ramMb) },
                set: { settings.ramMb = Int($0) ?? 0 }), keyboard: .numberPad)
        }
    }

    private var network: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3SwitchRow(title: L("vs_proxy"), subtitle: L("vs_proxy_sub"), isOn: $settings.netProxy)
            M3SwitchRow(title: L("vs_vpn"), subtitle: L("vs_vpn_sub"), isOn: $settings.vpn)
            M3SwitchRow(title: L("vs_netdebug"), subtitle: L("vs_netdebug_sub"), isOn: $settings.netDebug)
            M3SwitchRow(title: L("vs_wifi"), subtitle: L("vs_wifi_sub"), isOn: $settings.wifi)
            M3TextField(label: L("vs_wifi_ssid"), text: $settings.wifiSsid)
            M3TextField(label: L("vs_wifi_password"), text: $settings.wifiPassword)
            M3SwitchRow(title: L("set_wifi_autoconnect"), isOn: $settings.wifiAutoConnect)
            M3TextField(label: L("vs_wifi_speed"), text: $settings.wifiSpeed, supporting: L("set_wifi_speed_sub"))
            M3SwitchRow(title: L("set_adb_net"), subtitle: L("set_adb_net_sub"), isOn: $settings.adbNet)
        }
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3SwitchRow(title: L("set_mouse"), subtitle: L("set_mouse_sub"), isOn: $settings.mouse)
            M3SwitchRow(title: L("set_keyboard"), subtitle: L("set_keyboard_sub"), isOn: $settings.keyboard)
            M3SwitchRow(title: L("set_keypad"), subtitle: L("set_keypad_sub"), isOn: $settings.keypad)
            M3SwitchRow(title: L("set_spen"), subtitle: L("set_spen_sub"), isOn: $settings.spen)
            M3SwitchRow(title: L("set_trackball"), subtitle: L("set_trackball_sub"), isOn: $settings.trackball)
            if settings.trackball {
                M3SwitchRow(title: L("set_trackball_dpad"), isOn: $settings.trackballDpad)
                M3TextField(label: L("set_trackball_step"), text: Binding(
                    get: { String(settings.trackballStepDp) },
                    set: { settings.trackballStepDp = min(48, max(4, Int($0) ?? 18)) }), keyboard: .numberPad)
            }
            M3SwitchRow(title: L("set_navbar"), isOn: $settings.showNavBar)
            M3SwitchRow(title: L("set_hide_menu"), isOn: $settings.hideMenuButton)
            M3TextField(label: L("set_nav_buttons"), text: $settings.navButtons, supporting: L("set_nav_buttons_sub"))
            M3SwitchRow(title: L("set_keep_awake"), isOn: $settings.keepScreenOn)
        }
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3SwitchRow(title: L("vs_radio"), subtitle: L("vs_radio_sub"), isOn: $settings.radio)
            M3SwitchRow(title: L("vs_camera"), subtitle: L("vs_camera_sub"), isOn: $settings.camera)
            M3SwitchRow(title: L("vs_microphone"), subtitle: L("vs_microphone_sub"), isOn: $settings.microphone)
            M3SwitchRow(title: L("vs_fingerprint"), subtitle: L("vs_fingerprint_sub"), isOn: $settings.fingerprint)
            M3SwitchRow(title: L("set_bluetooth_emu"), subtitle: L("set_bluetooth_emu_sub"), isOn: $settings.bluetoothEmulated)
            M3SwitchRow(title: L("vs_nfc"), subtitle: L("vs_nfc_sub"), isOn: $settings.nfc)
            M3SwitchRow(title: L("vs_gps"), subtitle: L("vs_gps_sub"), isOn: $settings.gps)
            M3SwitchRow(title: L("vs_motion"), subtitle: L("vs_motion_sub"), isOn: $settings.motionSensors)
            M3SwitchRow(title: L("set_vibration"), isOn: $settings.vibration)
            M3SwitchRow(title: L("vs_host_battery"), isOn: $settings.hostBattery)
            M3SwitchRow(title: L("vs_folder_share"), subtitle: L("vs_folder_share_sub"), isOn: $settings.folderShare)
            M3SwitchRow(title: L("as_led"), isOn: $settings.showLed)
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3TextField(label: L("set_imei"), text: $settings.imei, supporting: L("set_imei_sub"))
            M3TextField(label: L("vs_serial"), text: $settings.serial)
            M3TextField(label: L("vs_baseband"), text: $settings.baseband)
            M3TextField(label: L("vs_hardware"), text: $settings.hardware)
            M3TextField(label: L("vs_soc"), text: $settings.soc, supporting: L("vs_soc_sub"))
            M3TextField(label: L("vs_boot_props"), text: $settings.bootProps, supporting: L("vs_boot_props_sub"), monospaced: true)
            M3TextField(label: L("vs_kernel"), text: $settings.kernel, supporting: L("vs_kernel_sub"), monospaced: true)
            HStack {
                M3TextField(label: L("vs_kernel_branch"), text: $settings.kernelBranch)
                M3TextField(label: L("vs_kernel_commit"), text: $settings.kernelCommit)
            }
            HStack {
                M3TextField(label: L("vs_kernel_user"), text: $settings.kernelUser)
                M3TextField(label: L("vs_kernel_host"), text: $settings.kernelHost)
            }
            HStack {
                M3TextField(label: L("vs_kernel_compiler"), text: $settings.kernelCompiler)
                M3TextField(label: L("vs_kernel_build"), text: $settings.kernelBuild)
            }
            HStack {
                M3TextField(label: L("vs_kernel_flags"), text: $settings.kernelFlags)
                M3TextField(label: L("vs_kernel_date"), text: $settings.kernelDate)
            }
            M3TextField(label: L("set_storage_gb"), text: Binding(
                get: { String(settings.storageGb) },
                set: { settings.storageGb = Int($0) ?? 0 }), keyboard: .numberPad, supporting: L("set_storage_gb_sub"))
            M3SwitchRow(title: L("set_treble"), isOn: $settings.spoofTreble)
            M3SwitchRow(title: L("set_sar"), isOn: $settings.spoofSar)
            M3TextField(label: L("vs_sd_size"), text: Binding(
                get: { String(settings.sdSizeMb) },
                set: { settings.sdSizeMb = Int($0) ?? settings.sdSizeMb }), keyboard: .numberPad)
        }
    }

    private var system: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3SwitchRow(title: L("vs_skip_setup"), subtitle: L("vs_skip_setup_sub"), isOn: $settings.skipSetupWizard)
            M3SwitchRow(title: L("set_disable_gapps"), isOn: $settings.disableGoogleApps)
            M3SwitchRow(title: L("set_guest_navbar"), subtitle: L("set_guest_navbar_sub"), isOn: $settings.guestNavBar)
            M3SwitchRow(title: L("set_sf_tombstone"), subtitle: L("set_sf_tombstone_sub"), isOn: $settings.sfTombstone)
            M3SwitchRow(title: L("set_disable_watchdog"), isOn: $settings.disableWatchdog)
            M3SwitchRow(title: L("set_skip_permission_wait"), isOn: $settings.skipPermissionWait)
            M3TextField(label: L("vs_qemu_args"), text: $settings.qemuArgs, supporting: L("vs_qemu_args_sub"), monospaced: true)
            M3TextField(label: L("vs_strace"), text: $settings.straceServices, supporting: L("vs_strace_sub"))
            Text(L("set_recovery_installed")).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
        }
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3SwitchRow(title: L("vs_native32"), subtitle: L("vs_native32_sub"), isOn: $settings.native32)
            M3SwitchRow(title: L("set_translate32"), subtitle: L("set_translate32_sub"), isOn: $settings.translate32)
            Text(L("set_mt_mode")).font(AppFont.bodyMedium)
            M3Segmented(options: [L("mt_auto"), L("mt_2"), L("mt_5"), L("mt_10")], selection: Binding(
                get: { min(3, max(0, settings.mtMode)) },
                set: { settings.mtMode = $0 }))
            M3SwitchRow(title: L("set_sensors_off"), isOn: Binding(
                get: { settings.disableSensors == true },
                set: { settings.disableSensors = $0 ? true : nil }))
            Text(L("set_proc_version")).font(AppFont.titleSmall).foregroundStyle(m3.primary)
            Text(settings.procVersion).font(AppFont.mono).foregroundStyle(m3.onSurfaceVariant)
            Text(L("set_limitations")).font(AppFont.titleSmall).foregroundStyle(m3.primary)
            Text(L("set_limitations_text")).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
        }
    }
}

// MARK: - app settings

struct AppSettingsView: View {
    @EnvironmentObject private var prefs: AppPrefs
    @Environment(\.m3) private var m3
    @Environment(\.dismiss) private var dismiss

    @State private var showLanguage = false
    @State private var showDefaults = false
    @State private var defaults = VmSettings()
    @State private var defaultsName = "defaults"
    @State private var defaultsSection = 0
    @State private var updateStatus: String? = nil
    @State private var checking = false

    private let accents: [(String, UInt32)] = [
        ("Sunset", 0xF4511E), ("Ocean", 0x1565C0), ("Forest", 0x2E7D32),
        ("Grape", 0x6A1B9A), ("Rose", 0xC2185B), ("Slate", 0x37474F),
        ("Amber", 0xFF8F00), ("Teal", 0x00897B),
    ]

    var body: some View {
        M3Sheet(title: L("settings"), subtitle: L("app_settings_sub"), onClose: { dismiss() }) {
            M3SectionTitle(text: L("set_sec_appearance"))
            Text(L("as_theme")).font(AppFont.bodyMedium)
            M3Segmented(options: [L("as_theme_system"), L("as_theme_light"), L("as_theme_dark")],
                        selection: Binding(get: { prefs.theme }, set: { prefs.theme = $0 }))
            M3SwitchRow(title: L("as_dynamic"), subtitle: L("as_dynamic_sub"), isOn: $prefs.dynamicColor)
            Text(L("as_accent")).font(AppFont.bodyMedium).padding(.top, 6)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 12)], spacing: 12) {
                ForEach(accents, id: \.0) { name, value in
                    Button {
                        prefs.accentColor = value
                    } label: {
                        Circle().fill(Color(hex: value)).frame(width: 40, height: 40)
                            .overlay(Circle().stroke(m3.onSurface, lineWidth: prefs.accentColor == value ? 3 : 0))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name)
                }
            }
            M3SwitchRow(title: L("as_library_3d"), isOn: $prefs.library3d)
            M3SwitchRow(title: L("as_new_home"), isOn: $prefs.newHome)
            M3SwitchRow(title: L("as_cutout_barrier"), isOn: $prefs.cutoutBarrier)
            M3ListRow(title: L("as_navbar_style"),
                      subtitle: prefs.navbarStyle == "original" ? L("as_navbar_original") : L("as_navbar_sunset")) {
                M3Segmented(options: [L("as_navbar_sunset"), L("as_navbar_original")], selection: Binding(
                    get: { prefs.navbarStyle == "original" ? 1 : 0 },
                    set: { prefs.navbarStyle = $0 == 1 ? "original" : "sunset" }))
                .frame(width: 220)
            }

            M3SectionTitle(text: L("set_sec_language"))
            M3ListRow(title: prefs.language.isEmpty ? L("as_lang_system") : prefs.languageName(prefs.language),
                      subtitle: L("set_language_sub"), icon: "globe") {
                Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant)
            }
            .contentShape(Rectangle())
            .onTapGesture { showLanguage = true }

            M3SectionTitle(text: L("set_sec_defaults"))
            M3ListRow(title: L("as_defaults"), subtitle: L("as_defaults_sub"), icon: "slider.horizontal.3") {
                Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                defaults = prefs.defaultsForNewSystems
                showDefaults = true
            }

            M3SectionTitle(text: L("set_sec_about"))
            M3ListRow(title: L("as_check_updates"), subtitle: updateStatus ?? L("as_check_updates_sub"), icon: "arrow.triangle.2.circlepath") {
                if checking { ProgressView() } else { Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant) }
            }
            .contentShape(Rectangle())
            .onTapGesture { checkUpdates() }
            M3ListRow(title: L("set_license"), subtitle: "GPL-3.0", icon: "doc.text") { EmptyView() }
            M3ListRow(title: L("as_about"), subtitle: "AEmulator Plus \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")", icon: "info.circle") { EmptyView() }
            Link(destination: URL(string: "https://github.com/somerandomusernam2/AEmulator-Plus")!) {
                M3ListRow(title: "GitHub", subtitle: "somerandomusernam2/AEmulator-Plus", icon: "link") { EmptyView() }
            }
            Text(L("set_about_text")).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
        }
        .sheet(isPresented: $showLanguage) {
            LanguagePicker(selected: prefs.language) { code in
                prefs.language = code
                showLanguage = false
            }
        }
        .sheet(isPresented: $showDefaults) {
            VmSettingsEditor(settings: $defaults, name: $defaultsName, section: $defaultsSection,
                             title: L("as_defaults"), subtitle: L("as_defaults_sub"),
                             onClose: { showDefaults = false },
                             onSave: {
                                 prefs.defaultsForNewSystems = defaults
                                 showDefaults = false
                             })
        }
    }

    private func checkUpdates() {
        checking = true
        updateStatus = L("set_checking")
        let url = URL(string: "https://api.github.com/repos/somerandomusernam2/AEmulator-Plus/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("AEmulatorPlus-iOS", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, error in
            Task { @MainActor in
                checking = false
                if let data,
                   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let tag = object["tag_name"] as? String {
                    updateStatus = LF("set_update_available", tag)
                } else {
                    updateStatus = error == nil ? L("set_up_to_date") : L("set_update_failed")
                }
                prefs.lastUpdateCheck = Date().timeIntervalSince1970
            }
        }.resume()
    }
}

struct LanguagePicker: View {
    @Environment(\.m3) private var m3
    @Environment(\.dismiss) private var dismiss
    let selected: String
    var onSelect: (String) -> Void
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(AppPrefs.languages.filter {
                    query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.code.localizedCaseInsensitiveContains(query)
                }, id: \.code) { language in
                    Button {
                        onSelect(language.code)
                    } label: {
                        HStack {
                            Text(language.code.isEmpty ? L("as_lang_system") : language.name)
                            Spacer()
                            if language.code == selected {
                                Image(systemName: "checkmark").foregroundStyle(m3.primary)
                            }
                        }
                    }
                }
            }
            .searchable(text: $query)
            .navigationTitle(L("as_language"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("cancel")) { dismiss() }
                }
            }
        }
    }
}
