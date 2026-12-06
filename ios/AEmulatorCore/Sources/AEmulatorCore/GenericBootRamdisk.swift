import Foundation

/// Text and binaries that make up our generic boot ramdisk. They are loaded
/// from the app bundle so the same pipeline is used by the probe and ROMs.
public struct BootRamdiskAssets: Sendable {
    public let initBinary: Data
    public let initRC: String
    public let ueventdRC: String
    public let defaultProp: String
    public let goldfishRC: String

    public init(
        initBinary: Data,
        initRC: String,
        ueventdRC: String,
        defaultProp: String,
        goldfishRC: String
    ) {
        self.initBinary = initBinary
        self.initRC = initRC
        self.ueventdRC = ueventdRC
        self.defaultProp = defaultProp
        self.goldfishRC = goldfishRC
    }
}

public enum GenericBootRamdisk {
    public static func build(vendorInit: Data?, assets: BootRamdiskAssets,
                             extraEntries: [CpioEntry] = []) -> Data {
        var entries: [CpioEntry] = [
            CpioEntry(name: ".", mode: 0o040755, data: Data()),
            CpioEntry(name: "dev", mode: 0o040755, data: Data()),
            CpioEntry(name: "proc", mode: 0o040755, data: Data()),
            CpioEntry(name: "sys", mode: 0o040755, data: Data()),
            CpioEntry(name: "system", mode: 0o040755, data: Data()),
            CpioEntry(name: "data", mode: 0o040755, data: Data()),
            CpioEntry(name: "cache", mode: 0o040755, data: Data()),
            CpioEntry(name: "sbin", mode: 0o040755, data: Data()),
            CpioEntry(name: "mnt", mode: 0o040755, data: Data()),
            CpioEntry(name: "init", mode: 0o100755, data: assets.initBinary),
            // aemu-init also implements ueventd when argv[0] contains "ueventd".
            CpioEntry(name: "sbin/ueventd", mode: 0o120777, data: Data("/init".utf8)),
            CpioEntry(name: "init.rc", mode: 0o100644, data: Data(assets.initRC.utf8)),
            CpioEntry(name: "ueventd.rc", mode: 0o100644, data: Data(assets.ueventdRC.utf8)),
            CpioEntry(name: "default.prop", mode: 0o100644, data: Data(assets.defaultProp.utf8)),
            CpioEntry(name: "init.goldfish.rc", mode: 0o100644, data: Data(assets.goldfishRC.utf8)),
        ]
        if let vendorInit {
            entries.append(CpioEntry(name: "init-android", mode: 0o100750, data: vendorInit))
        }
        for entry in extraEntries where entry.name != "init" && entry.name != "init.rc" {
            if let index = entries.firstIndex(where: { $0.name == entry.name }) {
                entries[index] = entry
            } else {
                entries.append(entry)
            }
        }
        entries.sort { $0.name < $1.name }
        return CpioArchive.write(entries)
    }

    public static func vendorInit(inRamdisk ramdisk: Data) throws -> Data? {
        var raw = ramdisk
        if raw.count >= 2, raw[0] == 0x1F, raw[1] == 0x8B {
            raw = try Zlib.gunzip(raw)
        }
        guard raw.ascii(0..<6) == "070701" || raw.ascii(0..<6) == "070702" else { return nil }
        let entries = try CpioArchive.parse(raw)
        return entries.first(where: { $0.name == "init" })?.data
    }
}
