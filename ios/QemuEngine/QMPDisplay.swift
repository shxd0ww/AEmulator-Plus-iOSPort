import CoreGraphics
import Foundation

/// Display fallback that does not depend on QEMU's VNC server.
///
/// QEMU can expose the graphic console over QMP even when its VNC display is
/// not active. `screendump` writes a PPM frame, which is decoded here and
/// handed to the same session view. Pointer input goes back through
/// `input-send-event`, so touch works with the absolute tablet device.
final class QMPDisplay {
    var onFrame: ((CGImage, CGSize) -> Void)?
    var onDiagnostic: ((String) -> Void)?

    private let port: UInt16
    private let directory: URL
    private var input: InputStream?
    private var output: OutputStream?
    private var readBuffer = Data()
    private let ioLock = NSLock()
    private var stopped = false
    private var ready = false
    private var width = 0
    private var height = 0
    private var frameNumber = 0

    init(port: UInt16, directory: URL) {
        self.port = port
        self.directory = directory
    }

    func connect() {
        stopped = false
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "qmp-display"
        thread.stackSize = 2 << 20
        thread.start()
    }

    func disconnect() {
        stopped = true
        input?.close()
        output?.close()
    }

    func sendPointer(x: Int, y: Int, buttons: UInt8) {
        guard ready, width > 0, height > 0 else { return }
        let normalizedX = min(32767, max(0, x * 32767 / width))
        let normalizedY = min(32767, max(0, y * 32767 / height))
        let events: [[String: Any]] = [
            ["type": "abs", "data": ["axis": "x", "value": normalizedX]],
            ["type": "abs", "data": ["axis": "y", "value": normalizedY]],
            ["type": "btn", "data": ["down": buttons != 0, "button": "left"]],
        ]
        _ = command("input-send-event", ["events": events])
    }

    private func run() {
        var attempts = 0
        while !stopped, !open() {
            attempts += 1
            if attempts >= 15 {
                onDiagnostic?("QMP connection failed")
                return
            }
            Thread.sleep(forTimeInterval: 1)
        }
        guard !stopped, readLineLocked() != nil else {
            onDiagnostic?("QMP greeting missing")
            return
        }
        _ = command("qmp_capabilities")
        ready = true

        while !stopped {
            let url = directory.appendingPathComponent("qmp-frame-\(frameNumber % 2).ppm")
            frameNumber += 1
            try? FileManager.default.removeItem(at: url)

            var response = command("screendump", ["filename": url.path, "device": "video0"])
            if let error = response?["error"] as? [String: Any] {
                // Older UTM builds may not expose the qdev ID. Fall back to
                // QEMU's primary console instead of leaving the screen blank.
                let primary = error["desc"] as? String ?? "failed"
                response = command("screendump", ["filename": url.path])
                if let fallback = response?["error"] as? [String: Any] {
                    onDiagnostic?("QMP screendump: \(primary); primary: \(fallback["desc"] as? String ?? "failed")")
                    Thread.sleep(forTimeInterval: 0.5)
                    continue
                }
            }
            if let image = loadPPM(url) {
                onFrame?(image, CGSize(width: width, height: height))
            }
            try? FileManager.default.removeItem(at: url)
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    // MARK: QMP I/O

    private func command(_ name: String, _ arguments: [String: Any]? = nil) -> [String: Any]? {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard !stopped else { return nil }

        var object: [String: Any] = ["execute": name]
        if let arguments {
            object["arguments"] = arguments
        }
        guard let payload = try? JSONSerialization.data(withJSONObject: object) else {
            return nil
        }
        var line = payload
        line.append(0x0A)
        guard writeLocked(line) else { return nil }

        while !stopped {
            guard let response = readLineLocked(),
                  let object = try? JSONSerialization.jsonObject(with: response),
                  let json = object as? [String: Any] else {
                return nil
            }
            if json["return"] != nil || json["error"] != nil {
                return json
            }
        }
        return nil
    }

    private func open() -> Bool {
        var input: InputStream?
        var output: OutputStream?
        Stream.getStreamsToHost(
            withName: "127.0.0.1",
            port: Int(port),
            inputStream: &input,
            outputStream: &output
        )
        guard let input, let output else { return false }
        input.open()
        output.open()

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if input.streamStatus == .open, output.streamStatus == .open {
                self.input = input
                self.output = output
                return true
            }
            if input.streamStatus == .error || output.streamStatus == .error {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        input.close()
        output.close()
        return false
    }

    private func writeLocked(_ data: Data) -> Bool {
        guard let output else { return false }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            var offset = 0
            while offset < data.count {
                let written = output.write(base + offset, maxLength: data.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    private func readLineLocked() -> Data? {
        while !stopped {
            if let newline = readBuffer.firstIndex(of: 0x0A) {
                let line = readBuffer.subdata(in: readBuffer.startIndex..<newline)
                readBuffer.removeSubrange(readBuffer.startIndex...newline)
                return line
            }
            guard let input else { return nil }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = input.read(&bytes, maxLength: bytes.count)
            if count <= 0 { return nil }
            readBuffer.append(bytes, count: count)
        }
        return nil
    }

    // MARK: PPM

    private func loadPPM(_ url: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        var index = data.startIndex

        func skipSpaceAndComments() {
            while index < data.endIndex {
                let byte = data[index]
                if byte == 0x23 {
                    while index < data.endIndex, data[index] != 0x0A { index += 1 }
                } else if byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 {
                    index += 1
                } else {
                    return
                }
            }
        }

        func token() -> String? {
            skipSpaceAndComments()
            let start = index
            while index < data.endIndex {
                let byte = data[index]
                if byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 || byte == 0x23 {
                    break
                }
                index += 1
            }
            guard index > start else { return nil }
            return String(data: Data(data[start..<index]), encoding: .ascii)
        }

        guard token() == "P6",
              let tokenWidth = token(), let w = Int(tokenWidth),
              let tokenHeight = token(), let h = Int(tokenHeight),
              let tokenMax = token(), let maximum = Int(tokenMax),
              w > 0, h > 0, maximum > 0 else {
            return nil
        }

        // The binary payload starts after exactly one whitespace byte.
        if index < data.endIndex, data[index] == 0x0D {
            index += 1
            if index < data.endIndex, data[index] == 0x0A { index += 1 }
        } else if index < data.endIndex {
            index += 1
        }

        let pixelCount = w * h
        let byteCount = pixelCount * 3
        guard data.endIndex - index >= byteCount else { return nil }

        var rgba = [UInt8](repeating: 255, count: pixelCount * 4)
        for pixel in 0..<pixelCount {
            let source = index + pixel * 3
            let destination = pixel * 4
            rgba[destination] = data[source]
            rgba[destination + 1] = data[source + 1]
            rgba[destination + 2] = data[source + 2]
        }

        width = w
        height = h
        let provider = CGDataProvider(data: Data(rgba) as CFData)
        guard let provider else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
