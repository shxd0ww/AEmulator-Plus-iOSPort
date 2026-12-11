import Foundation

/// A ROM after the generic importer has converted its userland to a raw disk
/// image and assembled a replacement initramfs. Nothing here executes the
/// ROM's vendor kernel; it is only parsed for architecture and hardware names.
public struct PreparedGuest: Sendable {
    public var format: FirmwareFormat
    public var report: RomReport
    public var profile: HardwareProfile
    public var kernel: KernelSelection
    public var kernelURL: URL?
    public var systemImageURL: URL?
    public var initrdURL: URL
    public var dataImageURL: URL
    public var cmdline: String
    public var hardware: String
    public var notes: [String]
    public var isDirectISO: Bool
    public var settings: RomSettings

    public init(format: FirmwareFormat, report: RomReport, profile: HardwareProfile,
                kernel: KernelSelection, kernelURL: URL?, systemImageURL: URL?,
                initrdURL: URL, dataImageURL: URL, cmdline: String, hardware: String,
                notes: [String], isDirectISO: Bool, settings: RomSettings) {
        self.format = format
        self.report = report
        self.profile = profile
        self.kernel = kernel
        self.kernelURL = kernelURL
        self.systemImageURL = systemImageURL
        self.initrdURL = initrdURL
        self.dataImageURL = dataImageURL
        self.cmdline = cmdline
        self.hardware = hardware
        self.notes = notes
        self.isDirectISO = isDirectISO
        self.settings = settings
    }
}

public enum GenericBootError: Error, LocalizedError {
    case unsupported(String)
    case noUserland(String)
    case missingKernel(String)
    case conversion(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let reason): return "ROM unsupported: \(reason)"
        case .noUserland(let reason): return "ROM unsupported: no system userland found (\(reason))."
        case .missingKernel(let family): return "Kernel \(family) is not bundled in this build."
        case .conversion(let reason): return "ROM conversion failed: \(reason)"
        }
    }
}

/// One generic pipeline for every firmware container. Containers are reduced
/// to either a direct bootable ISO, a raw system image, or a system tree that
/// is packed into an ext2 image. Vendor kernels are never passed to QEMU.
public enum GenericBootPipeline {
    private struct Userland {
        var entries: [SystemImageEntry]
        var read: (SystemImageEntry) throws -> Data
        var directImage: URL?
        var vendorInit: Data?
        var vendorUeventd: Data? = nil
        var ramdiskEntries: [CpioEntry]
        var bootCommandLine: String
        var hardware: String?
        var buildProp: String? = nil
    }

    private struct Archive {
        var names: [String]
        var read: (String) throws -> Data
        var attributes: (String) -> UInt32
        var size: (String) -> Int
        var isDirectory: (String) -> Bool
    }

    public static func prepare(
        romURL: URL,
        outputDirectory: URL,
        kernelURL: URL?,
        assets: BootRamdiskAssets,
        settings: RomSettings = RomSettings(),
        acceleration: AccelerationKind = .tcgJIT
    ) throws -> PreparedGuest {
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let report = try RomInspector.inspect(url: romURL)
        let selectedProfile = HardwareProfileStore.select(for: report)
        let effective = selectedProfile.effective(acceleration: acceleration, settings: settings)
        let profile = effective.profile
        var settings = effective.settings
        let tuning = effective.tuning
        let kernel = KernelMatrix.select(for: report)
        var notes = report.findings
        if acceleration == .tciInterpreter {
            notes.append("No JIT: using light boot profile (smp=\(profile.cpuCores), \(profile.memoryMB) MB, \(settings.width)x\(settings.height)).")
        }
        if let kernelURL {
            notes.append("Bundled replacement kernel: \(kernelURL.lastPathComponent) (\(kernel.family)).")
        } else if !kernel.isAvailable {
            notes.append("Kernel family \(kernel.family) is \(kernel.status); this build has no matching bundled kernel.")
        }
        let hardware = detectHardware(report: report, romURL: romURL)

        if report.format == .androidX86ISO {
            let empty = Userland(entries: [], read: { _ in Data() }, directImage: nil,
                                 vendorInit: nil, ramdiskEntries: [], bootCommandLine: "", hardware: hardware,
                                 buildProp: nil)
            settings = settings.resolvingAutomaticDisplay(profile: profile, buildProp: nil)
            let initrd = try makeInitrd(outputDirectory: outputDirectory, userland: empty, assets: assets,
                                        hardware: hardware, tuning: tuning, settings: settings,
                                        nonFatalCriticalServices: settings.nonFatalCriticalServices ?? true)
            let data = try makeDataImage(outputDirectory: outputDirectory)
            return PreparedGuest(format: report.format, report: report, profile: profile, kernel: kernel,
                                 kernelURL: kernelURL, systemImageURL: nil, initrdURL: initrd,
                                 dataImageURL: data, cmdline: x86CommandLine(hardware: hardware, settings: settings),
                                 hardware: hardware, notes: notes, isDirectISO: true, settings: settings)
        }

        var userland = try extractUserland(romURL: romURL, report: report, outputDirectory: outputDirectory)
        settings = settings.resolvingAutomaticDisplay(profile: profile, buildProp: userland.buildProp)
        applyBootTuning(&userland, tuning: tuning, settings: settings)
        let systemImage: URL
        if let direct = userland.directImage {
            systemImage = direct
        } else {
            guard !userland.entries.isEmpty else { throw GenericBootError.noUserland(report.format.displayName) }
            let image = outputDirectory.appendingPathComponent("system.img")
            do {
                try SystemImageBuilder.build(entries: userland.entries, read: userland.read, to: image)
            } catch {
                throw GenericBootError.conversion(error.localizedDescription)
            }
            notes.append("Packed \(userland.entries.count) userland files into \(image.lastPathComponent).")
            systemImage = image
        }
        let initrd = try makeInitrd(outputDirectory: outputDirectory, userland: userland, assets: assets,
                                    hardware: hardware, tuning: tuning, settings: settings,
                                    nonFatalCriticalServices: settings.nonFatalCriticalServices ?? true)
        let data = try makeDataImage(outputDirectory: outputDirectory)
        let cmdline = commandLine(for: profile, hardware: hardware, settings: settings)
        return PreparedGuest(format: report.format, report: report, profile: profile, kernel: kernel,
                             kernelURL: kernelURL, systemImageURL: systemImage, initrdURL: initrd,
                             dataImageURL: data, cmdline: cmdline, hardware: hardware,
                             notes: notes, isDirectISO: false, settings: settings)
    }

    // MARK: Container extraction

    private static func extractUserland(romURL: URL, report: RomReport, outputDirectory: URL) throws -> Userland {
        switch report.format {
        case .recoveryZip:
            return try extractArchive(try zipArchive(romURL), outputDirectory: outputDirectory, report: report)
        case .odinTar, .googleFactoryTgz:
            return try extractArchive(try tarArchive(romURL), outputDirectory: outputDirectory, report: report)
        case .systemImage, .sparseImage, .rawNand, .edlImage, .motorolaSbf, .htcNbh,
             .htcRuuexe, .spreadtrumPac, .otaNewDatBr:
            return try extractImageContainer(romURL: romURL, report: report, outputDirectory: outputDirectory)
        case .androidX86ISO:
            return Userland(entries: [], read: { _ in Data() }, directImage: nil, vendorInit: nil,
                            ramdiskEntries: [], bootCommandLine: "", hardware: nil, buildProp: nil)
        case .unknown:
            throw GenericBootError.unsupported("the file type was not recognised")
        }
    }

    private static func zipArchive(_ url: URL) throws -> Archive {
        let zip = try ZipArchive(url: url)
        let entries = zip.entries
        return Archive(
            names: entries.map(\.name),
            read: { name in
                guard let entry = zip.entry(named: name) else { throw GenericBootError.noUserland("missing \(name)") }
                return entry.isDirectory ? Data() : try zip.data(for: entry)
            },
            attributes: { name in zip.entry(named: name)?.externalAttributes ?? 0 },
            size: { name in zip.entry(named: name)?.uncompressedSize ?? 0 },
            isDirectory: { name in zip.entry(named: name)?.isDirectory ?? false }
        )
    }

    private static func tarArchive(_ url: URL) throws -> Archive {
        let entries = try TarArchive.parse(try Data(contentsOf: url, options: .mappedIfSafe))
        var byName: [String: TarEntry] = [:]
        for entry in entries { byName[entry.name] = entry }
        return Archive(
            names: byName.keys.sorted(),
            read: { name in byName[name]?.data ?? Data() },
            attributes: { name in UInt32(byName[name]?.mode ?? 0) << 16 },
            size: { name in byName[name]?.size ?? 0 },
            isDirectory: { name in byName[name]?.isDirectory ?? false }
        )
    }

    private static func extractArchive(_ archive: Archive, outputDirectory: URL, report: RomReport) throws -> Userland {
        let bootName = archive.names
            .filter { ["boot.img", "recovery.img", "boot_signed.img"].contains(($0 as NSString).lastPathComponent.lowercased()) }
            .sorted { $0.count < $1.count }.first
        var vendorInit: Data?
        var vendorUeventd: Data?
        var ramdiskEntries: [CpioEntry] = []
        var commandLine = ""
        var hardware: String?
        if let bootName, let data = try? archive.read(bootName), let boot = try? AndroidBootImageParser.parse(data) {
            vendorInit = try? GenericBootRamdisk.vendorInit(inRamdisk: boot.ramdisk)
            ramdiskEntries = (try? CpioArchive.parse(boot.ramdisk)) ?? []
            vendorUeventd = ramdiskEntries.first(where: {
                $0.name == "sbin/ueventd" || $0.name == "ueventd"
            })?.data
            commandLine = boot.commandLine
            hardware = hardwareName(from: commandLine) ?? hardwareName(fromRamdisk: ramdiskEntries)
        }
        let script = updaterScript(from: archive)
        let entries = try systemEntries(names: archive.names, attributes: archive.attributes,
                                        size: archive.size, isDirectory: archive.isDirectory,
                                        script: script, readArchive: { try? archive.read($0) })
        if !entries.isEmpty {
            let propEntry = entries.first {
                let lower = $0.path.lowercased()
                return lower == "build.prop" || lower.hasSuffix("/build.prop")
            }
            var buildProp: String?
            if let propEntry {
                let data = propEntry.inlineData ?? (try? archive.read(nameForSystemEntry(propEntry, names: archive.names)))
                buildProp = data.flatMap { String(data: $0, encoding: .utf8) }
            }
            return Userland(entries: entries,
                            read: { entry in
                                if let inline = entry.inlineData { return inline }
                                if let target = entry.symlinkTarget { return Data(target.utf8) }
                                return try archive.read(nameForSystemEntry(entry, names: archive.names))
                            },
                            directImage: nil, vendorInit: vendorInit, vendorUeventd: vendorUeventd,
                            ramdiskEntries: ramdiskEntries,
                            bootCommandLine: commandLine, hardware: hardware, buildProp: buildProp)
        }
        if let imageName = archive.names.first(where: { isSystemImageName($0) }),
           let data = try? archive.read(imageName) {
            let image = outputDirectory.appendingPathComponent("system.img")
            try writeImage(data, to: image, baseName: imageName)
            return Userland(entries: [], read: { _ in Data() }, directImage: image,
                            vendorInit: vendorInit, ramdiskEntries: ramdiskEntries,
                            bootCommandLine: commandLine, hardware: hardware)
        }
        throw GenericBootError.noUserland(report.format.displayName)
    }

    private static func extractImageContainer(romURL: URL, report: RomReport, outputDirectory: URL) throws -> Userland {
        let data = try Data(contentsOf: romURL, options: .mappedIfSafe)
        let name = romURL.lastPathComponent
        if report.format == .otaNewDatBr {
            return try extractOTA(romURL: romURL, outputDirectory: outputDirectory)
        }
        if FirmwareFormat.isSparse(Array(data.prefix(4))) || isExt(data) || isSuper(data) {
            let image = outputDirectory.appendingPathComponent("system.img")
            try writeImage(data, to: image, baseName: name)
            return Userland(entries: [], read: { _ in Data() }, directImage: image, vendorInit: nil,
                            ramdiskEntries: [], bootCommandLine: "", hardware: nil)
        }
        // RUU/PAC/NBH/SBF/EDL/NAND files are containers. Carve the first
        // embedded ext4, sparse, or ZIP payload. This is deliberately generic:
        // no vendor-specific offsets or device names are used.
        if let carved = FirmwareCarver.carve(data: data, baseName: name) {
            if carved.kind == .zip {
                let archive = try ZipArchive(data: carved.data)
                let a = Archive(names: archive.entries.map(\.name),
                                read: { n in
                                    guard let entry = archive.entry(named: n) else { return Data() }
                                    return entry.isDirectory ? Data() : try archive.data(for: entry)
                                },
                                attributes: { n in archive.entry(named: n)?.externalAttributes ?? 0 },
                                size: { n in archive.entry(named: n)?.uncompressedSize ?? 0 },
                                isDirectory: { n in archive.entry(named: n)?.isDirectory ?? false })
                return try extractArchive(a, outputDirectory: outputDirectory, report: report)
            }
            let image = outputDirectory.appendingPathComponent("system.img")
            try writeImage(carved.data, to: image, baseName: name)
            return Userland(entries: [], read: { _ in Data() }, directImage: image, vendorInit: nil,
                            ramdiskEntries: [], bootCommandLine: "", hardware: nil)
        }
        throw GenericBootError.unsupported("\(name) has no recognised system image inside it")
    }

    private static func extractOTA(romURL: URL, outputDirectory: URL) throws -> Userland {
        let directory = romURL.deletingLastPathComponent()
        let dat = romURL.lastPathComponent.hasSuffix(".br")
            ? directory.appendingPathComponent(romURL.lastPathComponent.replacingOccurrences(of: ".br", with: ""))
            : romURL
        guard FileManager.default.fileExists(atPath: dat.path) else {
            throw GenericBootError.unsupported("brotli system.new.dat.br needs a decompressed system.new.dat; no Brotli decoder is bundled in this build")
        }
        let transfer = directory.appendingPathComponent("system.transfer.list")
        guard FileManager.default.fileExists(atPath: transfer.path) else {
            throw GenericBootError.unsupported("system.transfer.list is missing beside \(dat.lastPathComponent)")
        }
        let image = outputDirectory.appendingPathComponent("system.img")
        try ImagePipeline.convertSystemNewDat(datURL: dat, transferURL: transfer, to: image)
        return Userland(entries: [], read: { _ in Data() }, directImage: image, vendorInit: nil,
                        ramdiskEntries: [], bootCommandLine: "", hardware: nil)
    }

    // MARK: Image conversion

    private static func writeImage(_ data: Data, to destination: URL, baseName: String) throws {
        if FirmwareFormat.isSparse(Array(data.prefix(4))) {
            let raw = try SparseImage.expand(data)
            try raw.write(to: destination)
            return
        }
        if isSuper(data) {
            let superURL = destination.deletingLastPathComponent().appendingPathComponent("super.img")
            try data.write(to: superURL)
            let parts = try SuperImage.split(fileAt: superURL, to: destination.deletingLastPathComponent())
            if let system = parts.first(where: { $0.lastPathComponent == "system.img" }) {
                if destination.path != system.path {
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.copyItem(at: system, to: destination)
                }
                return
            }
            throw GenericBootError.unsupported("super.img has no logical system partition")
        }
        try data.write(to: destination)
    }

    private static func isExt(_ data: Data) -> Bool {
        data.count > 1082 && data[1080] == 0x53 && data[1081] == 0xEF
    }

    private static func isSuper(_ data: Data) -> Bool {
        data.count > 4 && data.le32(0) == 0x616C_4467
    }

    // MARK: System tree

    private static func updaterScript(from archive: Archive) -> String? {
        let candidates = [
            "META-INF/com/google/android/updater-script",
            "meta-inf/com/google/android/updater-script",
            "updater-script",
        ]
        for candidate in candidates {
            if let data = try? archive.read(candidate), !data.isEmpty {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return nil
    }

    static func systemEntries(names: [String], attributes: (String) -> UInt32,
                              size: (String) -> Int,
                              isDirectory: (String) -> Bool,
                              script: String?,
                              readArchive: @escaping (String) -> Data?) throws -> [SystemImageEntry] {
        var result: [SystemImageEntry] = []
        for raw in names {
            let normalized = ZipArchive.normalize(raw)
            guard let stripped = systemRelativePath(normalized), !stripped.isEmpty else { continue }
            let unix = (attributes(raw) >> 16) & 0xFFFF
            let directory = isDirectory(raw) || (unix & 0xF000) == 0x4000 || normalized.hasSuffix("/")
            let symlink = (unix & 0xF000) == 0xA000
            let type: UInt32 = directory ? 0o040000 : (symlink ? 0o120000 : 0o100000)
            let target = symlink ? readArchive(raw).map { String(decoding: $0, as: UTF8.self) } : nil
            result.append(SystemImageEntry(path: stripped, mode: type | (unix & 0o7777),
                                           size: directory ? 0 : (target?.utf8.count ?? size(raw)),
                                           isDirectory: directory, isSymlink: symlink,
                                           symlinkTarget: target))
        }
        // Remove duplicate paths introduced by ./system/... and system/...
        var byPath: [String: SystemImageEntry] = [:]
        for entry in result { byPath[entry.path] = entry }
        result = byPath.values.sorted { $0.path < $1.path }

        func readEntry(_ entry: SystemImageEntry) throws -> Data {
            if entry.isDirectory { return Data() }
            if let inline = entry.inlineData { return inline }
            if let target = entry.symlinkTarget { return Data(target.utf8) }
            return readArchive(nameForSystemEntry(entry, names: names)) ?? Data()
        }
        AndroidFilesystemPolicy.applyDefaults(to: &result, read: readEntry)
        let applied = EdifyApplier.apply(script: script, entries: &result, archiveNames: names,
                                         readArchive: readArchive, isDirectory: isDirectory)
        if applied.scriptFound {
            result = result.sorted { $0.path < $1.path }
        }
        return result
    }

    private static func systemRelativePath(_ name: String) -> String? {
        if name.hasPrefix("system/") { return String(name.dropFirst("system/".count)) }
        for prefix in ["vendor/", "product/", "system_ext/", "odm/"] {
            if name.hasPrefix(prefix) { return name }
        }
        return nil
    }

    private static func nameForSystemEntry(_ entry: SystemImageEntry, names: [String]) -> String {
        for raw in names {
            if systemRelativePath(ZipArchive.normalize(raw)) == entry.path { return raw }
        }
        return entry.path
    }

    private static func isSystemImageName(_ name: String) -> Bool {
        let base = (name as NSString).lastPathComponent.lowercased()
        return ["system.img", "system_a.img", "system_b.img", "super.img"].contains(base)
    }

    // MARK: Initramfs and cmdline

    private static func applyBootTuning(_ userland: inout Userland, tuning: BootTuning,
                                       settings: RomSettings) {
        guard userland.directImage == nil else { return }
        let path = "etc/preloaded-classes"
        let classes = settings.activeZygoteStage == .leanPreload
            ? BootTuning.leanPreloadedClasses : tuning.preloadedClasses
        let data = Data((classes.joined(separator: "\n") + "\n").utf8)
        userland.entries.removeAll { $0.path == path }
        userland.entries.append(SystemImageEntry(path: path, mode: 0o100644, size: data.count,
                                                 isDirectory: false, isSymlink: false))
        let originalRead = userland.read
        userland.read = { entry in
            entry.path == path ? data : try originalRead(entry)
        }
    }

    private static func makeInitrd(outputDirectory: URL, userland: Userland, assets: BootRamdiskAssets,
                                   hardware: String, tuning: BootTuning, settings: RomSettings,
                                   nonFatalCriticalServices: Bool) throws -> URL {
        var extra = userland.ramdiskEntries.filter { entry in
            let name = entry.name
            return (name.hasPrefix("init.") && name.hasSuffix(".rc"))
                || (name.hasPrefix("ueventd.") && name.hasSuffix(".rc"))
        }
        if nonFatalCriticalServices || extra.contains(where: { String(decoding: $0.data, as: UTF8.self).lowercased().contains("noexec") }) {
            for index in extra.indices {
                guard extra[index].name.hasPrefix("init.") else { continue }
                let text = String(decoding: extra[index].data, as: UTF8.self)
                let clean = BootGlueBuilder.sanitizeInitRC(text, nonFatalCriticalServices: nonFatalCriticalServices)
                extra[index] = CpioEntry(name: extra[index].name, mode: extra[index].mode,
                                         data: Data(clean.utf8))
            }
        }
        let initRC = BootGlueBuilder.sanitizeInitRC(assets.initRC,
                                                    nonFatalCriticalServices: nonFatalCriticalServices)
        // iOS has no Android pmem/ION framebuffer allocator. Vendor gralloc
        // modules (msm7x30, etc.) fail with "couldn't open pmem" and crash
        // SurfaceFlinger, so always use the generic gralloc.default module.
        // Keep the ROM's own default.prop out of the way; it would override
        // this property and select the vendor module again.
        var properties = assets.defaultProp
        let overrides = tuning.defaultPropOverrides + settings.graphicsDefaultProperties + settings.zygoteRecoveryProperties
        let managed = Set(overrides.map { $0.split(separator: "=").first.map(String.init) ?? "" })
        properties = properties.split(separator: "\n").filter { line in
            let key = line.split(separator: "=").first.map(String.init) ?? ""
            return !managed.contains(key)
        }.joined(separator: "\n")
        properties += "\n" + overrides.joined(separator: "\n") + "\n"
        // init.rc starts surfaceflinger as its own service. system_init() in
        // system_server would otherwise instantiate a second SurfaceFlinger,
        // and the duplicate publish blocks the real service registration.
        if initRC.contains("service surfaceflinger") {
            properties += "system_init.startsurfaceflinger=0\n"
        }
        extra.append(CpioEntry(name: "default.prop", mode: 0o100644, data: Data(properties.utf8)))
        if let ueventd = userland.vendorUeventd {
            extra.append(CpioEntry(name: "sbin/ueventd", mode: 0o100750, data: ueventd))
        }
        let sanitizedAssets = BootRamdiskAssets(
            initBinary: assets.initBinary,
            initRC: initRC,
            ueventdRC: assets.ueventdRC,
            defaultProp: assets.defaultProp,
            goldfishRC: assets.goldfishRC
        )
        let data = GenericBootRamdisk.build(vendorInit: userland.vendorInit,
                                            assets: sanitizedAssets, extraEntries: extra)
        let url = outputDirectory.appendingPathComponent("initramfs.cpio")
        try data.write(to: url)
        return url
    }

    private static func makeDataImage(outputDirectory: URL) throws -> URL {
        let url = outputDirectory.appendingPathComponent("data.img")
        let fm = FileManager.default
        var isExt2 = false
        if let data = try? FileHandle(forReadingFrom: url).readData(ofLength: 2048), data.count > 1082 {
            isExt2 = data[1080] == 0x53 && data[1081] == 0xEF
        }
        if !isExt2 {
            try? fm.removeItem(at: url)
            try SystemImageBuilder.build(entries: [], read: { _ in Data() }, to: url,
                                         minimumBytes: 512 * 1024 * 1024)
        }
        return url
    }

    private static func commandLine(for profile: HardwareProfile, hardware: String, settings: RomSettings) -> String {
        let console = profile.consoleDevice
        let early = profile.architecture == .x86 || profile.architecture == .x86_64
            ? "earlycon=uart8250,io,0x3f8" : "earlycon=pl011,0x9000000"
        var video = settings.width > 0 && settings.height > 0
            ? "video=\(settings.width)x\(settings.height)" : "video=1280x800"
        if let bpp = settings.videoBitsPerPixel { video += "-\(bpp)" }
        // The serial console is deliberately last: Linux makes the last
        // console= the /dev/console target, so init and our heartbeat keep
        // writing to the captured UART after Android takes over.
        var pieces = [
            "console=tty0", early, "keep_bootcon",
            "ignore_loglevel", "loglevel=8", "printk.devkmsg=on",
            "print-fatal-signals=1", "user_debug=31",
            "root=/dev/vda", "rw", "init=/init",
            "androidboot.hardware=\(hardware)", "androidboot.selinux=permissive",
            "androidboot.console=\(console)", "androidboot.logcat=*:V",
            "androidboot.init_log_level=debug",
            video, "fbcon=nodefer", "panic=-1", "console=\(console)"
        ]
        if settings.debugBoot == true { pieces.append("aemu.debug=1") }
        if settings.aslrDisabled { pieces.append("aemu.noaslr=1") }
        if settings.armv6CompatibilitySysctls { pieces.append("aemu.legacy_abi=1") }
        for flag in settings.zygoteRecoveryCommandLineFlags where !pieces.contains(flag) {
            pieces.append(flag)
        }
        return pieces.joined(separator: " ")
    }

    private static func x86CommandLine(hardware: String, settings: RomSettings) -> String {
        var video = settings.width > 0 && settings.height > 0
            ? "video=\(settings.width)x\(settings.height)" : "video=1280x800"
        if let bpp = settings.videoBitsPerPixel { video += "-\(bpp)" }
        var pieces = "console=tty0 earlycon=uart8250,io,0x3f8 ignore_loglevel loglevel=8 printk.devkmsg=on print-fatal-signals=1 user_debug=31 root=/dev/ram0 rw androidboot.hardware=\(hardware) androidboot.selinux=permissive androidboot.console=ttyS0 androidboot.logcat=*:V androidboot.init_log_level=debug \(video) console=ttyS0"
        if settings.debugBoot == true { pieces += " aemu.debug=1" }
        if settings.aslrDisabled { pieces += " aemu.noaslr=1" }
        if settings.armv6CompatibilitySysctls { pieces += " aemu.legacy_abi=1" }
        for flag in settings.zygoteRecoveryCommandLineFlags where !pieces.contains(flag) {
            pieces += " \(flag)"
        }
        return pieces
    }

    private static func detectHardware(report: RomReport, romURL: URL) -> String {
        if let hardware = report.properties["ro.hardware"], !hardware.isEmpty { return hardware }
        if let board = report.properties["ro.board.platform"], !board.isEmpty { return board }
        if let product = report.properties["ro.product.device"], !product.isEmpty { return product }
        if report.format == .recoveryZip {
            if let zip = try? ZipArchive(url: romURL),
               let boot = zip.entries.first(where: { $0.name.lowercased().hasSuffix("boot.img") }),
               let data = try? zip.data(for: boot),
               let image = try? AndroidBootImageParser.parse(data),
               let hardware = hardwareName(from: image.commandLine) {
                return hardware
            }
        }
        return "generic"
    }

    private static func hardwareName(from commandLine: String) -> String? {
        for token in commandLine.split(separator: " ") where token.hasPrefix("androidboot.hardware=") {
            return String(token.dropFirst("androidboot.hardware=".count))
        }
        return nil
    }

    private static func hardwareName(fromRamdisk entries: [CpioEntry]) -> String? {
        guard let prop = entries.first(where: { $0.name == "default.prop" }) else { return nil }
        for line in String(decoding: prop.data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("ro.hardware=") {
            return String(line.dropFirst("ro.hardware=".count))
        }
        return nil
    }
}
