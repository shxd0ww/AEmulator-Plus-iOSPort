// Port of app/aemu/core/GuestImage.kt: the imported firmware and its per-machine settings.
import Foundation

enum GuestArch: String, Codable {
    case arm, arm64, x86
}

enum EngineKind: String, Codable {
    case qemu, native, legacy
}

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

/// Mirrors the Kotlin `VmSettings` data class. Every default matches the Android source.
struct VmSettings: Codable, Equatable {
    var width: Int = 540
    var height: Int = 960
    var density: Int = 240
    var gpu: Bool = true
    var hwui: Bool = true
    var jit: Bool = true
    var fullDexopt: Bool = false
    var fbHz: Int = 60
    var touchHz: Int = 60
    var netProxy: Bool = true
    var netDebug: Bool = false
    var vpn: Bool = true
    var lowRam: Bool = false
    var memoryMode: String = "medium"
    var showFrame: Bool = false
    var showNavBar: Bool = true
    var hideMenuButton: Bool = false
    var navButtons: String = "back,home,recents,menu"
    var trackball: Bool = false
    var trackballDpad: Bool = false
    var trackballStepDp: Int = 18
    var mouse: Bool = false
    var keyboard: Bool = false
    var keypad: Bool = false
    var spen: Bool = false
    var xperiaPlay: Bool = false
    var keepScreenOn: Bool = true
    var showLed: Bool = true
    var vibration: Bool = true
    var hostBattery: Bool = true
    var folderShare: Bool = false
    var camera: Bool = false
    var microphone: Bool = false
    var fingerprint: Bool = true
    var bluetooth: Bool = false
    var bluetoothEmulated: Bool = false
    var nfc: Bool = false
    var gps: Bool = false
    var sfTombstone: Bool = false
    var motionSensors: Bool = false
    var disableSensors: Bool? = nil
    var guestNavBar: Bool = false
    var gyroLock: Int = 0
    var hostResolution: Bool = false
    var skinResolution: Bool = false
    var scale1x: Bool = false
    var skipSetupWizard: Bool = false
    var disableGoogleApps: Bool = false
    var mtMode: Int = 0
    var legacyEngine: Bool = false
    var ramMb: Int = 0
    var storageGb: Int = 0
    var storageType: String = ""
    var sdSource: String = ""
    var sdSizeMb: Int = 16000
    var sdDir: String = ""
    var sdImage: String = ""
    var sdBrand: String = ""
    var sdKind: String = ""
    var spoofTreble: Bool = false
    var spoofSar: Bool = false
    var ramType: String = ""
    var radio: Bool = true
    var native32: Bool = false
    var translate32: Bool = true
    var imei: String = ""
    var serial: String = ""
    var bootProps: String = ""
    var kernel: String = ""
    var kernelBranch: String = ""
    var kernelCommit: String = ""
    var kernelUser: String = ""
    var kernelHost: String = ""
    var kernelCompiler: String = ""
    var kernelBuild: String = ""
    var kernelFlags: String = ""
    var kernelDate: String = ""
    var baseband: String = ""
    var networkType: Int = 0
    var cdma: Bool? = nil
    var qemuArgs: String = ""
    var straceServices: String = ""
    var hardware: String = ""
    var soc: String = ""
    var wifi: Bool = false
    var wifiSsid: String = "AEmulator"
    var wifiPassword: String = ""
    var wifiAutoConnect: Bool = true
    var wifiSpeed: String = ""
    var wifiSecurity: String = "none"
    var wifiBand: String = "dual"
    var wifiStandard: String = "auto"
    var wifiSignal: Int = 4
    var recoveryInstalled: Bool = false
    var adbNet: Bool = false
    var refreshMode: String = "host"
    var refreshHz: Int = 60
    var artBootImage: Bool = true
    var disableWatchdog: Bool = false
    var skipPermissionWait: Bool = false

    static let defaultSerial = "AEMU00000000"
    static let defaultKernel = "3.0.31-aemu"

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VmSettings()
        width = c.value(.width, d.width)
        height = c.value(.height, d.height)
        density = c.value(.density, d.density)
        gpu = c.value(.gpu, d.gpu)
        hwui = c.value(.hwui, d.hwui)
        jit = c.value(.jit, d.jit)
        fullDexopt = c.value(.fullDexopt, d.fullDexopt)
        fbHz = c.value(.fbHz, d.fbHz)
        touchHz = c.value(.touchHz, d.touchHz)
        netProxy = c.value(.netProxy, d.netProxy)
        netDebug = c.value(.netDebug, d.netDebug)
        vpn = c.value(.vpn, d.vpn)
        lowRam = c.value(.lowRam, d.lowRam)
        memoryMode = c.value(.memoryMode, d.memoryMode)
        showFrame = c.value(.showFrame, d.showFrame)
        showNavBar = c.value(.showNavBar, d.showNavBar)
        hideMenuButton = c.value(.hideMenuButton, d.hideMenuButton)
        navButtons = c.value(.navButtons, d.navButtons)
        trackball = c.value(.trackball, d.trackball)
        trackballDpad = c.value(.trackballDpad, d.trackballDpad)
        trackballStepDp = c.value(.trackballStepDp, d.trackballStepDp)
        mouse = c.value(.mouse, d.mouse)
        keyboard = c.value(.keyboard, d.keyboard)
        keypad = c.value(.keypad, d.keypad)
        spen = c.value(.spen, d.spen)
        xperiaPlay = c.value(.xperiaPlay, d.xperiaPlay)
        keepScreenOn = c.value(.keepScreenOn, d.keepScreenOn)
        showLed = c.value(.showLed, d.showLed)
        vibration = c.value(.vibration, d.vibration)
        hostBattery = c.value(.hostBattery, d.hostBattery)
        folderShare = c.value(.folderShare, d.folderShare)
        camera = c.value(.camera, d.camera)
        microphone = c.value(.microphone, d.microphone)
        fingerprint = c.value(.fingerprint, d.fingerprint)
        bluetooth = c.value(.bluetooth, d.bluetooth)
        bluetoothEmulated = c.value(.bluetoothEmulated, d.bluetoothEmulated)
        nfc = c.value(.nfc, d.nfc)
        gps = c.value(.gps, d.gps)
        sfTombstone = c.value(.sfTombstone, d.sfTombstone)
        motionSensors = c.value(.motionSensors, d.motionSensors)
        disableSensors = (try? c.decodeIfPresent(Bool.self, forKey: .disableSensors)) ?? nil
        guestNavBar = c.value(.guestNavBar, d.guestNavBar)
        gyroLock = c.value(.gyroLock, d.gyroLock)
        hostResolution = c.value(.hostResolution, d.hostResolution)
        skinResolution = c.value(.skinResolution, d.skinResolution)
        scale1x = c.value(.scale1x, d.scale1x)
        skipSetupWizard = c.value(.skipSetupWizard, d.skipSetupWizard)
        disableGoogleApps = c.value(.disableGoogleApps, d.disableGoogleApps)
        mtMode = c.value(.mtMode, d.mtMode)
        legacyEngine = c.value(.legacyEngine, d.legacyEngine)
        ramMb = c.value(.ramMb, d.ramMb)
        storageGb = c.value(.storageGb, d.storageGb)
        storageType = c.value(.storageType, d.storageType)
        sdSource = c.value(.sdSource, d.sdSource)
        sdSizeMb = c.value(.sdSizeMb, d.sdSizeMb)
        sdDir = c.value(.sdDir, d.sdDir)
        sdImage = c.value(.sdImage, d.sdImage)
        sdBrand = c.value(.sdBrand, d.sdBrand)
        sdKind = c.value(.sdKind, d.sdKind)
        spoofTreble = c.value(.spoofTreble, d.spoofTreble)
        spoofSar = c.value(.spoofSar, d.spoofSar)
        ramType = c.value(.ramType, d.ramType)
        radio = c.value(.radio, d.radio)
        native32 = c.value(.native32, d.native32)
        translate32 = c.value(.translate32, d.translate32)
        imei = c.value(.imei, d.imei)
        serial = c.value(.serial, d.serial)
        bootProps = c.value(.bootProps, d.bootProps)
        kernel = c.value(.kernel, d.kernel)
        kernelBranch = c.value(.kernelBranch, d.kernelBranch)
        kernelCommit = c.value(.kernelCommit, d.kernelCommit)
        kernelUser = c.value(.kernelUser, d.kernelUser)
        kernelHost = c.value(.kernelHost, d.kernelHost)
        kernelCompiler = c.value(.kernelCompiler, d.kernelCompiler)
        kernelBuild = c.value(.kernelBuild, d.kernelBuild)
        kernelFlags = c.value(.kernelFlags, d.kernelFlags)
        kernelDate = c.value(.kernelDate, d.kernelDate)
        baseband = c.value(.baseband, d.baseband)
        networkType = c.value(.networkType, d.networkType)
        cdma = (try? c.decodeIfPresent(Bool.self, forKey: .cdma)) ?? nil
        qemuArgs = c.value(.qemuArgs, d.qemuArgs)
        straceServices = c.value(.straceServices, d.straceServices)
        hardware = c.value(.hardware, d.hardware)
        soc = c.value(.soc, d.soc)
        wifi = c.value(.wifi, d.wifi)
        wifiSsid = c.value(.wifiSsid, d.wifiSsid)
        wifiPassword = c.value(.wifiPassword, d.wifiPassword)
        wifiAutoConnect = c.value(.wifiAutoConnect, d.wifiAutoConnect)
        wifiSpeed = c.value(.wifiSpeed, d.wifiSpeed)
        wifiSecurity = c.value(.wifiSecurity, d.wifiSecurity)
        wifiBand = c.value(.wifiBand, d.wifiBand)
        wifiStandard = c.value(.wifiStandard, d.wifiStandard)
        wifiSignal = c.value(.wifiSignal, d.wifiSignal)
        recoveryInstalled = c.value(.recoveryInstalled, d.recoveryInstalled)
        adbNet = c.value(.adbNet, d.adbNet)
        refreshMode = c.value(.refreshMode, d.refreshMode)
        refreshHz = c.value(.refreshHz, d.refreshHz)
        artBootImage = c.value(.artBootImage, d.artBootImage)
        disableWatchdog = c.value(.disableWatchdog, d.disableWatchdog)
        skipPermissionWait = c.value(.skipPermissionWait, d.skipPermissionWait)
    }

    /// /proc/version text built from the kernel fields (VmSettings.procVersion).
    var procVersion: String {
        if kernel.hasPrefix("Linux version") { return kernel }
        let release = kernel.isEmpty ? VmSettings.defaultKernel : kernel
        var version = release
        if !kernelBranch.isEmpty { version += "-" + kernelBranch }
        if !kernelCommit.isEmpty { version += "-g" + kernelCommit }
        let user = kernelUser.isEmpty ? "aemu" : kernelUser
        let host = kernelHost.isEmpty ? "aemu" : kernelHost
        let compiler = kernelCompiler.isEmpty ? "gcc version 4.6" : kernelCompiler
        let build = kernelBuild.isEmpty ? "1" : kernelBuild
        let flags = kernelFlags.isEmpty ? "SMP PREEMPT" : kernelFlags
        let date = kernelDate.isEmpty ? "Thu Jan 1 00:00:00 UTC 2026" : kernelDate
        return "Linux version \(version) (\(user)@\(host)) (\(compiler)) #\(build) \(flags) \(date)"
    }

    /// SensorHalApi.sensorsOff: the guest runs without sensors (explicit choice, else Wear SDK auto).
    func sensorsOff(api: Int, skin: String, brand: String) -> Bool {
        if let disableSensors { return disableSensors }
        let wear = skin.lowercased().hasPrefix("wear") || brand.lowercased() == "google"
        return wear && api >= 24
    }
}

struct GuestImage: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var release: String
    var api: Int
    var brand: String
    var model: String
    var skin: String
    var engine: String = EngineKind.qemu.rawValue
    var abi: String = "armeabi-v7a"
    var arch: String = GuestArch.arm.rawValue
    var settings: VmSettings
    var createdAt: Double
    var sizeBytes: Int64 = 0
    var sourceName: String = ""
    var runtime: String = "dalvik"
    var warnings: [String] = []
    var lastBootMs: Int64 = 0
    var bootCount: Int = 0
    var baseId: String = ""
    var buildId: String = ""
    var oneTimeNote: String = ""
    var dir: String = ""

    var displayVersion: String {
        "Android \(release) (API \(api))" + (buildId.isEmpty ? "" : " (Build \(buildId))")
    }

    var sensorsOff: Bool {
        settings.sensorsOff(api: api, skin: skin, brand: brand)
    }

    static func make(name: String, release: String, api: Int, brand: String, model: String,
                     skin: String, buildId: String, arch: GuestArch, settings: VmSettings,
                     sizeBytes: Int64, sourceName: String, dir: String, warnings: [String]) -> GuestImage {
        var image = GuestImage(id: UUID().uuidString, name: name, release: release, api: api, brand: brand,
                   model: model, skin: skin,
                   engine: arch == .arm64 ? EngineKind.native.rawValue : EngineKind.qemu.rawValue,
                   abi: arch == .arm64 ? "arm64-v8a" : "armeabi-v7a",
                   arch: arch.rawValue, settings: settings, createdAt: Date().timeIntervalSince1970 * 1000,
                   sizeBytes: sizeBytes, sourceName: sourceName, runtime: api >= 21 ? "art" : "dalvik",
                   warnings: warnings, dir: dir)
        image.buildId = buildId
        return image
    }
}

// MARK: - Library arrangement (order + folders), port of LibraryFolders.kt

struct LibFolder: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var open: Bool = true
    var roms: [String] = []
}

struct LibraryLayout: Codable, Equatable {
    var order: [String] = []
    var folders: [LibFolder] = []

    func folder(of rom: String) -> LibFolder? { folders.first(where: { $0.roms.contains(rom) }) }

    func isFolder(_ id: String) -> Bool { folders.contains(where: { $0.id == id }) }

    /// Keeps `order` in sync with the images that exist, appending new ones at the end.
    mutating func sync(_ images: [GuestImage]) {
        let ids = images.map(\.id)
        order = order.filter { ids.contains($0) }
        for id in ids where !order.contains(id) { order.append(id) }
        for i in folders.indices {
            folders[i].roms = folders[i].roms.filter { ids.contains($0) }
        }
    }

    mutating func createFolder(name: String, rom: String?) -> String {
        let folder = LibFolder(id: UUID().uuidString, name: name, open: true,
                               roms: rom.map { [$0] } ?? [])
        folders.append(folder)
        if let rom { order.removeAll { $0 == rom } }
        return folder.id
    }

    mutating func move(_ rom: String, toFolder folderId: String) {
        for i in folders.indices { folders[i].roms.removeAll { $0 == rom } }
        guard let index = folders.firstIndex(where: { $0.id == folderId }) else { return }
        order.removeAll { $0 == rom }
        folders[index].roms.append(rom)
        folders[index].open = true
    }

    mutating func removeFromFolder(_ rom: String) {
        for i in folders.indices { folders[i].roms.removeAll { $0 == rom } }
        if !order.contains(rom) { order.append(rom) }
    }

    mutating func deleteFolder(_ id: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        let roms = folders[index].roms
        folders.remove(at: index)
        order.append(contentsOf: roms.filter { !order.contains($0) })
    }

    mutating func moveRom(_ rom: String, before target: String?) {
        removeFromFolder(rom)
        order.removeAll { $0 == rom }
        if let target, let index = order.firstIndex(of: target) {
            order.insert(rom, at: index)
        } else {
            order.append(rom)
        }
    }
}

// MARK: - Import state (LibraryModel.ImportState)

struct ImportState: Equatable {
    var file: String = ""
    var active: Bool = false
    var progress: Double? = nil
    var step: String = ""
    var error: String? = nil
    var done: GuestImage? = nil
    var warnings: [String] = []
}
