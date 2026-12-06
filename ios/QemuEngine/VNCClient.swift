import AEmulatorCore
import CoreGraphics
import Foundation

/// Minimal RFB 3.8 client for QEMU's `-vnc` server. It requests Raw
/// framebuffer updates and sends absolute pointer events; there is no
/// simulated frame or input.
final class VNCClient {
    private struct PixelFormat {
        let bitsPerPixel: Int
        let bigEndian: Bool
        let trueColor: Bool
        let redMax: UInt16
        let greenMax: UInt16
        let blueMax: UInt16
        let redShift: Int
        let greenShift: Int
        let blueShift: Int

        var bytesPerPixel: Int { max(1, bitsPerPixel / 8) }
    }

    var onFrame: ((CGImage) -> Void)?
    var onFrameReport: ((DisplayFrameReport) -> Void)?
    var onSize: ((CGSize) -> Void)?
    var onStatus: ((String) -> Void)?
    var onDiagnostic: ((String) -> Void)?

    private var input: InputStream?
    private var output: OutputStream?
    private let writeLock = NSLock()
    private var stopped = false
    private var width = 0
    private var height = 0
    private var pixelFormat: PixelFormat?
    private var framebuffer: [UInt8] = []

    func connect(host: String = "127.0.0.1", port: UInt32 = 5900) {
        stopped = false
        let thread = Thread { [weak self] in
            self?.run(host: host, port: port)
        }
        thread.name = "vnc"
        thread.stackSize = 2 << 20
        thread.start()
    }

    func disconnect() {
        stopped = true
        input?.close()
        output?.close()
    }

    func sendPointer(x: Int, y: Int, buttons: UInt8) {
        guard width > 0, height > 0 else { return }
        let clampedX = UInt16(max(0, min(width - 1, x)))
        let clampedY = UInt16(max(0, min(height - 1, y)))
        var message = Data([5, buttons])
        appendUInt16(&message, clampedX)
        appendUInt16(&message, clampedY)
        write(message)
    }

    // MARK: Connection

    private func run(host: String, port: UInt32) {
        var attempt = 0
        while !stopped {
            attempt += 1
            if let streams = open(host: host, port: port) {
                input = streams.0
                output = streams.1
                if handshake() {
                    onStatus?("VNC \(width)×\(height)")
                    readLoop()
                }
                input?.close()
                output?.close()
                input = nil
                output = nil
            }
            if stopped { break }
            if attempt == 1 {
                onStatus?("Waiting for QEMU VNC…")
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func open(host: String, port: UInt32) -> (InputStream, OutputStream)? {
        var input: InputStream?
        var output: OutputStream?
        Stream.getStreamsToHost(
            withName: host,
            port: Int(port),
            inputStream: &input,
            outputStream: &output
        )
        guard let input, let output else { return nil }
        input.open()
        output.open()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if input.streamStatus == .open, output.streamStatus == .open {
                return (input, output)
            }
            if input.streamStatus == .error || output.streamStatus == .error {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        input.close()
        output.close()
        return nil
    }

    private func handshake() -> Bool {
        guard let version = readExact(12), version.starts(with: Data("RFB ".utf8)) else {
            return false
        }
        write(Data("RFB 003.008\n".utf8))

        guard let countByte = readExact(1), let count = countByte.first, count > 0,
              let types = readExact(Int(count)) else {
            return false
        }
        guard types.contains(1) else {
            onDiagnostic?("VNC authentication is not supported")
            return false
        }
        write(Data([1]))

        guard let result = readExact(4), result.allSatisfy({ $0 == 0 }) else {
            return false
        }
        write(Data([1]))

        guard let header = readExact(24) else { return false }
        let newWidth = Int(be16(header, 0))
        let newHeight = Int(be16(header, 2))
        let format = parsePixelFormat(header.subdata(in: 4..<20))
        let nameLength = Int(be32(header, 20))
        if nameLength > 0 {
            _ = readExact(nameLength)
        }
        guard newWidth > 0, newHeight > 0 else { return false }

        width = newWidth
        height = newHeight
        pixelFormat = format
        framebuffer = [UInt8](repeating: 0, count: width * height * 4)
        onSize?(CGSize(width: width, height: height))
        sendSetEncodings()
        requestFrame(incremental: false)
        return true
    }

    // MARK: RFB messages

    private func sendSetEncodings() {
        var message = Data([2, 0])
        appendUInt16(&message, 3)
        appendUInt32(&message, 0)
        appendUInt32(&message, 1)
        appendUInt32(&message, 0xFFFF_FF21)
        write(message)
    }

    private func requestFrame(incremental: Bool) {
        var message = Data([3, incremental ? 1 : 0])
        appendUInt16(&message, 0)
        appendUInt16(&message, 0)
        appendUInt16(&message, UInt16(width))
        appendUInt16(&message, UInt16(height))
        write(message)
    }

    private func readLoop() {
        while !stopped {
            guard let type = readExact(1)?.first else { return }
            switch type {
            case 0:
                guard readFramebufferUpdate() else { return }
                requestFrame(incremental: true)
            case 1:
                guard let header = readExact(5) else { return }
                let count = Int(be16(header, 3))
                if count > 0 {
                    _ = readExact(count * 6)
                }
            case 2:
                break
            case 3:
                guard let header = readExact(7) else { return }
                let length = Int(be32(header, 3))
                if length > 0 {
                    _ = readExact(length)
                }
            default:
                onDiagnostic?("Unexpected VNC message \(type)")
                return
            }
        }
    }

    private func readFramebufferUpdate() -> Bool {
        guard let header = readExact(3) else { return false }
        let rectangles = Int(be16(header, 1))
        var changed = false

        for _ in 0..<rectangles {
            guard let rectangle = readExact(12) else { return false }
            let x = Int(be16(rectangle, 0))
            let y = Int(be16(rectangle, 2))
            let rectWidth = Int(be16(rectangle, 4))
            let rectHeight = Int(be16(rectangle, 6))
            let encoding = Int32(bitPattern: be32(rectangle, 8))

            if encoding == -223 {
                width = rectWidth
                height = rectHeight
                framebuffer = [UInt8](repeating: 0, count: width * height * 4)
                onSize?(CGSize(width: width, height: height))
                requestFrame(incremental: false)
                continue
            }

            if encoding == 1 {
                guard let source = readExact(4) else { return false }
                copyRect(
                    fromX: Int(be16(source, 0)),
                    fromY: Int(be16(source, 2)),
                    toX: x,
                    toY: y,
                    width: rectWidth,
                    height: rectHeight
                )
                changed = true
                continue
            }
            if encoding == -224 {
                continue
            }

            guard encoding == 0, let format = pixelFormat else {
                onDiagnostic?("Unsupported VNC encoding \(encoding)")
                return false
            }
            let byteCount = rectWidth * rectHeight * format.bytesPerPixel
            guard let data = readExact(byteCount) else { return false }
            blit(data, x: x, y: y, width: rectWidth, height: rectHeight, format: format)
            changed = true
        }

        if changed {
            publishFrame()
        }
        return true
    }

    // MARK: Pixels

    private func copyRect(fromX: Int, fromY: Int, toX: Int, toY: Int, width rectWidth: Int, height rectHeight: Int) {
        guard fromX >= 0, fromY >= 0, toX >= 0, toY >= 0,
              fromX + rectWidth <= width, toX + rectWidth <= width,
              fromY + rectHeight <= height, toY + rectHeight <= height else { return }

        var temp = [UInt8](repeating: 0, count: rectWidth * rectHeight * 4)
        for row in 0..<rectHeight {
            let source = ((fromY + row) * width + fromX) * 4
            let destination = row * rectWidth * 4
            for column in 0..<(rectWidth * 4) {
                temp[destination + column] = framebuffer[source + column]
            }
        }
        for row in 0..<rectHeight {
            let source = row * rectWidth * 4
            let destination = ((toY + row) * width + toX) * 4
            for column in 0..<(rectWidth * 4) {
                framebuffer[destination + column] = temp[source + column]
            }
        }
    }

    private func blit(_ data: Data, x: Int, y: Int, width rectWidth: Int, height rectHeight: Int, format: PixelFormat) {
        let bytesPerPixel = format.bytesPerPixel
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for row in 0..<rectHeight {
                let guestY = y + row
                guard guestY >= 0, guestY < height else { continue }
                for column in 0..<rectWidth {
                    let guestX = x + column
                    guard guestX >= 0, guestX < width else { continue }
                    let (red, green, blue) = decode(
                        base + (row * rectWidth + column) * bytesPerPixel,
                        format: format
                    )
                    let index = (guestY * width + guestX) * 4
                    framebuffer[index] = red
                    framebuffer[index + 1] = green
                    framebuffer[index + 2] = blue
                    framebuffer[index + 3] = 255
                }
            }
        }
    }

    private func decode(_ pointer: UnsafePointer<UInt8>, format: PixelFormat) -> (UInt8, UInt8, UInt8) {
        guard format.trueColor else { return (0, 0, 0) }

        var value: UInt32 = 0
        switch format.bitsPerPixel {
        case 8:
            value = UInt32(pointer[0])
        case 16:
            if format.bigEndian {
                value = UInt32(pointer[0]) << 8 | UInt32(pointer[1])
            } else {
                value = UInt32(pointer[1]) << 8 | UInt32(pointer[0])
            }
        case 24:
            if format.bigEndian {
                value = UInt32(pointer[0]) << 16 | UInt32(pointer[1]) << 8 | UInt32(pointer[2])
            } else {
                value = UInt32(pointer[2]) << 16 | UInt32(pointer[1]) << 8 | UInt32(pointer[0])
            }
        default:
            if format.bigEndian {
                value = UInt32(pointer[0]) << 24 | UInt32(pointer[1]) << 16 |
                    UInt32(pointer[2]) << 8 | UInt32(pointer[3])
            } else {
                value = UInt32(pointer[3]) << 24 | UInt32(pointer[2]) << 16 |
                    UInt32(pointer[1]) << 8 | UInt32(pointer[0])
            }
        }

        let red = (value >> UInt32(format.redShift)) & UInt32(format.redMax)
        let green = (value >> UInt32(format.greenShift)) & UInt32(format.greenMax)
        let blue = (value >> UInt32(format.blueShift)) & UInt32(format.blueMax)

        return (
            UInt8(red * 255 / max(1, UInt32(format.redMax))),
            UInt8(green * 255 / max(1, UInt32(format.greenMax))),
            UInt8(blue * 255 / max(1, UInt32(format.blueMax)))
        )
    }

    private func publishFrame() {
        guard width > 0, height > 0 else { return }
        let report = DisplayFrameClassifier.classify(rgba: framebuffer, width: width, height: height)
        onFrameReport?(report)
        guard report.isUsable else { return }
        let data = Data(framebuffer)
        guard let provider = CGDataProvider(data: data as CFData) else { return }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return }
        onFrame?(image)
    }

    private func parsePixelFormat(_ data: Data) -> PixelFormat {
        PixelFormat(
            bitsPerPixel: Int(data[0]),
            bigEndian: data[2] != 0,
            trueColor: data[3] != 0,
            redMax: be16(data, 4),
            greenMax: be16(data, 6),
            blueMax: be16(data, 8),
            redShift: Int(data[10]),
            greenShift: Int(data[11]),
            blueShift: Int(data[12])
        )
    }

    // MARK: IO

    private func readExact(_ count: Int) -> Data? {
        guard count > 0, let input else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: count)
        while data.count < count {
            let read = input.read(&buffer, maxLength: count - data.count)
            if read <= 0 { return nil }
            data.append(contentsOf: buffer[0..<read])
        }
        return data
    }

    private func write(_ data: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let output else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var offset = 0
            while offset < data.count {
                let written = output.write(base + offset, maxLength: data.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }

    private func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func be16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private func be32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 |
            UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
    }
}
