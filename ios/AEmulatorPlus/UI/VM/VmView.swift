// The machine screen: guest display, themed navigation bar, floating volume/power keys, the ⋮ menu,
// the power menu, the log viewer and the device dialogs (VmActivity.kt, SunsetControls).
import SwiftUI
import Photos
import Combine

struct VmView: View {
    @EnvironmentObject private var model: LibraryModel
    @EnvironmentObject private var prefs: AppPrefs
    @Environment(\.m3) private var m3
    @Environment(\.dismiss) private var dismiss

    let image: GuestImage
    @StateObject private var engine: EngineBridge

    @State private var showMenu = false
    @State private var showLogs = false
    @State private var showPower = false
    @State private var showBattery = false
    @State private var showSms = false
    @State private var showFingerprint = false
    @State private var showRotate = false
    @State private var bootSeconds = 0
    @State private var logs = ""
    @State private var showChrome = true
    @State private var batteryLevel: Double = 0.8
    @State private var charging = true
    @State private var smsFrom = ""
    @State private var smsBody = ""
    @State private var fingerId = 1
    @State private var toast: String? = nil
    @State private var startError: String? = nil

    init(image: GuestImage) {
        self.image = image
        let width = image.settings.hostResolution ? 1080 : image.settings.width
        let height = image.settings.hostResolution ? 1920 : image.settings.height
        _engine = StateObject(wrappedValue: EngineBridge(image: image, width: width, height: height))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { proxy in
                let area = proxy.size
                VStack(spacing: 0) {
                    if showChrome { statusBar }
                    ZStack {
                        guestScreen(in: area)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if image.settings.showNavBar && showChrome { navigationBar }
                }
            }
            .padding(.top, showChrome ? 4 : 0)
            if showChrome {
                HStack {
                    Spacer()
                    VStack(spacing: 10) {
                        M3IconButton(icon: "line.3.horizontal", label: L("menu"), filled: false) { showMenu = true }
                            .background(.black.opacity(0.45)).clipShape(Circle())
                        volumeKeys
                    }
                    .padding(.trailing, 8)
                }
                .padding(.top, 44)
                .frame(maxHeight: .infinity, alignment: .top)
            }
            if let toast {
                VStack {
                    Spacer()
                    M3Snackbar(text: toast).padding(.bottom, 120)
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            model.runningIds.insert(image.id)
            UIApplication.shared.isIdleTimerDisabled = image.settings.keepScreenOn
            if let error = engine.start() {
                startError = error
            }
            engine.setPaused(false)
        }
        .onDisappear {
            engine.stop()
            model.runningIds.remove(image.id)
            UIApplication.shared.isIdleTimerDisabled = false
            model.recordBoot(image, milliseconds: Int64(engine.uptime * 1000))
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            bootSeconds += 1
            logs = engine.log()
        }
        .sheet(isPresented: $showMenu) { menuSheet }
        .sheet(isPresented: $showLogs) { logsSheet }
        .sheet(isPresented: $showPower) { powerSheet }
        .sheet(isPresented: $showBattery) { batterySheet }
        .sheet(isPresented: $showSms) { smsSheet }
        .sheet(isPresented: $showFingerprint) { fingerprintSheet }
        .sheet(isPresented: $showRotate) { rotateSheet }
        .overlay {
            if let startError {
                M3Dialog(title: L("failed_start"), confirmTitle: L("close"), confirm: { dismiss() }) {
                    Text(startError)
                }
                .background(Color.black.opacity(0.6).ignoresSafeArea())
            }
        }
    }

    // MARK: guest screen

    private func guestScreen(in area: CGSize) -> some View {
        let guestWidth = CGFloat(engine.width)
        let guestHeight = CGFloat(engine.height)
        let scale = min(area.width / guestWidth, area.height / guestHeight)
        return ZStack {
            if EngineBridge.metalAvailable {
                MetalScreen(engine: engine)
                    .aspectRatio(guestWidth / guestHeight, contentMode: .fit)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                engine.touch(action: 2, x: Int(value.location.x / scale),
                                             y: Int(value.location.y / scale))
                            }
                            .onEnded { value in
                                engine.touch(action: 1, x: Int(value.location.x / scale),
                                             y: Int(value.location.y / scale))
                            }
                    )
            } else if let frame = engine.frame {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(guestWidth / guestHeight, contentMode: .fit)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                engine.touch(action: 2, x: Int(value.location.x / scale),
                                             y: Int(value.location.y / scale))
                            }
                            .onEnded { value in
                                engine.touch(action: 1, x: Int(value.location.x / scale),
                                             y: Int(value.location.y / scale))
                            }
                    )
            } else {
                bootScreen
            }
            if !engine.booted && !engine.hasScanout {
                bootScreen
            }
        }
        .onTapGesture { if !showChrome { withAnimation { showChrome = true } } }
    }

    private var bootScreen: some View {
        VStack(spacing: 18) {
            if let logo = UIImage(named: "logo") {
                Image(uiImage: logo).resizable().scaledToFit().frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                Image(systemName: "apps.iphone").font(.system(size: 60)).foregroundStyle(.white)
            }
            Text(L("st_booting").replacingOccurrences(of: "%1$ld", with: "\(bootSeconds)"))
                .font(AppFont.titleMedium).foregroundStyle(.white)
            M3Progress(value: nil).frame(width: 180)
            if engine.failed {
                Text(engine.status).font(AppFont.bodySmall).foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            } else {
                Text(L("first_boot_hint")).font(AppFont.bodySmall)
                    .foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Text(engine.status.isEmpty ? "\(image.displayVersion)" : engine.status)
                    .font(AppFont.mono).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "apps.iphone").font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
            Text(image.name).font(AppFont.labelLarge).foregroundStyle(.white).lineLimit(1)
            Spacer()
            Text(engine.booted ? "\(Int(engine.fps)) fps" : LF("vm_booting_short", bootSeconds))
                .font(AppFont.labelSmall).foregroundStyle(.white.opacity(0.75))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55))
    }

    private var navigationBar: some View {
        HStack(spacing: 28) {
            navButton("chevron.left", L("back")) { engine.key(4, down: true); engine.key(4, down: false) }
            navButton("circle", L("home")) { engine.key(3, down: true); engine.key(3, down: false) }
            navButton("square", L("recents")) { engine.key(187, down: true); engine.key(187, down: false) }
            if !image.settings.hideMenuButton {
                navButton("line.3.horizontal", L("menu")) { showMenu = true }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(prefs.navbarStyle == "original" ? Color.black : Color(hex: 0x101014))
    }

    private func navButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 52, height: 40)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var volumeKeys: some View {
        VStack(spacing: 8) {
            keyPill("speaker.plus.fill", L("vol_up")) { engine.volume(up: true) }
            keyPill("speaker.minus.fill", L("vol_down")) { engine.volume(up: false) }
            keyPill("power", L("power")) { showPower = true }
                .simultaneousGesture(LongPressGesture(minimumDuration: 1.2).onEnded { _ in engine.power(longPress: true) })
        }
    }

    private func keyPill(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.55))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: menu

    private var menuSheet: some View {
        M3Sheet(title: L("menu"), onClose: { showMenu = false }) {
            menuRow("power", L("m_power_menu")) { showMenu = false; showPower = true }
            menuRow("arrow.triangle.2.circlepath", L("m_reboot")) { showMenu = false; showPower = true }
            menuRow("rotate.right", L("m_rotate_screen")) { showMenu = false; showRotate = true }
            menuRow("keyboard", L("m_keyboard")) { showMenu = false; showToast(L("m_keyboard")) }
            menuRow("doc.on.clipboard", L("m_paste")) {
                if let text = UIPasteboard.general.string, !text.isEmpty {
                    for scalar in text.unicodeScalars { engine.key(Int(scalar.value), down: true); engine.key(Int(scalar.value), down: false) }
                    showToast(L("m_paste"))
                } else {
                    showToast(L("m_clip_empty"))
                }
                showMenu = false
            }
            menuRow("message", L("m_sms")) { showMenu = false; showSms = true }
            menuRow("battery.75", L("m_battery")) { showMenu = false; showBattery = true }
            menuRow("touchid", L("m_fingerprint")) { showMenu = false; showFingerprint = true }
            menuRow("camera", L("m_screenshot")) { showMenu = false; screenshot() }
            menuRow("arrow.down.doc", L("m_save_logs")) { showMenu = false; saveLogs() }
            menuRow("gearshape", L("m_settings")) { showMenu = false; model.activeImage = nil; dismiss() }
            menuRow("text.alignleft", L("log")) { showMenu = false; showLogs = true }
            menuRow("xmark.circle", L("m_minimize")) { showMenu = false; engine.setPaused(true); dismiss() }
        }
    }

    private func menuRow(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        M3ListRow(title: title, icon: icon, action: action) { EmptyView() }
    }

    private var logsSheet: some View {
        M3Sheet(title: L("log"), onClose: { showLogs = false }) {
            HStack {
                M3Button(title: L("log_copy"), style: .tonal) {
                    UIPasteboard.general.string = logs
                    showToast(L("log_copied"))
                }
                M3Button(title: L("log_export"), style: .tonal) { saveLogs() }
                Spacer()
                M3Button(title: L("m_shell_clear"), style: .text) { engine.clearLog(); logs = "" }
            }
            ScrollView {
                Text(logs.isEmpty ? L("st_preparing") : logs)
                    .font(AppFont.mono)
                    .foregroundStyle(m3.onSurface)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 420)
            .padding(10)
            .background(m3.surfaceContainerHighest)
            .clipShape(RoundedRectangle(cornerRadius: AppShape.small, style: .continuous))
            Text("\(engine.instructions) instructions · \(Int(engine.fps)) fps")
                .font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
        }
    }

    private var powerSheet: some View {
        M3Sheet(title: L("m_power_menu"), onClose: { showPower = false }) {
            M3Button(title: L("power"), icon: "power", style: .tonal) {
                engine.power(longPress: false)
                showPower = false
                showToast(L("power"))
            }
            M3Button(title: L("shutdown"), icon: "power.circle", style: .tonal) {
                engine.power(longPress: true)
                showPower = false
            }
            M3Button(title: L("m_reboot"), icon: "arrow.triangle.2.circlepath", style: .tonal) {
                engine.rotate(0)
                engine.power(longPress: true)
                showPower = false
            }
            M3Button(title: L("m_reboot_recovery"), icon: "wrench.and.screwdriver", style: .tonal) {
                engine.power(longPress: true)
                showPower = false
            }
            M3Button(title: L("cancel"), style: .text) { showPower = false }
        }
    }

    private var batterySheet: some View {
        M3Sheet(title: L("m_battery"), onClose: { showBattery = false }) {
            if image.api < 9 { Text(L("m_battery_old_note")).font(AppFont.bodySmall) }
            HStack {
                Text(L("m_battery")).font(AppFont.bodyMedium)
                Slider(value: $batteryLevel, in: 0...1)
            }
            M3SwitchRow(title: L("m_charging"), isOn: $charging)
            M3SwitchRow(title: L("m_host_battery"), isOn: .constant(image.settings.hostBattery))
            HStack {
                M3Button(title: L("m_apply"), style: .filled) {
                    engine.key(0, down: true)
                    showBattery = false
                    showToast("\(Int(batteryLevel * 100))%")
                }
                M3Button(title: L("m_reset"), style: .text) {
                    batteryLevel = 0.8
                    charging = true
                }
            }
        }
    }

    private var smsSheet: some View {
        M3Sheet(title: L("m_sms"), onClose: { showSms = false }) {
            M3TextField(label: L("m_sms_from"), text: $smsFrom, supporting: L("m_sms_sender_hint"))
            M3TextField(label: L("m_sms_body"), text: $smsBody)
            M3Button(title: L("m_send"), icon: "paperplane", style: .filled) {
                let payload = "\(smsFrom)|\(smsBody)"
                let bytes = Array(payload.utf8)
                for (index, byte) in bytes.enumerated() {
                    engine.key(1000 + Int(byte), down: index == 0)
                }
                showSms = false
                showToast(L("m_sms_sent"))
            }
        }
    }

    private var fingerprintSheet: some View {
        M3Sheet(title: L("m_fingerprint"), onClose: { showFingerprint = false }) {
            Text(L("m_fingerprint_hint")).font(AppFont.bodySmall)
            HStack {
                Text(L("m_fingerprint_id")).font(AppFont.bodyMedium)
                Spacer()
                Stepper("\(fingerId)", value: $fingerId, in: 1...5)
            }
            M3Button(title: L("m_fingerprint_match"), style: .tonal) {
                engine.key(2000 + fingerId, down: true)
                showFingerprint = false
                showToast(LF("m_fingerprint_match_sent", fingerId))
            }
            M3Button(title: L("m_fingerprint_reject"), style: .tonal) {
                engine.key(2100 + fingerId, down: true)
                showFingerprint = false
                showToast(L("m_fingerprint_reject_sent"))
            }
            M3Button(title: L("m_fingerprint_enroll"), style: .text) {
                engine.key(2200 + fingerId, down: true)
                showFingerprint = false
                showToast(LF("m_fingerprint_enrolled", fingerId))
            }
            M3Button(title: L("m_fingerprint_remove"), style: .text) {
                engine.key(2300 + fingerId, down: true)
                showFingerprint = false
                showToast(LF("m_fingerprint_removed", fingerId))
            }
        }
    }

    private var rotateSheet: some View {
        M3Sheet(title: L("m_rotate_screen"), onClose: { showRotate = false }) {
            M3Button(title: "0°", style: .tonal) { engine.rotate(0); showRotate = false }
            M3Button(title: "90°", style: .tonal) { engine.rotate(90); showRotate = false }
            M3Button(title: "180°", style: .tonal) { engine.rotate(180); showRotate = false }
            M3Button(title: "270°", style: .tonal) { engine.rotate(270); showRotate = false }
            Text(L("m_rotate_simulated")).font(AppFont.bodySmall)
        }
    }

    // MARK: actions

    private func showToast(_ text: String) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation { toast = nil }
        }
    }

    private func screenshot() {
        guard let frame = engine.captureImage() ?? engine.frame else {
            showToast(L("m_failed"))
            return
        }
        let ui = UIImage(cgImage: frame)
        PHPhotoLibrary.requestAuthorization { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: ui)
            } completionHandler: { success, _ in
                Task { @MainActor in
                    showToast(success ? LF("m_screenshot_saved", "Photos") : L("m_failed"))
                }
            }
        }
    }

    private func saveLogs() {
        let text = engine.log()
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aemu-\(Int(Date().timeIntervalSince1970)).log")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            showToast(LF("m_save_logs_ok", url.lastPathComponent))
        } catch {
            showToast(LF("m_save_logs_fail", error.localizedDescription))
        }
    }
}
