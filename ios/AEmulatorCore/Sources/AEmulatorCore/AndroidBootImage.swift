import Foundation

public struct AndroidBootImage: Sendable {
    public let kernel: Data
    public let ramdisk: Data
    public let commandLine: String
    public let pageSize: Int
}

public enum AndroidBootImageError: Error, LocalizedError {
    case notAnAndroidBootImage
    case truncated
    case invalidPageSize(Int)

    public var errorDescription: String? {
        switch self {
        case .notAnAndroidBootImage: return "This is not an Android boot image (no ANDROID! header)."
        case .truncated: return "The Android boot image is truncated."
        case .invalidPageSize(let size): return "The Android boot image has an invalid page size (\(size))."
        }
    }
}

public enum AndroidBootImageParser {
    public static func parse(_ data: Data) throws -> AndroidBootImage {
        guard data.count >= 48 else { throw AndroidBootImageError.truncated }
        guard data.ascii(0..<8) == "ANDROID!" else {
            throw AndroidBootImageError.notAnAndroidBootImage
        }

        let headerVersion = Int(data.le32(40))
        let pageSize: Int
        let kernelSize: Int
        let ramdiskSize: Int
        let commandLine: String

        if headerVersion >= 3 {
            pageSize = 4096
            kernelSize = Int(data.le32(8))
            ramdiskSize = Int(data.le32(12))
            commandLine = data.cString(at: 44, length: 1536)
        } else {
            let declaredPage = Int(data.le32(36))
            let page = declaredPage == 0 ? 2048 : declaredPage
            guard page >= 2048, page <= 16384, (page & (page - 1)) == 0 else {
                throw AndroidBootImageError.invalidPageSize(page)
            }
            pageSize = page
            kernelSize = Int(data.le32(8))
            ramdiskSize = Int(data.le32(16))
            var cmdline = data.cString(at: 64, length: 512)
            if headerVersion >= 2 {
                let extra = data.cString(at: 608, length: 1024)
                if !extra.isEmpty {
                    cmdline = cmdline.isEmpty ? extra : cmdline + " " + extra
                }
            }
            commandLine = cmdline
        }

        guard kernelSize > 0 else { throw AndroidBootImageError.truncated }
        let kernelStart = pageSize
        let kernelEnd = kernelStart + kernelSize
        let ramdiskStart = align(kernelEnd, pageSize)
        let ramdiskEnd = ramdiskStart + ramdiskSize
        guard ramdiskEnd <= data.count else { throw AndroidBootImageError.truncated }

        return AndroidBootImage(
            kernel: data.subdata(in: kernelStart..<kernelEnd),
            ramdisk: data.subdata(in: ramdiskStart..<ramdiskEnd),
            commandLine: commandLine,
            pageSize: pageSize
        )
    }

    private static func align(_ value: Int, _ page: Int) -> Int {
        (value + page - 1) / page * page
    }
}
