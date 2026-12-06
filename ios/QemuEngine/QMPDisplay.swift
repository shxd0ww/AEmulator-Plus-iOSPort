import AEmulatorCore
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
    var onFrameReport: ((DisplayFrameReport) -> Void)?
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
    private var deviceIDs = ["video0"]
    private var head = 0
    private var lastVerdict: DisplayFrameVerdict?
    private var startedAt = Date()
    private var diagnosticsWritten = Set<Int>()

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
        if let discovered = discoverGraphicDevices(), !discovered.isEmpty {
            deviceIDs = discovered
        }
        onDiagnostic?("QMP display devices: \(deviceIDs.joined(separator: ", "))")
        startedAt = Date()

        while !stopped {
            dumpDiagnosticsIfNeeded()
            let url = directory.appendingPathComponent("qmp-frame-\(frameNumber % 2).ppm")
            frameNumber += 1
            try? FileManager.default.removeItem(at: url)

            guard let frame = captureFrame(url: url) else {
                Thread.sleep(forTimeInterval: 0.5)
                continue
            }
            try? FileManager.default.removeItem(at: url)
            let report = DisplayFrameClassifier.classify(rgba: frame.rgba,
                                                         width: frame.width, height: frame.height)
            onFrameReport?(report)
            if report.isUsable {
                width = frame.width
                height = frame.height
                onFrame?(frame.image, CGSize(width: width, height: height))
            } else if lastVerdict != report.verdict {
                onDiagnostic?("QMP frame rejected: \(report.verdict.rawValue) — \(report.reason)")
            }
            lastVerdict = report.verdict
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    private func dumpDiagnosticsIfNeeded() {
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        for checkpoint in [1, 5, 15, 60, 180] where elapsed >= checkpoint && !diagnosticsWritten.contains(checkpoint) {
            diagnosticsWritten.insert(checkpoint)
            let status: Any = command("query-status")?["return"] ?? [:]
            let options: Any = command("query-display-options")?["return"] ?? [:]
            let tree = command("human-monitor-command", ["command-line": "info qtree"])?["return"] ?? ""
            let chardev = command("human-monitor-command", ["command-line": "info chardev"])?["return"] ?? ""
            let payload: [String: Any] = [
                "checkpoint_seconds": checkpoint,
                "status": status,
                "display_options": options,
                "graphic_devices": deviceIDs,
                "qtree": tree,
                "chardev": chardev,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
                try? data.write(to: directory.appendingPathComponent("qmp-diagnostics-\(checkpoint)s.json"))
            }
        }
    }

    private func discoverGraphicDevices() -> [String]? {
        guard let response = command("human-monitor-command", ["command-line": "info qtree"]),
              let tree = response["return"] as? String else { return nil }
        var ids: [String] = []
        for line in tree.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("dev: "), let idRange = text.range(of: "id \"") else { continue }
            let type = text.dropFirst(5).split(separator: ",").first?.lowercased() ?? ""
            let rest = text[idRange.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { continue }
            let identifier = String(rest[..<end])
            let graphic = ["vga", "virtio-gpu", "virtio-vga", "ramfb", "bochs", "cirrus", "qxl"]
            if graphic.contains(where: { type.contains($0) }), !ids.contains(identifier) {
                ids.append(identifier)
            }
        }
        return ids
    }

    private func captureFrame(url: URL) -> PPMFrame? {
        var candidates: [String?] = deviceIDs.map { Optional($0) }
        candidates.append(nil)
        for device in candidates {
            for candidateHead in [head, 0] {
                var arguments: [String: Any] = ["filename": url.path, "head": candidateHead]
                if let device { arguments["device"] = device }
                var response = command("screendump", arguments)
                if response?["error"] != nil {
                    arguments.removeValue(forKey: "head")
                    response = command("screendump", arguments)
                }
                if response?["error"] == nil, let frame = loadPPM(url) {
                    return frame
                }
            }
        }
        return nil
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

    private struct PPMFrame {
        let image: CGImage
        let rgba: [UInt8]
        let width: Int
        let height: Int
    }

    private func loadPPM(_ url: URL) -> PPMFrame? {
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

        let provider = CGDataProvider(data: Data(rgba) as CFData)
        guard let provider else { return nil }
        guard let image = CGImage(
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
        ) else { return nil }
        return PPMFrame(image: image, rgba: rgba, width: w, height: h)
    }
}
